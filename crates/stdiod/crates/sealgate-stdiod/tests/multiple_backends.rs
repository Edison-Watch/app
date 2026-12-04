#![cfg(unix)]

use std::{path::Path, process::Stdio, time::Duration};

use futures_util::{SinkExt, StreamExt};
use sealgate_tunnel_protocol::PROTOCOL_VERSION;
use tokio::{
    net::{TcpListener, TcpStream},
    process::Command,
    time::{sleep, timeout},
};
use tokio_tungstenite::{
    accept_hdr_async,
    tungstenite::{
        handshake::server::{Request, Response},
        Message,
    },
    WebSocketStream,
};

struct TestHome(std::path::PathBuf);

impl Drop for TestHome {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn cli(home: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_sealgate-stdiod"));
    command
        .env("HOME", home)
        // The daemon would otherwise install the agent skill for any agent
        // that CLAUDE_CONFIG_DIR, CODEX_HOME or XDG_CONFIG_HOME points at.
        .env("SEALGATE_SKIP_SKILLS", "1")
        .env_remove("SEALGATE_BACKEND_URL")
        .env_remove("SEALGATE_API_KEY")
        .env_remove("SEALGATE_DEVICE_ID")
        .env_remove("SEALGATE_DEVICE_LABEL")
        .kill_on_drop(true);
    command
}

async fn login(home: &Path, backend: &TcpListener, key: &str, profile: &[&str]) {
    let output = cli(home)
        .args([
            "login",
            "--backend",
            &format!("http://{}", backend.local_addr().unwrap()),
            "--api-key",
            key,
        ])
        .args(profile)
        .output()
        .await
        .unwrap();
    assert!(output.status.success(), "{output:?}");
}

// The WebSocket handshake callback fixes the error type.
#[allow(clippy::result_large_err)]
async fn handshake(listener: &TcpListener, key: &str) -> WebSocketStream<TcpStream> {
    let (stream, _) = listener.accept().await.unwrap();
    let mut ws = accept_hdr_async(stream, |request: &Request, response: Response| {
        assert_eq!(request.headers()["authorization"], format!("Bearer {key}"));
        Ok(response)
    })
    .await
    .unwrap();
    let hello = ws.next().await.unwrap().unwrap();
    let hello: serde_json::Value = serde_json::from_str(hello.to_text().unwrap()).unwrap();
    assert_eq!(hello["type"], "client_hello");
    ws.send(Message::text(
        serde_json::json!({
            "type": "server_hello", "protocol_version": PROTOCOL_VERSION, "servers": [],
        })
        .to_string(),
    ))
    .await
    .unwrap();
    ws
}

async fn wait_for_state(path: &Path, expected: &str, pid: u32, backend: &TcpListener) {
    loop {
        if let Ok(raw) = std::fs::read_to_string(path) {
            let state: serde_json::Value = serde_json::from_str(&raw).unwrap();
            if state["connection_state"] == expected {
                assert_eq!(state["pid"], pid);
                assert_eq!(
                    state["backend_url"],
                    format!("http://{}", backend.local_addr().unwrap())
                );
                return;
            }
        }
        sleep(Duration::from_millis(25)).await;
    }
}

#[tokio::test]
async fn discovers_a_second_backend_without_replacing_the_first_session() {
    timeout(Duration::from_secs(15), async {
        let home =
            TestHome(std::env::temp_dir().join(format!("stdiod-profiles-{}", std::process::id())));
        std::fs::create_dir(&home.0).unwrap();
        let default = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let staging = TcpListener::bind("127.0.0.1:0").await.unwrap();
        login(&home.0, &default, "default-test-key", &[]).await;
        let mut daemon = cli(&home.0)
            .arg("run")
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let pid = daemon.id().unwrap();
        let mut default_ws = handshake(&default, "default-test-key").await;

        let config = home.0.join(".config/sealgate-stdiod");
        let missing = cli(&home.0)
            .args(["logout", "--profile", "missing"])
            .output()
            .await
            .unwrap();
        assert!(!missing.status.success());
        assert!(!config.join("profiles/missing").exists());

        let default_state = config.join("state.json");
        let staging_state = config.join("profiles/staging/state.json");
        wait_for_state(&default_state, "connected", pid, &default).await;

        login(
            &home.0,
            &staging,
            "staging-test-key",
            &["--profile", "staging"],
        )
        .await;
        let mut staging_ws = handshake(&staging, "staging-test-key").await;
        wait_for_state(&staging_state, "connected", pid, &staging).await;

        let logout = cli(&home.0)
            .args(["logout", "--profile", "staging"])
            .output()
            .await
            .unwrap();
        assert!(logout.status.success(), "{logout:?}");
        wait_for_state(&staging_state, "needs_reauth", pid, &staging).await;
        loop {
            match staging_ws.next().await {
                Some(Ok(message)) if !message.is_close() => {}
                _ => break,
            }
        }
        default_ws
            .send(Message::text(r#"{"type":"ping"}"#))
            .await
            .unwrap();
        loop {
            let message = default_ws.next().await.unwrap().unwrap();
            let frame: serde_json::Value =
                serde_json::from_str(message.to_text().unwrap()).unwrap();
            if frame["type"] == "pong" {
                break;
            }
        }
        wait_for_state(&default_state, "connected", pid, &default).await;
        daemon.kill().await.unwrap();
    })
    .await
    .expect("daemon did not complete the two-backend scenario");
}
