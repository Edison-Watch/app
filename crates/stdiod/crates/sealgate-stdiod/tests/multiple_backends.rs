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

async fn run(home: &Path, args: &[&str]) -> std::process::Output {
    cli(home).args(args).output().await.unwrap()
}

async fn wait_until_closed(ws: &mut WebSocketStream<TcpStream>) {
    loop {
        match ws.next().await {
            Some(Ok(message)) if !message.is_close() => {}
            _ => break,
        }
    }
}

async fn ping(ws: &mut WebSocketStream<TcpStream>) {
    ws.send(Message::text(r#"{"type":"ping"}"#)).await.unwrap();
    loop {
        let message = ws.next().await.unwrap().unwrap();
        let frame: serde_json::Value = serde_json::from_str(message.to_text().unwrap()).unwrap();
        if frame["type"] == "pong" {
            break;
        }
    }
}

fn test_home(tag: &str) -> TestHome {
    let unique = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let home = std::env::temp_dir().join(format!("stdiod-{tag}-{}-{unique}", std::process::id()));
    std::fs::create_dir(&home).unwrap();
    TestHome(home)
}

#[tokio::test]
async fn discovers_a_second_backend_without_replacing_the_first_session() {
    timeout(Duration::from_secs(15), async {
        let home = test_home("profiles");
        let local = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let staging = TcpListener::bind("127.0.0.1:0").await.unwrap();
        // Without --profile, login names the profile after the backend.
        login(&home.0, &local, "local-test-key", &[]).await;
        let config = home.0.join(".config/sealgate-stdiod");
        assert!(config.join("profiles/local/config.toml").is_file());
        assert!(!config.join("config.toml").exists());

        let mut daemon = cli(&home.0)
            .arg("run")
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let pid = daemon.id().unwrap();
        let mut local_ws = handshake(&local, "local-test-key").await;

        let missing = run(&home.0, &["logout", "--profile", "missing"]).await;
        assert!(!missing.status.success());
        assert!(!config.join("profiles/missing").exists());

        let local_state = config.join("profiles/local/state.json");
        let staging_state = config.join("profiles/staging/state.json");
        wait_for_state(&local_state, "connected", pid, &local).await;

        login(
            &home.0,
            &staging,
            "staging-test-key",
            &["--profile", "staging"],
        )
        .await;
        let mut staging_ws = handshake(&staging, "staging-test-key").await;
        wait_for_state(&staging_state, "connected", pid, &staging).await;

        // Two profiles: a command without --profile must not guess.
        let ambiguous = run(&home.0, &["logout"]).await;
        assert!(!ambiguous.status.success(), "{ambiguous:?}");

        let logout = run(&home.0, &["logout", "--profile", "staging"]).await;
        assert!(logout.status.success(), "{logout:?}");
        wait_for_state(&staging_state, "needs_reauth", pid, &staging).await;
        wait_until_closed(&mut staging_ws).await;
        ping(&mut local_ws).await;
        wait_for_state(&local_state, "connected", pid, &local).await;

        // A purge must name what it deletes.
        let unnamed = run(&home.0, &["uninstall", "--purge"]).await;
        assert!(!unnamed.status.success(), "{unnamed:?}");
        assert!(config.join("profiles/staging/config.toml").is_file());

        // Purging one profile while others remain keeps the daemon running.
        let purge = run(&home.0, &["uninstall", "--purge", "--profile", "staging"]).await;
        assert!(purge.status.success(), "{purge:?}");
        assert!(!config.join("profiles/staging").exists());
        ping(&mut local_ws).await;

        // A profile an uninstaller kept but turned off disconnects.
        std::fs::write(config.join("profiles/local/disabled"), b"").unwrap();
        wait_until_closed(&mut local_ws).await;
        let listed = run(&home.0, &["profiles", "--json"]).await;
        let listed: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
        assert_eq!(listed[0]["enabled"], false);
        daemon.kill().await.unwrap();
    })
    .await
    .expect("daemon did not complete the two-backend scenario");
}

#[tokio::test]
async fn a_sign_in_in_the_config_root_moves_into_its_profile() {
    timeout(Duration::from_secs(15), async {
        let home = test_home("migrate");
        let backend = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", backend.local_addr().unwrap());
        let config = home.0.join(".config/sealgate-stdiod");
        let mut daemon = cli(&home.0)
            .arg("run")
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let pid = daemon.id().unwrap();

        // A client from before profiles writes the config root while the
        // daemon runs.
        std::fs::create_dir_all(&config).unwrap();
        std::fs::write(
            config.join("config.toml"),
            format!("backend_url = \"{url}\"\napi_key = \"root-test-key\"\n"),
        )
        .unwrap();
        let mut ws = handshake(&backend, "root-test-key").await;
        wait_for_state(
            &config.join("profiles/local/state.json"),
            "connected",
            pid,
            &backend,
        )
        .await;
        assert!(!config.join("config.toml").exists());
        ping(&mut ws).await;

        let profiles = run(&home.0, &["profiles", "--json"]).await;
        assert!(profiles.status.success(), "{profiles:?}");
        let profiles: serde_json::Value = serde_json::from_slice(&profiles.stdout).unwrap();
        assert_eq!(profiles[0]["name"], "local");
        assert_eq!(profiles[0]["backend"], url);
        assert_eq!(profiles[0]["signed_in"], true);
        daemon.kill().await.unwrap();
    })
    .await
    .expect("daemon did not move the root sign-in");
}
