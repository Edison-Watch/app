//! Daemon supervisor: connects to the backend, reconciles desired state,
//! routes MCP frames between the WS and child subprocesses.
//!
//! Connection lifecycle:
//!
//! 1. Outer ``run`` loop keeps a long-lived [`Supervisor`] across WS
//!    reconnects. Children survive transient disconnects - their
//!    [`OutgoingHandle`] is rewired on each new WS so MCP frames keep
//!    flowing without restarting subprocesses.
//! 2. Each inner attempt: open WS → wire ``OutgoingHandle`` → send
//!    ``client_hello`` → spawn a heartbeat task → drain incoming frames
//!    until the WS closes.
//! 3. On disconnect we clear the handle (so children drop frames silently
//!    until reconnect) and back off with exponential delay + jitter.
//! 4. Auth failures (401/403) enter ``needs_reauth`` and wait for the
//!    on-disk credential to change before reconnecting.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use anyhow::{bail, Result};
use sealgate_tunnel_protocol::{
    ClientHello, DeviceSettingsUpdate, McpFrame, ServerHello, TunnelError, TunnelFrame,
    CAPABILITY_DEVICE_SETTINGS, PROTOCOL_VERSION,
};
use tokio::sync::{mpsc, watch, Mutex};
use tokio::time::sleep;
use tracing::{debug, info, warn, Instrument};

pub use crate::daemon_auth::RunArgs;
use crate::daemon_auth::{
    connection_error_message, is_auth_rejection, is_protocol_rejection, requires_child_reset,
    ResolveRunError, ResolvedRun,
};
use crate::env_store::EnvStore;
use crate::power::controller::{KeepAwake, ReportTarget};
use crate::state::{ConnectionState, State, StateWriter};
use crate::supervisor::Supervisor;
use crate::tunnel::{self, OutgoingHandle};
use crate::{config, paths};

// The daemon pings every 15s and considers the connection dead if no pong
// arrives within HEARTBEAT_STALE_AFTER. On stale, the WS is closed and
// the outer reconnect loop kicks in.
const HEARTBEAT_INTERVAL: Duration = Duration::from_secs(15);
const HEARTBEAT_STALE_AFTER: Duration = Duration::from_secs(25);

// If the wall-clock gap between heartbeat ticks far exceeds the interval, the
// machine slept/suspended: the socket is almost certainly dead and the monotonic
// clock paused during sleep (so HEARTBEAT_STALE_AFTER would be measured from wake).
// Tear down immediately on resume instead of waiting it out.
const HEARTBEAT_RESUME_GAP: Duration = Duration::from_secs(45);

// Exponential backoff with jitter, capped so reconnects stay responsive.
const BACKOFF_MIN: Duration = Duration::from_secs(1);
const BACKOFF_MAX: Duration = Duration::from_secs(30);
const CONFIG_POLL_INTERVAL: Duration = Duration::from_secs(1);

pub async fn run(args: RunArgs) -> Result<()> {
    #[cfg(windows)]
    crate::platform::windows::kill_children_on_exit();
    crate::proc::init_child_env().await;

    let (shutdown, signal) = watch::channel(false);
    let mut sessions = tokio::task::JoinSet::new();
    let mut active_profiles = HashSet::new();
    let mut poll = tokio::time::interval(CONFIG_POLL_INTERVAL);
    let stop = crate::process_shutdown::wait();
    tokio::pin!(stop);

    let outcome = loop {
        tokio::select! {
            _ = &mut stop => break Ok(()),
            _ = poll.tick() => {
                // The default may be waiting for its first login. A named
                // profile joins the daemon only after its config is saved.
                if active_profiles.insert(None) {
                    sessions.spawn(run_profile(None, args.clone(), signal.clone()));
                }
                match paths::profile_names() {
                    Ok(names) => {
                        for name in names {
                            let profile = Some(name);
                            if active_profiles.insert(profile.clone()) {
                                sessions.spawn(run_profile(profile, RunArgs::default(), signal.clone()));
                            }
                        }
                    }
                    Err(error) => warn!(%error, "could not discover backend profiles"),
                }
            }
            Some(result) = sessions.join_next() => match result {
                Ok((None, Err(error))) if args.has_overrides() => break Err(error),
                Ok((profile, result)) => {
                    if let Err(error) = result {
                        warn!(profile = profile.as_deref().unwrap_or("default"), %error, "backend session stopped; will retry");
                    }
                    active_profiles.remove(&profile);
                }
                Err(error) => break Err(error.into()),
            },
        }
    };

    shutdown.send_replace(true);
    while let Some(result) = sessions.join_next().await {
        let (profile, result) = result?;
        if let Err(error) = result {
            warn!(profile = profile.as_deref().unwrap_or("default"), %error, "backend session failed during shutdown");
        }
    }
    outcome
}

async fn run_profile(
    profile: Option<String>,
    args: RunArgs,
    signal: watch::Receiver<bool>,
) -> (Option<String>, Result<()>) {
    let span = tracing::info_span!(
        "backend_session",
        profile = profile.as_deref().unwrap_or("default")
    );
    let result = paths::with_profile(profile.clone(), run_backend(args, signal))
        .instrument(span)
        .await;
    (profile, result)
}

async fn wait_for_shutdown(mut signal: watch::Receiver<bool>) {
    let _ = signal.wait_for(|shutdown| *shutdown).await;
}

async fn run_backend(args: RunArgs, signal: watch::Receiver<bool>) -> Result<()> {
    let shutdown_signal = wait_for_shutdown(signal);
    tokio::pin!(shutdown_signal);
    let initial = ResolvedRun::from_args(&args);
    // The keep-awake status from the previous run: its local choice applies
    // while config.toml cannot be read. Its dashboard value applies until the
    // backend sends one, but only for the same backend and device: after a
    // login to another account or backend, it starts as off.
    let previous_keep_awake = State::load()
        .ok()
        .and_then(|state| previous_keep_awake(state, initial.as_ref().ok()));
    let writer = StateWriter::new_at(
        State {
            backend_url: initial.as_ref().ok().map(|value| value.backend.clone()),
            device_id: initial.as_ref().ok().map(|value| value.device_id.clone()),
            device_label: initial.as_ref().ok().map(|value| value.label.clone()),
            pid: Some(std::process::id()),
            ..State::default()
        },
        paths::state_file()?,
    );
    writer.update(|_| {}).await;
    let keep_awake = KeepAwake::start(previous_keep_awake, writer.clone(), paths::config_file()?);
    let mut resolved = match initial {
        Ok(resolved) => resolved,
        Err(ResolveRunError::AwaitingLogin) => {
            writer
                .update(|state| {
                    state.connection_state = ConnectionState::NeedsReauth;
                    state.last_error = Some(
                        "credentials are missing or incomplete; run `sealgate-stdiod login`".into(),
                    );
                })
                .await;
            loop {
                tokio::select! {
                    _ = &mut shutdown_signal => return Ok(()),
                    _ = sleep(CONFIG_POLL_INTERVAL) => {}
                }
                if let Ok(resolved) = ResolvedRun::from_args(&args) {
                    break resolved;
                }
            }
        }
        Err(error) => return Err(error.into()),
    };
    writer
        .update(|state| {
            state.connection_state = ConnectionState::Starting;
            state.backend_url = Some(resolved.backend.clone());
            state.device_id = Some(resolved.device_id.clone());
            state.device_label = Some(resolved.label.clone());
            state.last_error = None;
        })
        .await;

    // The supervisor - and the broker handle the children depend on -
    // live across reconnects. ``apply_snapshot`` on each new WS will
    // diff and reconcile.
    let outgoing = OutgoingHandle::new();

    let env_namespace = resolved.env_namespace();
    let env_store = EnvStore::open_for(env_namespace.as_deref())?;
    let supervisor = Arc::new(Mutex::new(Supervisor::new(
        outgoing.clone(),
        writer.clone(),
        env_store,
    )));

    let mut backoff = BACKOFF_MIN;
    loop {
        let result = tokio::select! {
            result = run_one_session(&resolved, &args, supervisor.clone(), &outgoing, &writer, &keep_awake) => result,
            _ = &mut shutdown_signal => {
                outgoing.clear();
                supervisor.lock().await.shutdown_children().await;
                return Ok(());
            }
        };
        outgoing.clear();
        keep_awake.session_ended();
        let needs_reauth = result.as_ref().err().is_some_and(is_auth_rejection);
        let needs_upgrade = result.as_ref().err().is_some_and(is_protocol_rejection);
        let wait_limit = if needs_reauth || needs_upgrade {
            supervisor.lock().await.shutdown_children().await;
            let message = result
                .as_ref()
                .err()
                .map(|error| connection_error_message(error, &resolved))
                .unwrap_or_else(|| "backend rejected the credential".into());
            if needs_upgrade {
                warn!("backend rejected the tunnel protocol; waiting for an upgrade");
            } else {
                warn!("backend rejected the credential; waiting for login");
                // The dashboard value belonged to the rejected credential.
                reset_dashboard_value(&keep_awake).await;
            }
            writer
                .update(|state| {
                    state.connection_state = if needs_upgrade {
                        ConnectionState::NeedsUpgrade
                    } else {
                        ConnectionState::NeedsReauth
                    };
                    state.last_error = Some(message);
                })
                .await;
            backoff = BACKOFF_MIN;
            None
        } else {
            match &result {
                Ok(()) => {
                    info!("WS session ended cleanly; reconnecting");
                    backoff = BACKOFF_MIN;
                    writer
                        .update(|state| {
                            state.connection_state = ConnectionState::Reconnecting;
                            state.last_error = None;
                        })
                        .await;
                }
                Err(error) => {
                    let message = connection_error_message(error, &resolved);
                    warn!(error = %message, "WS session ended with error; will retry");
                    writer
                        .update(|state| {
                            state.connection_state = ConnectionState::Reconnecting;
                            state.last_error = Some(message);
                        })
                        .await;
                }
            }
            Some(jittered(backoff))
        };
        if let Some(delay) = wait_limit {
            info!(?delay, "waiting before reconnect");
        }
        let next = tokio::select! {
            next = wait_for_config(&resolved, &args, wait_limit, supervisor.clone(), &writer, &keep_awake) => next,
            _ = &mut shutdown_signal => {
                outgoing.clear();
                supervisor.lock().await.shutdown_children().await;
                return Ok(());
            }
        };
        let changed = !resolved.same_connection(&next);
        // A dashboard value belongs to one backend and device. After a login
        // to another one, it is off until that backend sends its own.
        if !same_identity(&resolved, &next) {
            reset_dashboard_value(&keep_awake).await;
        }
        let reset_children = requires_child_reset(&resolved, &next);
        let current_env_namespace = resolved.env_namespace();
        let next_env_namespace = next.env_namespace();
        if current_env_namespace != next_env_namespace {
            let env_store = match EnvStore::open_for(next_env_namespace.as_deref()) {
                Ok(store) => store,
                Err(error) => {
                    supervisor.lock().await.shutdown_children().await;
                    return Err(error);
                }
            };
            supervisor.lock().await.switch_env_store(env_store).await;
        } else if reset_children {
            supervisor.lock().await.shutdown_children().await;
        }
        writer
            .update(|state| {
                state.connection_state = ConnectionState::Reconnecting;
                state.backend_url = Some(next.backend.clone());
                state.device_id = Some(next.device_id.clone());
                state.device_label = Some(next.label.clone());
                state.last_error = None;
            })
            .await;
        resolved = next;
        backoff = if changed {
            BACKOFF_MIN
        } else {
            (backoff * 2).min(BACKOFF_MAX)
        };
    }
}

/// Reset the keep-awake dashboard value to off and wait until the
/// controller applied it, so the next `client_hello` carries the new state.
/// The wait runs on the blocking pool, off the async workers.
async fn reset_dashboard_value(keep_awake: &KeepAwake) {
    let keep_awake = keep_awake.clone();
    let _ = tokio::task::spawn_blocking(move || keep_awake.reset_desired()).await;
}

/// Whether two connections belong to the same backend and device, so that a
/// dashboard value from one applies to the other.
fn same_identity(left: &ResolvedRun, right: &ResolvedRun) -> bool {
    // A new legacy API key on the same backend and device can belong to
    // another account, as `requires_child_reset` also assumes.
    let same_legacy_key = !(left.credential_kind == config::CredentialKind::LegacyApiKey
        && (right.credential_kind != left.credential_kind || right.credential != left.credential));
    same_legacy_key && identity_matches(Some(&left.device_id), Some(&left.backend), right)
}

/// The one identity rule, shared by the startup check (`previous_keep_awake`)
/// and the runtime check (`same_identity`): the same device on the same
/// backend.
fn identity_matches(device_id: Option<&str>, backend: Option<&str>, current: &ResolvedRun) -> bool {
    device_id == Some(current.device_id.as_str()) && config::same_backend(backend, &current.backend)
}

/// The keep-awake status to start from, from the previous run's state. The
/// dashboard value is kept only when the backend and device are the same as
/// now; the local choice always is.
fn previous_keep_awake(
    state: State,
    current: Option<&ResolvedRun>,
) -> Option<crate::power::KeepAwakeStatus> {
    let mut status = state.keep_awake?;
    let same = current.is_some_and(|current| {
        identity_matches(
            state.device_id.as_deref(),
            state.backend_url.as_deref(),
            current,
        )
    });
    if !same {
        status.desired = false;
    }
    Some(status)
}

/// Wait until the normal retry deadline or until a changed usable config is
/// observed. If credentials disappear (logout), pause indefinitely until a
/// subsequent login produces a usable selection.
async fn wait_for_config(
    current: &ResolvedRun,
    args: &RunArgs,
    wait_limit: Option<Duration>,
    supervisor: Arc<Mutex<Supervisor>>,
    writer: &StateWriter,
    keep_awake: &KeepAwake,
) -> ResolvedRun {
    let deadline = wait_limit.and_then(|delay| Instant::now().checked_add(delay));
    let mut saw_unusable_config = false;
    loop {
        match ResolvedRun::from_args(args) {
            Ok(next) if !current.same_connection(&next) || saw_unusable_config => return next,
            Ok(_) => {}
            Err(_) => {
                if !saw_unusable_config {
                    supervisor.lock().await.shutdown_children().await;
                    // Logged out: the dashboard value belonged to that login.
                    reset_dashboard_value(keep_awake).await;
                    writer
                        .update(|state| {
                            state.connection_state = ConnectionState::NeedsReauth;
                            state.last_error = Some(
                                "credentials were removed or are incomplete; run `sealgate-stdiod login`"
                                    .into(),
                            );
                        })
                        .await;
                }
                saw_unusable_config = true;
            }
        }

        if !saw_unusable_config && deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            return current.clone();
        }
        let sleep_for = deadline
            .filter(|_| !saw_unusable_config)
            .map(|deadline| {
                deadline
                    .saturating_duration_since(Instant::now())
                    .min(CONFIG_POLL_INTERVAL)
            })
            .unwrap_or(CONFIG_POLL_INTERVAL);
        sleep(sleep_for).await;
    }
}

async fn wait_for_connection_change(
    current: &ResolvedRun,
    args: &RunArgs,
    supervisor: Arc<Mutex<Supervisor>>,
) {
    loop {
        sleep(CONFIG_POLL_INTERVAL).await;
        match ResolvedRun::from_args(args) {
            Ok(next) if !current.same_connection(&next) => {
                if requires_child_reset(current, &next) {
                    supervisor.lock().await.shutdown_children().await;
                }
                return;
            }
            Err(_) => {
                supervisor.lock().await.shutdown_children().await;
                return;
            }
            Ok(_) => {}
        }
    }
}

// A shutdown can cancel run_one_session while any of its tasks are still
// running. Dropping a JoinHandle alone would leave that task detached.
#[derive(Default)]
struct SessionTasks(Vec<tokio::task::AbortHandle>);

impl Drop for SessionTasks {
    fn drop(&mut self) {
        for task in &self.0 {
            task.abort();
        }
    }
}

/// One connect + drain pass. Returns Ok when the WS closed cleanly (we'll
/// reconnect), Err on connect failure.
async fn run_one_session(
    args: &ResolvedRun,
    run_args: &RunArgs,
    supervisor: Arc<Mutex<Supervisor>>,
    outgoing: &OutgoingHandle,
    writer: &StateWriter,
    keep_awake: &KeepAwake,
) -> Result<()> {
    let ws = tunnel::connect(&args.backend, &args.credential, &args.device_id).await?;
    // The WS upgrade means auth + the org feature flag passed, but the state
    // only flips to Connected on server_hello (see drain_incoming): the
    // backend registers the device between the upgrade and that frame, and
    // a client request submitted in that gap is refused as "device not
    // registered".

    let (outgoing_tx, outgoing_rx) = mpsc::channel::<TunnelFrame>(64);
    let (incoming_tx, mut incoming_rx) = mpsc::channel::<TunnelFrame>(64);

    // Wire the broker before any task can publish a frame.
    outgoing.set(outgoing_tx);

    let mut tasks = SessionTasks::default();
    let mut ws_task = tokio::spawn(tunnel::run_frame_loop(ws, outgoing_rx, incoming_tx));
    tasks.0.push(ws_task.abort_handle());

    // client_hello: announce which servers we already have running so the
    // backend can reconcile.
    let currently_running = supervisor
        .lock()
        .await
        .children
        .iter()
        .filter(|(_, child)| !child.has_exited())
        .map(|(id, _)| id.clone())
        .collect::<Vec<_>>();
    let keep_awake_sent = keep_awake.status();
    let resume_sent = keep_awake.resume_snapshot();
    outgoing
        .send(TunnelFrame::ClientHello(ClientHello {
            protocol_version: PROTOCOL_VERSION,
            device_id: args.device_id.clone(),
            hostname: config::hostname(),
            label: args.label.clone(),
            os: config::current_os(),
            client_version: crate::DAEMON_VERSION.to_string(),
            currently_running,
            // Keep-awake is Windows-only. Elsewhere the daemon sends no
            // capability, so the backend never sends it device settings.
            capabilities: keep_awake_sent
                .map(|_| vec![CAPABILITY_DEVICE_SETTINGS.to_string()])
                .unwrap_or_default(),
            keep_awake_local: keep_awake_sent.map(|sent| sent.local.as_str().to_string()),
            keep_awake_effective: keep_awake_sent.map(|sent| sent.effective.as_str().to_string()),
            last_gap_was_sleep: resume_sent.slept,
        }))
        .await;

    // Heartbeat. ``last_pong`` is bumped by every inbound frame (Pong or
    // anything else - any traffic means the backend is alive).
    let last_pong = Arc::new(Mutex::new(Instant::now()));
    let mut hb_task = {
        let outgoing = outgoing.clone();
        let last_pong = last_pong.clone();
        tokio::spawn(heartbeat(outgoing, last_pong, keep_awake.clone()))
    };

    tasks.0.push(hb_task.abort_handle());

    // Children that exit on their own are started again, with backoff
    // (Supervisor::respawn_exited). Only after server_hello: a respawn sends
    // frames the backend refuses before it has registered the device, and the
    // snapshot in server_hello may drop the server altogether.
    let (hello_tx, mut hello_rx) = watch::channel(false);
    let respawn_task = {
        let supervisor = supervisor.clone();
        tokio::spawn(async move {
            if hello_rx.wait_for(|seen| *seen).await.is_err() {
                return;
            }
            let mut tick = tokio::time::interval(std::time::Duration::from_secs(1));
            loop {
                tick.tick().await;
                supervisor
                    .lock()
                    .await
                    .respawn_exited(std::time::Instant::now())
                    .await;
            }
        })
    };

    tasks.0.push(respawn_task.abort_handle());

    let session = SessionContext {
        keep_awake,
        target: ReportTarget {
            backend: args.backend.clone(),
            credential: args.credential.clone(),
            device_id: args.device_id.clone(),
        },
        sent: keep_awake_sent,
        resume_sent,
    };
    tokio::select! {
        biased;
        r = drain_incoming(supervisor.clone(), &mut incoming_rx, last_pong, writer, &hello_tx, &session) => match r {
            Ok(()) => websocket_task_result(&mut ws_task).await,
            Err(error) => Err(error),
        },
        result = &mut ws_task => match result {
            Ok(result) => result,
            Err(error) => Err(anyhow::Error::from(error).context("WebSocket task failed")),
        },
        _ = &mut hb_task => {
            warn!("heartbeat: stale connection, tearing down session to reconnect");
            Ok(())
        },
        _ = wait_for_connection_change(args, run_args, supervisor) => {
            info!("configuration changed; restarting authenticated session");
            Ok(())
        }
    }
}

async fn websocket_task_result(task: &mut tokio::task::JoinHandle<Result<()>>) -> Result<()> {
    match task.await {
        Ok(result) => result,
        Err(error) => Err(anyhow::Error::from(error).context("WebSocket task failed")),
    }
}

/// What `drain_incoming` needs to hand keep-awake data to the controller.
struct SessionContext<'a> {
    keep_awake: &'a KeepAwake,
    target: ReportTarget,
    /// The keep-awake status that this session's `client_hello` carried, or
    /// `None` where keep-awake is not offered.
    sent: Option<crate::power::KeepAwakeStatus>,
    /// The sleep flag that this session's `client_hello` carried.
    resume_sent: crate::power::controller::ResumeToken,
}

async fn drain_incoming(
    supervisor: Arc<Mutex<Supervisor>>,
    incoming_rx: &mut mpsc::Receiver<TunnelFrame>,
    last_pong: Arc<Mutex<Instant>>,
    writer: &StateWriter,
    hello: &watch::Sender<bool>,
    session: &SessionContext<'_>,
) -> Result<()> {
    while let Some(frame) = incoming_rx.recv().await {
        // Any inbound traffic counts as liveness, not just pongs.
        *last_pong.lock().await = Instant::now();

        let mut sup = supervisor.lock().await;
        match frame {
            TunnelFrame::ServerHello(ServerHello {
                protocol_version,
                servers,
                update,
                device_settings,
            }) => {
                info!(
                    protocol_version,
                    server_count = servers.len(),
                    "received server_hello"
                );
                if let Some(hint) = &update {
                    warn!(
                        latest = %hint.latest,
                        "{} ({})",
                        crate::update::describe(hint),
                        crate::update::install_source().how_to_update()
                    );
                }
                // The backend is the source of truth on version compatibility:
                // it accepts a client_hello whose protocol_version falls inside
                // its supported window and closes with 1008 otherwise. Reaching
                // server_hello means the pair was judged compatible, so a
                // differing value here is informational and MUST NOT end the
                // session (PROTOCOL.md T-09, T-13).
                if protocol_version != PROTOCOL_VERSION {
                    info!(
                        backend_version = protocol_version,
                        local_version = PROTOCOL_VERSION,
                        "backend speaks a different protocol_version; it accepted our handshake, continuing"
                    );
                }
                // The backend has registered this device by the time it sends
                // server_hello, so this is the point at which "connected"
                // becomes true for anyone reading state.json (the installer
                // waits on it before submitting a server request).
                writer
                    .update(|s| {
                        s.connection_state = ConnectionState::Connected;
                        s.last_connected_at = Some(chrono::Utc::now());
                        s.last_error = None;
                        // Every hello replaces it: an absent hint means the
                        // daemon is current, so a stale one must not linger.
                        s.update = update;
                    })
                    .await;
                // A backend without device settings has no dashboard value,
                // which means off.
                session
                    .keep_awake
                    .set_desired(device_settings.is_some_and(|settings| settings.keep_awake));
                // The backend has the sleep flag from client_hello now.
                session.keep_awake.clear_resume(session.resume_sent);
                if let Some(sent) = session.sent {
                    session
                        .keep_awake
                        .session_started(session.target.clone(), sent);
                }
                sup.apply_snapshot(servers).await;
                hello.send_replace(true);
            }
            TunnelFrame::DesiredStateUpdate(update) => sup.apply_delta(update).await,
            TunnelFrame::DeviceSettingsUpdate(DeviceSettingsUpdate { device_settings }) => {
                info!(
                    keep_awake = device_settings.keep_awake,
                    "received device_settings_update"
                );
                session.keep_awake.set_desired(device_settings.keep_awake);
            }
            TunnelFrame::McpFrame(McpFrame { server_id, frame }) => {
                let mut restart_unresponsive = false;
                let terminal_error = if let Some(child) = sup.children.get_mut(&server_id) {
                    if child.has_exited() {
                        child.take_terminal_error().await
                    } else {
                        match child.outbound_tx.try_send(frame) {
                            Ok(()) => None,
                            Err(mpsc::error::TrySendError::Closed(_)) => {
                                warn!(server_id = %server_id, "child outbound channel closed");
                                child.take_terminal_error().await
                            }
                            Err(mpsc::error::TrySendError::Full(_)) => {
                                warn!(
                                    server_id = %server_id,
                                    "child outbound queue full; restarting unresponsive server"
                                );
                                restart_unresponsive = true;
                                Some(TunnelError {
                                    server_id: Some(server_id.clone()),
                                    related_jsonrpc_id: None,
                                    code: "server_unresponsive".into(),
                                    message: "Local MCP process stopped accepting requests; restarting it.".into(),
                                })
                            }
                        }
                    }
                } else {
                    warn!(server_id = %server_id, "mcp_frame for unknown server; dropping");
                    None
                };
                if let Some(error) = terminal_error {
                    sup.tunnel_outgoing
                        .send(TunnelFrame::TunnelError(error))
                        .await;
                }
                if restart_unresponsive {
                    sup.restart_unresponsive(&server_id).await;
                }
            }
            TunnelFrame::TunnelError(err) => {
                warn!(
                    code = %err.code,
                    server_id = err.server_id.as_deref(),
                    "tunnel_error from backend"
                );
                // Device-wide (server_id=None) errors are soft rejections like
                // the ``stdio_tunnel_disabled`` org feature flag. Bail so the
                // outer reconnect loop persists the friendly message into
                // state.last_error - if we wrote it directly the loop's
                // Ok-branch (triggered by the backend's graceful close that
                // follows) would clear it again.
                if err.server_id.is_none() {
                    bail!("{}", err.message);
                }
            }
            TunnelFrame::Ping(_) => {
                drop(sup); // release before awaiting
                sup = supervisor.lock().await; // and re-acquire (no-op pattern keeps borrow checker happy)
                let _ = &sup;
                // (We just need to send a Pong. Use the broker so we don't
                // need to plumb the raw sender in here.)
                sup.tunnel_outgoing
                    .send(TunnelFrame::Pong(Default::default()))
                    .await;
            }
            TunnelFrame::ServerEnvUpdate(update) => {
                debug!(
                    server_id = %update.server_id,
                    env_keys = update.env.len(),
                    "applying server_env_update",
                );
                sup.apply_env_update(update.server_id, update.env).await;
            }
            TunnelFrame::ServerSpecUpdate(update) => {
                debug!(
                    server_id = %update.server_id,
                    env_keys = update.env.as_ref().map(|e| e.len()).unwrap_or(0),
                    templated_args = update.templated_args.as_ref().map(|t| t.len()).unwrap_or(0),
                    "applying server_spec_update",
                );
                sup.apply_spec_update(update).await;
            }
            TunnelFrame::ServerSpawnResult(_)
            | TunnelFrame::ClientHello(_)
            | TunnelFrame::Pong(_) => {
                // These frames are daemon→backend only, or liveness already handled above.
            }
        }
    }
    Ok(())
}

async fn heartbeat(
    outgoing: OutgoingHandle,
    last_pong: Arc<Mutex<Instant>>,
    keep_awake: KeepAwake,
) {
    let mut tick = tokio::time::interval(HEARTBEAT_INTERVAL);
    // ``MissedTickBehavior::Delay`` so we don't burst pings after a pause.
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut last_tick_wall = SystemTime::now();
    loop {
        tick.tick().await;

        // Detect a resume-from-sleep: a wall-clock jump much larger than the
        // interval means the process was frozen. Reconnect now rather than waiting
        // out the (monotonic) stale window, which only starts counting from wake.
        let now_wall = SystemTime::now();
        let wall_gap = now_wall.duration_since(last_tick_wall).unwrap_or_default();
        last_tick_wall = now_wall;
        if wall_gap > HEARTBEAT_RESUME_GAP {
            warn!(
                ?wall_gap,
                "heartbeat: large wall-clock gap (system resumed?), reconnecting"
            );
            // The next client_hello tells the backend that this disconnect
            // was a sleep, so it can tell "asleep" apart from "offline".
            keep_awake.note_resume();
            outgoing.clear();
            return;
        }

        let stale = {
            let last = *last_pong.lock().await;
            Instant::now().saturating_duration_since(last)
        };
        if stale > HEARTBEAT_STALE_AFTER {
            warn!(
                ?stale,
                "heartbeat: no traffic from backend, closing connection"
            );
            // Dropping the only OutgoingHandle clone in our scope doesn't
            // close the underlying sender (the supervisor still holds one).
            // The cleanest way to force-close is to clear the broker so the
            // WS send task's channel drains and exits - but the WS task
            // also reads from the wire, and the read won't return until the
            // backend writes. We rely on the WS task's own keepalive and on
            // the supervisor-level reconnect; for v1.1 we'll add an
            // explicit ws-close signal here.
            outgoing.clear();
            return;
        }
        debug!("heartbeat: sending ping");
        outgoing.send(TunnelFrame::Ping(Default::default())).await;
    }
}

fn jittered(base: Duration) -> Duration {
    // ±25% jitter, computed without bringing in a full RNG crate. Uses the
    // process-monotonic nanos as a quick & dirty entropy source - fine for
    // backoff dispersion.
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0) as u64;
    let pct = (nanos % 51) as i64 - 25; // -25..=+25
    let base_ms = base.as_millis() as i64;
    let delta_ms = (base_ms * pct) / 100;
    let final_ms = (base_ms + delta_ms).max(0) as u64;
    Duration::from_millis(final_ms)
}

#[cfg(test)]
#[path = "daemon_tests.rs"]
mod tests;
