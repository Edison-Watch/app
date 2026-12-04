//! Tests for `setup/skills.rs`.

use std::collections::HashMap;

use super::*;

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
        skip: false,
    };
    assert!(!current.daemon_should_install());
    // A release that bumps the pinned CLI (or the skill) installs again.
    let older = Stamp {
        installed: Some(Installed {
            cli: "skills@1.9.0".into(),
            ..Installed::current()
        }),
        skip: false,
    };
    assert!(older.daemon_should_install());
}

#[test]
fn an_opt_out_stops_the_daemon_install() {
    let skipped = Stamp {
        installed: None,
        skip: true,
    };
    assert!(!skipped.daemon_should_install());
}

#[test]
fn the_stamp_round_trips_and_an_empty_one_is_no_file() {
    let path = temp_dir("stamp").join("skills.json");
    assert_eq!(Stamp::load(&path), Stamp::default());

    let stamp = Stamp {
        installed: Some(Installed::current()),
        skip: false,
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
    assert!(try_lock(&path).unwrap().is_some());
}
