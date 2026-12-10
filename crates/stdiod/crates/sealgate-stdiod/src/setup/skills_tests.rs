//! Tests for `setup/skills.rs`.

use std::collections::HashMap;

use super::*;

/// Serializes the tests that use the process-wide in-flight slot.
static IN_FLIGHT_TESTS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

fn temp_dir(test: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("stdiod-skills-{}-{test}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// The exact command lines, pinned CLI version included.
#[test]
fn builds_the_pinned_command_lines() {
    assert_eq!(
        add_args().join(" "),
        "-y skills@1.10.1 add Edison-Watch/sealgate-mcp --skill sealgate-gateway -g -y"
    );
    assert_eq!(
        remove_args().join(" "),
        "-y skills@1.10.1 remove sealgate-gateway -g -y"
    );
}

#[test]
fn the_daemon_installs_until_this_version_is_recorded() {
    assert!(Stamp::default().daemon_should_install());
    let current = Stamp {
        installed: Some(Installed::current()),
        ..Stamp::default()
    };
    assert!(!current.daemon_should_install());
    // A release that bumps the pinned CLI (or the skill) installs again.
    let older = Stamp {
        installed: Some(Installed {
            cli: "skills@1.9.0".into(),
            ..Installed::current()
        }),
        ..Stamp::default()
    };
    assert!(older.daemon_should_install());
}

#[test]
fn an_opt_out_stops_the_daemon_install() {
    let skipped = Stamp {
        skip: true,
        ..Stamp::default()
    };
    assert!(!skipped.daemon_should_install());
}

#[test]
fn the_stamp_round_trips_and_an_empty_one_is_no_file() {
    let path = temp_dir("stamp").join("skills.json");
    assert_eq!(Stamp::load(&path), Stamp::default());

    let stamp = Stamp {
        installed: Some(Installed::current()),
        ..Stamp::default()
    };
    stamp.save(&path).unwrap();
    assert_eq!(Stamp::load(&path), stamp);
    let body: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(
        body,
        json!({ "installed": {
            "source": "Edison-Watch/sealgate-mcp",
            "skill": "sealgate-gateway",
            "cli": "skills@1.10.1",
        } })
    );

    Stamp::default().save(&path).unwrap();
    assert!(!path.exists());
    Stamp::default().save(&path).unwrap();
}

#[test]
fn an_unreadable_stamp_installs_again() {
    let path = temp_dir("garbage").join("skills.json");
    std::fs::write(&path, b"not json").unwrap();
    assert!(Stamp::load(&path).daemon_should_install());
}

#[test]
fn the_skip_variable_reads_like_disable_telemetry() {
    assert!(skip_requested(Some("1")));
    assert!(skip_requested(Some("true")));
    assert!(skip_requested(Some(" yes ")));
    assert!(!skip_requested(None));
    assert!(!skip_requested(Some("")));
    assert!(!skip_requested(Some("0")));
    assert!(!skip_requested(Some("FALSE")));
}

#[test]
fn finds_agents_by_their_folders_and_overrides() {
    let home = temp_dir("agents");
    let none = |_: &str| None;
    assert!(found_agents(&home, none).is_empty());

    std::fs::create_dir_all(home.join(".claude")).unwrap();
    std::fs::create_dir_all(home.join(".config/opencode")).unwrap();
    assert_eq!(found_agents(&home, none), vec!["Claude Code", "OpenCode"]);

    // CLAUDE_CONFIG_DIR and XDG_CONFIG_HOME move where the CLI looks.
    let elsewhere = home.join("elsewhere");
    std::fs::create_dir_all(elsewhere.join("goose")).unwrap();
    let vars = HashMap::from([
        ("CLAUDE_CONFIG_DIR", home.join("no-claude")),
        ("XDG_CONFIG_HOME", elsewhere),
    ]);
    let var = |name: &str| vars.get(name).map(|p| p.display().to_string());
    assert_eq!(found_agents(&home, var), vec!["Goose"]);
}

#[test]
fn a_failure_reports_the_last_plain_lines() {
    let output = "\u{1b}[?25l│\n\u{1b}[31m■  Failed to clone\u{1b}[39m\n\nnpm notice New major version\n└  No skills found\n";
    assert_eq!(
        last_lines(output),
        "│ ■  Failed to clone └  No skills found"
    );
}

#[tokio::test]
async fn the_lock_keeps_a_second_run_out() {
    let path = temp_dir("lock").join("skills.json");
    let held = try_lock(&path).unwrap().expect("first lock");
    assert!(try_lock(&path).unwrap().is_none());
    drop(held);
    // A child that another test forked while the lock was held keeps a copy
    // of the locked descriptor until its own exec, so allow it a moment.
    let mut freed = false;
    for _ in 0..50 {
        if try_lock(&path).unwrap().is_some() {
            freed = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(freed, "the lock stayed held after its owner dropped it");
}

/// An install that started but did not finish may have written part of the
/// skill: removal covers it, and the daemon still installs.
#[test]
fn an_unfinished_install_is_ours_to_remove() {
    assert!(!Stamp::default().ours_to_remove());
    let pending = Stamp {
        pending: true,
        ..Stamp::default()
    };
    assert!(pending.ours_to_remove());
    assert!(pending.daemon_should_install());
    let installed = Stamp {
        installed: Some(Installed::current()),
        ..Stamp::default()
    };
    assert!(installed.ours_to_remove());
}

/// On shutdown the daemon stops the CLI it is running, with what it started.
#[cfg(unix)]
#[tokio::test]
async fn stop_in_flight_ends_the_whole_tree() {
    let _guard = IN_FLIGHT_TESTS.lock().await;
    let mut cmd = tokio::process::Command::new("/bin/sh");
    cmd.args(["-c", "sleep 30 & wait"]).process_group(0);
    let mut child = cmd.spawn().unwrap();
    set_in_flight(child.id());
    stop_in_flight().await;
    let status = tokio::time::timeout(Duration::from_secs(5), child.wait())
        .await
        .expect("the CLI should have stopped")
        .unwrap();
    assert!(!status.success());
    assert!(IN_FLIGHT.lock().unwrap().is_none());
    stop_in_flight().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_timeout_ends_the_whole_tree() {
    let _guard = IN_FLIGHT_TESTS.lock().await;
    let dir = temp_dir("timeout");
    let pid_file = dir.join("pid");
    let mut cmd = tokio::process::Command::new("/bin/sh");
    cmd.arg("-c").arg(format!(
        "sleep 30 & echo $! > '{}'; wait",
        pid_file.display()
    ));
    let err = run_bounded(cmd, Duration::from_secs(1)).await.unwrap_err();
    assert!(format!("{err:#}").contains("did not finish within 1s"));
    let grandchild = std::fs::read_to_string(&pid_file).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert!(
        gone(grandchild.trim()).await,
        "the CLI's child outlived the timeout"
    );
}

#[tokio::test]
async fn a_finished_command_returns_its_output() {
    let _guard = IN_FLIGHT_TESTS.lock().await;
    let mut cmd = tokio::process::Command::new(if cfg!(windows) { "cmd" } else { "/bin/sh" });
    if cfg!(windows) {
        cmd.args(["/c", "echo out"]);
    } else {
        cmd.args(["-c", "echo out; echo err >&2"]);
    }
    let output = run_bounded(cmd, Duration::from_secs(10)).await.unwrap();
    assert!(output.status.success());
    assert!(String::from_utf8_lossy(&output.stdout).contains("out"));
}

#[cfg(unix)]
#[tokio::test]
async fn a_child_holding_the_pipe_is_bounded_too() {
    let _guard = IN_FLIGHT_TESTS.lock().await;
    let dir = temp_dir("pipe");
    let pid_file = dir.join("pid");
    // The root exits at once; its child keeps stdout open.
    let mut cmd = tokio::process::Command::new("/bin/sh");
    cmd.arg("-c")
        .arg(format!("sleep 30 & echo $! > '{}'", pid_file.display()));
    let err = tokio::time::timeout(
        Duration::from_secs(10),
        run_bounded(cmd, Duration::from_secs(1)),
    )
    .await
    .expect("the pipes must be bounded by the timeout")
    .unwrap_err();
    assert!(format!("{err:#}").contains("did not finish within 1s"));
    let grandchild = std::fs::read_to_string(&pid_file).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert!(
        gone(grandchild.trim()).await,
        "the child holding the pipe outlived the timeout"
    );
}

/// Whether `pid` is gone, or a zombie waiting for init to reap it, within 5 s.
#[cfg(unix)]
async fn gone(pid: &str) -> bool {
    for _ in 0..50 {
        let out = std::process::Command::new("ps")
            .args(["-o", "stat=", "-p", pid])
            .output()
            .unwrap();
        let state = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if state.is_empty() || state.starts_with('Z') {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    false
}

/// The Windows uninstaller and the README repeat the pinned CLI version.
#[test]
fn the_copies_of_the_pinned_cli_match() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    for file in ["installer/windows/SealGateBeeper.iss", "README.md"] {
        let text = std::fs::read_to_string(root.join(file)).unwrap();
        assert!(
            text.contains(&format!("npx -y {SKILLS_CLI} remove {SKILL_NAME} -g -y")),
            "{file} names another skills CLI version"
        );
    }
}

/// A command run under a backend profile and the daemon's spawned install
/// task (which sees no profile) share one record and one lock. Resolves
/// paths only, so the test creates nothing in the real home.
#[tokio::test]
async fn the_record_does_not_follow_a_profile() {
    let daemon = stamp_path().unwrap();
    let profiled = crate::paths::with_profile(Some("staging".into()), async {
        assert!(crate::paths::profile_name().is_some());
        stamp_path().unwrap()
    })
    .await;
    assert_eq!(profiled, daemon);
    let spawned = tokio::spawn(async { stamp_path().unwrap() }).await.unwrap();
    assert_eq!(spawned, daemon);
}
