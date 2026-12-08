//! WebSocket client for the stdiod ↔ backend tunnel.
//!
//! Provides:
//! - [`connect`]: open one WS to the backend with auth headers.
//! - [`run_frame_loop`]: split-half send/receive over an open WS.
//! - [`OutgoingHandle`]: a swappable, broker-style sender that children
//!   hold for the lifetime of the daemon. The supervisor wires it to the
//!   current WS sink on every (re)connect and clears it on disconnect, so
//!   child subprocesses survive transient network blips per the
//!   architecture doc's "reconcile on every reconnect" model.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use futures_util::{SinkExt, StreamExt};
use sealgate_tunnel_protocol::TunnelFrame;
use thiserror::Error;
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};
use tracing::{debug, info, warn};

use crate::config;

pub type WsStream = WebSocketStream<MaybeTlsStream<TcpStream>>;

#[derive(Debug, Error)]
pub enum ConnectError {
    #[error("WebSocket authentication rejected by backend (HTTP {status})")]
    AuthRejected { status: u16 },
    #[error("WebSocket upgrade rejected by backend (HTTP {status})")]
    UpgradeRejected { status: u16 },
    #[error("WebSocket connect timed out after {}s", .after.as_secs())]
    TimedOut { after: Duration },
    #[error(transparent)]
    Other(#[from] anyhow::Error),
}

impl ConnectError {
    pub fn needs_reauth(&self) -> bool {
        matches!(self, Self::AuthRejected { .. })
    }
}

#[derive(Debug, Error)]
pub enum SessionCloseError {
    #[error("backend reports that the client credential was revoked")]
    ClientCredentialRevoked,
    #[error("backend requires a different tunnel protocol version: {reason}")]
    ProtocolVersionRejected { reason: String },
    #[error("backend closed WebSocket (code {code}): {reason}")]
    Closed { code: u16, reason: String },
}

impl SessionCloseError {
    pub fn needs_reauth(&self) -> bool {
        matches!(self, Self::ClientCredentialRevoked)
    }

    pub fn needs_upgrade(&self) -> bool {
        matches!(self, Self::ProtocolVersionRejected { .. })
    }

    /// The backend closed this connection because another one registered for
    /// the same device (PROTOCOL.md T-01).
    pub fn replaced(&self) -> bool {
        matches!(self, Self::Closed { code: 1008, reason }
            if reason.trim().eq_ignore_ascii_case("connection replaced"))
    }
}

/// Stable handle to the daemon's outbound channel.
///
/// Children (and the heartbeat task) clone this once and use it for their
/// entire lifetime. The supervisor swaps the inner sender on every
/// (re)connect; sends issued while disconnected are dropped silently
/// instead of erroring - that's the right behaviour because at that
/// point the backend has already failed any in-flight requests anyway.
#[derive(Clone, Default)]
pub struct OutgoingHandle {
    inner: Arc<Mutex<Option<mpsc::Sender<TunnelFrame>>>>,
}

impl OutgoingHandle {
    pub fn new() -> Self {
        Self::default()
    }

    /// Wire this handle to a new WS-backed sender. Called on connect.
    pub fn set(&self, tx: mpsc::Sender<TunnelFrame>) {
        *self.inner.lock().expect("OutgoingHandle mutex poisoned") = Some(tx);
    }

    /// Disconnect: drop the current sender. Subsequent sends become no-ops
    /// until [`set`] is called again.
    pub fn clear(&self) {
        *self.inner.lock().expect("OutgoingHandle mutex poisoned") = None;
    }

    fn snapshot(&self) -> Option<mpsc::Sender<TunnelFrame>> {
        self.inner
            .lock()
            .expect("OutgoingHandle mutex poisoned")
            .clone()
    }

    /// Send a frame on the current WS sender, or drop silently if
    /// disconnected. Returns whether the frame was queued.
    pub async fn send(&self, frame: TunnelFrame) -> bool {
        match self.snapshot() {
            Some(tx) => tx.send(frame).await.is_ok(),
            None => false,
        }
    }

    /// Queue a frame without waiting for capacity, dropping it if the channel
    /// is full or disconnected. Returns whether the frame was queued. Used on
    /// shutdown paths that must not block on a wedged WS writer.
    pub fn try_send(&self, frame: TunnelFrame) -> bool {
        match self.snapshot() {
            Some(tx) => tx.try_send(frame).is_ok(),
            None => false,
        }
    }
}

/// Upper bound on one connect attempt: DNS, TCP, TLS and the HTTP upgrade.
///
/// `connect_async` has no deadline of its own, and the session heartbeat only
/// starts once it returns, so a backend (or proxy) that accepts the TCP
/// connection and then never answers left the daemon waiting forever - online
/// to every process monitor, offline to the backend. Seen on a Railway-hosted
/// device that sat in "connecting to backend" for 7 days. A healthy upgrade
/// takes well under a second; this is generous enough for slow links.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

/// Connect to the backend's `/api/v1/stdio-tunnel/ws` endpoint.
pub async fn connect(
    backend_url: &str,
    credential: &str,
    device_id: &str,
) -> std::result::Result<WsStream, ConnectError> {
    let request = build_request(backend_url, credential, device_id)?;
    let ws_url = request.uri().to_string();
    info!(url = %ws_url, device_id = %device_id, "connecting to backend");
    connect_request(request, CONNECT_TIMEOUT).await
}

async fn connect_request(
    request: tokio_tungstenite::tungstenite::http::Request<()>,
    timeout: Duration,
) -> std::result::Result<WsStream, ConnectError> {
    let attempt = tokio::time::timeout(timeout, tokio_tungstenite::connect_async(request)).await;
    let Ok(result) = attempt else {
        return Err(ConnectError::TimedOut { after: timeout });
    };
    let (ws, response) = match result {
        Ok(ok) => ok,
        Err(tokio_tungstenite::tungstenite::Error::Http(resp)) => {
            let status = resp.status().as_u16();
            return Err(if matches!(status, 401 | 403) {
                ConnectError::AuthRejected { status }
            } else {
                ConnectError::UpgradeRejected { status }
            });
        }
        Err(error) => {
            return Err(ConnectError::Other(
                anyhow::Error::from(error).context("WebSocket upgrade failed"),
            ));
        }
    };
    debug!(status = %response.status(), "WS upgrade complete");
    Ok(ws)
}

fn build_request(
    backend_url: &str,
    credential: &str,
    device_id: &str,
) -> Result<tokio_tungstenite::tungstenite::http::Request<()>> {
    let ws_url = build_ws_url(backend_url)?;
    let mut request = ws_url
        .into_client_request()
        .context("invalid backend URL")?;
    let headers = request.headers_mut();
    let mut authorization = HeaderValue::from_str(&format!("Bearer {credential}"))
        .context("invalid bearer credential for Authorization header")?;
    authorization.set_sensitive(true);
    headers.insert("Authorization", authorization);
    headers.insert(
        "X-SealGate-Device-Id",
        HeaderValue::from_str(device_id).context("invalid device_id header")?,
    );
    headers.insert(
        "User-Agent",
        HeaderValue::from_str(crate::update::user_agent()).context("invalid User-Agent header")?,
    );
    Ok(request)
}

fn build_ws_url(backend_url: &str) -> Result<String> {
    let backend_url = config::normalize_backend_url(backend_url)?;
    let ws_base = if let Some(rest) = backend_url.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = backend_url.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        bail!("backend URL must use HTTP or HTTPS");
    };
    Ok(format!("{ws_base}/api/v1/stdio-tunnel/ws"))
}

/// Run a frame-level send loop on the WS sink and a receive loop on the
/// stream. Returns when either side closes the connection.
pub async fn run_frame_loop(
    ws: WsStream,
    mut outgoing: mpsc::Receiver<TunnelFrame>,
    incoming: mpsc::Sender<TunnelFrame>,
) -> Result<()> {
    let (mut sink, mut stream) = ws.split();

    let send_task = tokio::spawn(async move {
        while let Some(frame) = outgoing.recv().await {
            let text = match serde_json::to_string(&frame) {
                Ok(s) => s,
                Err(e) => {
                    warn!(error = %e, "frame serialise failed; skipping");
                    continue;
                }
            };
            if let Err(e) = sink.send(Message::Text(text.into())).await {
                warn!(error = %e, "WS send failed; closing sink");
                let _ = sink.close().await;
                return;
            }
        }
        let _ = sink.close().await;
    });

    // Run the receive loop inside a block so every exit path - including the
    // error returns for recv failures and reasoned closes - falls through to
    // the send-task cleanup below instead of leaking the sink task (and its
    // socket half) into the supervisor's error handling.
    let result = async {
        while let Some(msg) = stream.next().await {
            let msg = msg.context("WS recv failed")?;
            match msg {
                Message::Text(s) => {
                    let value: serde_json::Value = match serde_json::from_str(&s) {
                        Ok(v) => v,
                        Err(e) => {
                            warn!(error = %e, "WS text not JSON; dropping");
                            continue;
                        }
                    };
                    match TunnelFrame::from_json(value) {
                        Ok(frame) => {
                            if incoming.send(frame).await.is_err() {
                                debug!("incoming consumer dropped; ending recv loop");
                                break;
                            }
                        }
                        Err(e) => {
                            warn!(error = %e, "unparseable tunnel frame; dropping");
                        }
                    }
                }
                Message::Close(frame) => {
                    if let Some(frame) = frame {
                        let reason = frame.reason.to_string();
                        if !reason.is_empty() {
                            return Err(session_close_error(frame.code, reason).into());
                        }
                        info!(code = %frame.code, "backend closed WS");
                    } else {
                        info!("backend closed WS");
                    }
                    break;
                }
                Message::Ping(p) => debug!(len = p.len(), "got ping"),
                Message::Pong(_) => debug!("got pong"),
                Message::Binary(_) => debug!("ignoring binary frame"),
                Message::Frame(_) => {}
            }
        }
        Ok(())
    }
    .await;

    send_task.abort();
    let _ = send_task.await;
    result
}

fn session_close_error(code: CloseCode, reason: String) -> SessionCloseError {
    let normalized = reason.trim();
    if code == CloseCode::Policy {
        if normalized.eq_ignore_ascii_case("client credential revoked")
            || normalized.eq_ignore_ascii_case("client installation revoked")
        {
            return SessionCloseError::ClientCredentialRevoked;
        }
        // The backend accepts a *window* of protocol versions and closes 1008
        // when ours falls outside it. Match on the `protocol_version` token
        // anywhere in the reason rather than on a fixed prefix: the wording
        // has already changed once (from `protocol_version mismatch
        // (server=N, client=M)` to a form naming the supported range) and no
        // other 1008 reason mentions the field. See PROTOCOL.md T-62.
        if normalized.to_ascii_lowercase().contains("protocol_version") {
            return SessionCloseError::ProtocolVersionRejected { reason };
        }
        SessionCloseError::Closed {
            code: code.into(),
            reason,
        }
    } else {
        SessionCloseError::Closed {
            code: code.into(),
            reason,
        }
    }
}

// `anyhow` re-export so the public API can return its Result without callers
// needing the same dependency in scope.
#[allow(dead_code)]
fn _ensure_anyhow_used() -> Result<()> {
    Err(anyhow!("unused"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_ws_url_translates_schemes() {
        assert_eq!(
            build_ws_url("http://localhost:8000").unwrap(),
            "ws://localhost:8000/api/v1/stdio-tunnel/ws"
        );
        assert_eq!(
            build_ws_url("HTTPS://DEMO-DASHBOARD.SEALGATE.AI/").unwrap(),
            "wss://demo-dashboard.sealgate.ai/api/v1/stdio-tunnel/ws"
        );
        assert!(build_ws_url("ws://127.0.0.1:9999").is_err());
        assert!(build_ws_url("plain.example.com").is_err());
    }

    #[test]
    fn request_uses_client_credential_and_marks_it_sensitive() {
        let request =
            build_request("https://example.test", "opaque-client-token", "device-1").unwrap();
        let authorization = request.headers().get("Authorization").unwrap();
        assert_eq!(authorization, "Bearer opaque-client-token");
        assert!(authorization.is_sensitive());
    }

    #[test]
    fn upgrade_auth_statuses_are_classified_for_reauthentication() {
        assert!(ConnectError::AuthRejected { status: 401 }.needs_reauth());
        assert!(ConnectError::AuthRejected { status: 403 }.needs_reauth());
        assert!(!ConnectError::UpgradeRejected { status: 500 }.needs_reauth());
        assert!(!ConnectError::TimedOut {
            after: CONNECT_TIMEOUT
        }
        .needs_reauth());
    }

    #[tokio::test]
    async fn connect_gives_up_on_a_backend_that_accepts_but_never_answers() {
        // Accepts the TCP connection and then says nothing, like the stuck
        // backend that wedged a device in "connecting to backend" for days.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let _server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            std::future::pending::<()>().await;
            drop(socket);
        });

        let request = build_request(&format!("http://{addr}"), "token", "device-1").unwrap();
        match connect_request(request, Duration::from_millis(200)).await {
            Err(ConnectError::TimedOut { .. }) => {}
            Err(error) => panic!("expected a timeout, got {error}"),
            Ok(_) => panic!("connect must not succeed"),
        }
    }

    #[test]
    fn only_specific_policy_close_is_classified_as_reauthentication() {
        let revoked =
            session_close_error(CloseCode::Policy, "client credential revoked".to_string());
        let installation_revoked =
            session_close_error(CloseCode::Policy, "client installation revoked".to_string());
        let other_policy =
            session_close_error(CloseCode::Policy, "organization policy changed".to_string());
        let same_reason_wrong_code =
            session_close_error(CloseCode::Normal, "client credential revoked".to_string());
        assert!(revoked.needs_reauth());
        assert!(installation_revoked.needs_reauth());
        assert!(!other_policy.needs_reauth());
        assert!(!same_reason_wrong_code.needs_reauth());
    }

    #[test]
    fn protocol_rejection_requires_an_upgrade_whatever_the_wording() {
        // Every shape the backend has used or is moving to for the same
        // rejection. The daemon keys on the `protocol_version` token so a
        // reworded reason cannot silently downgrade this to a retry loop.
        for reason in [
            "protocol_version mismatch (server=1, client=0)",
            "protocol_version mismatch (client=3, server supports 2-2)",
            "protocol_version out of supported range [2, 2] (client=3)",
            "Protocol_Version out of supported range [2, 3] (client=1)",
        ] {
            let rejected = session_close_error(CloseCode::Policy, reason.to_string());
            assert!(rejected.needs_upgrade(), "should need an upgrade: {reason}");
            assert!(!rejected.needs_reauth(), "should not need reauth: {reason}");
        }
    }

    #[test]
    fn unrelated_policy_closes_are_not_upgrade_signals() {
        let replaced = session_close_error(CloseCode::Policy, "connection replaced".to_string());
        assert!(!replaced.needs_upgrade());
        assert!(replaced.replaced());
        assert!(
            !session_close_error(CloseCode::Normal, "connection replaced".to_string()).replaced()
        );
        assert!(
            !session_close_error(CloseCode::Policy, "expected client_hello".to_string())
                .needs_upgrade()
        );
        // Same reason under a non-policy code stays a plain close.
        assert!(!session_close_error(
            CloseCode::Normal,
            "protocol_version out of supported range [2, 2] (client=3)".to_string(),
        )
        .needs_upgrade());
    }
}
