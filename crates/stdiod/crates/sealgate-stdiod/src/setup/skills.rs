//! SealGate's agent skill: `setup install-skills`, `setup remove-skills`, and
//! the daemon's run of the same install once per version.
//!
//! Uninstallers stop the daemon before `remove-skills`: a running daemon
//! installs the skill again when it next starts. On shutdown the daemon
//! stops an install it has in flight ([`stop_in_flight`]).
//!
//! The skill ([`SKILL_NAME`] from [`SKILL_SOURCE`]) tells an AI agent to route
//! data integrations through the `sealgate` MCP server. It is installed with
//! the skills.sh CLI, pinned to [`SKILLS_CLI`], for every user-level ("global")
//! skills folder of the AI agents the CLI detects on this computer. Unless
//! `DISABLE_TELEMETRY` or `DO_NOT_TRACK` is set, the CLI sends its anonymous
//! install telemetry to skills.sh, which is what lists the skill there.
//!
//! After an install, `skills.json` next to `config.toml` records what was
//! installed. The daemon runs the install on start while that record is
//! missing or names other constants, so a release that bumps them installs
//! again. `SEALGATE_SKIP_SKILLS=1`, or `install-skills --skip` (kept in the
//! same file), turns it off.

use std::fs::{File, OpenOptions, TryLockError};
use std::path::{Path, PathBuf};
use std::process::{Output, Stdio};
use std::sync::Mutex;
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tracing::{info, warn};

use super::report::Reporter;
use super::{EXIT_NOT_YET, EXIT_OK};

/// The skills.sh CLI, pinned: this crate never runs an unpinned `npx -y`.
pub const SKILLS_CLI: &str = "skills@1.10.1";
/// The repository that publishes the skill.
pub const SKILL_SOURCE: &str = "Edison-Watch/sealgate-mcp";
/// The skill, by name.
pub const SKILL_NAME: &str = "sealgate-gateway";
/// Set (to anything but `0` or `false`) to skip the install.
pub const SKIP_ENV: &str = "SEALGATE_SKIP_SKILLS";

const INSTALL_TIMEOUT: Duration = Duration::from_secs(180);
/// Shorter: uninstallers wait for it.
const REMOVE_TIMEOUT: Duration = Duration::from_secs(60);
/// The CLI this process is running now, so a daemon shutting down can stop it.
static IN_FLIGHT: Mutex<Option<u32>> = Mutex::new(None);
const SKIP_HINT: &str =
    "to stop SealGate installing it: sealgate-stdiod setup install-skills --skip";

/// `npx` arguments that install the skill. `-g` installs for the user, not a
/// project. `-y` never prompts and installs for the agents the CLI detects
/// (plus the agents that read the shared `~/.agents/skills`); see
/// [`found_agents`] for the case where it detects none.
pub fn add_args() -> Vec<String> {
    [
        "-y",
        SKILLS_CLI,
        "add",
        SKILL_SOURCE,
        "--skill",
        SKILL_NAME,
        "-g",
        "-y",
    ]
    .map(String::from)
    .to_vec()
}

/// `npx` arguments that remove the skill from every agent it was linked to.
pub fn remove_args() -> Vec<String> {
    ["-y", SKILLS_CLI, "remove", SKILL_NAME, "-g", "-y"]
        .map(String::from)
        .to_vec()
}

/// What `skills.json` records.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Stamp {
    /// The last install that succeeded.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    installed: Option<Installed>,
    /// The person opted out: the daemon does not install the skill.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    skip: bool,
    /// An install started and has not succeeded yet. It may have written
    /// part of the skill, so `remove-skills` removes it too.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pending: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Installed {
    source: String,
    skill: String,
    cli: String,
}

impl Installed {
    fn current() -> Self {
        Self {
            source: SKILL_SOURCE.into(),
            skill: SKILL_NAME.into(),
            cli: SKILLS_CLI.into(),
        }
    }
}

impl Stamp {
    /// A missing or unreadable file reads as empty: the install runs again,
    /// which is harmless.
    fn load(path: &Path) -> Self {
        std::fs::read(path)
            .ok()
            .and_then(|body| serde_json::from_slice(&body).ok())
            .unwrap_or_default()
    }

    fn save(&self, path: &Path) -> Result<()> {
        if *self == Self::default() {
            return match std::fs::remove_file(path) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
                _ => Ok(()),
            };
        }
        crate::secure_file::write_private(path, &serde_json::to_vec_pretty(self)?)
    }

    fn is_current(&self) -> bool {
        self.installed == Some(Installed::current())
    }

    fn daemon_should_install(&self) -> bool {
        !self.skip && !self.is_current()
    }

    /// Whether this computer's SealGate may have put the skill in place.
    fn ours_to_remove(&self) -> bool {
        self.installed.is_some() || self.pending
    }

    /// Run the install CLI, recording that it started (`pending`) and,
    /// once it succeeds, what it installed.
    async fn install(&mut self, path: &Path) -> Result<()> {
        self.pending = true;
        self.save(path)?;
        run_cli(&add_args(), INSTALL_TIMEOUT, path.parent().unwrap_or(path)).await?;
        self.installed = Some(Installed::current());
        self.pending = false;
        self.save(path)
    }
}

/// Whether [`SKIP_ENV`] asks to skip, read the way the skills CLI reads
/// `DISABLE_TELEMETRY`.
fn skip_requested(value: Option<&str>) -> bool {
    value.is_some_and(|v| {
        let v = v.trim().to_ascii_lowercase();
        !v.is_empty() && v != "0" && v != "false"
    })
}

fn skip_env() -> bool {
    skip_requested(std::env::var(SKIP_ENV).ok().as_deref())
}

/// AI agents on this computer, found by folders the pinned CLI also checks
/// (its `detectInstalled`, including the same environment overrides). With
/// one of these present the CLI detects at least one agent, and `-y`
/// installs for the detected ones only. With none detected, `-y` installs
/// for every agent it knows, creating dozens of folders, so the install
/// waits until one of these exists. A subset of the CLI's list: an agent
/// only the CLI knows still gets the skill once one of these is present.
fn found_agents(home: &Path, var: impl Fn(&str) -> Option<String>) -> Vec<&'static str> {
    let trimmed = |name: &str| {
        var(name)
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    };
    let config_home = var("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".config"));
    [
        (
            "Claude Code",
            trimmed("CLAUDE_CONFIG_DIR").unwrap_or_else(|| home.join(".claude")),
        ),
        (
            "Codex",
            trimmed("CODEX_HOME").unwrap_or_else(|| home.join(".codex")),
        ),
        ("Cursor", home.join(".cursor")),
        ("Gemini CLI", home.join(".gemini")),
        ("GitHub Copilot", home.join(".copilot")),
        ("Windsurf", home.join(".codeium").join("windsurf")),
        ("Cline", home.join(".cline")),
        ("OpenCode", config_home.join("opencode")),
        ("Goose", config_home.join("goose")),
    ]
    .into_iter()
    .filter(|(_, dir)| dir.exists())
    .map(|(name, _)| name)
    .collect()
}

fn agents_here() -> Vec<&'static str> {
    match dirs::home_dir() {
        Some(home) => found_agents(&home, |name| std::env::var(name).ok()),
        None => Vec::new(),
    }
}

/// One record and lock per user: the skill is user-global, so they never
/// follow a backend profile, which the daemon's spawned task would not see.
/// Only resolves the path.
fn stamp_path() -> Result<PathBuf> {
    Ok(crate::paths::root_config_dir()?.join("skills.json"))
}

/// `stamp_path`, with its directory created.
fn stamp_file() -> Result<PathBuf> {
    let path = stamp_path()?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    Ok(path)
}

/// The lock that keeps the daemon and a setup command from running the CLI
/// at the same time. Held until the returned file is dropped.
fn try_lock(stamp: &Path) -> Result<Option<File>> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(stamp.with_extension("lock"))?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(e)) => Err(e.into()),
    }
}

async fn lock(stamp: &Path, wait: Duration) -> Result<File> {
    let deadline = tokio::time::Instant::now() + wait;
    loop {
        if let Some(file) = try_lock(stamp)? {
            return Ok(file);
        }
        if tokio::time::Instant::now() >= deadline {
            bail!("another SealGate process is installing the skill; try again in a few minutes");
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
}

/// Run `npx <args>` with no input, so the CLI can never wait on a prompt.
async fn run_cli(args: &[String], timeout: Duration, cwd: &Path) -> Result<()> {
    let mut cmd = crate::proc::build_child_command("npx", args);
    cmd.current_dir(cwd);
    let output = run_bounded(cmd, timeout)
        .await
        .map_err(|e| anyhow!("npx {SKILLS_CLI}: {e:#}"))?;
    if output.status.success() {
        return Ok(());
    }
    let text = format!(
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    bail!(
        "npx {SKILLS_CLI} failed ({}): {}",
        output.status,
        last_lines(&text)
    )
}

/// Run `cmd` to its end, or past `timeout` end it and everything it started.
async fn run_bounded(mut cmd: tokio::process::Command, timeout: Duration) -> Result<Output> {
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(unix)]
    cmd.process_group(0);
    let mut child = cmd
        .spawn()
        .map_err(|e| anyhow!("could not start it (is Node installed?): {e}"))?;
    let mut stdout = read_all(child.stdout.take());
    let mut stderr = read_all(child.stderr.take());
    let pid = child.id();
    set_in_flight(pid);
    // The bound covers the pipes too: a descendant that inherited one keeps
    // it open after the root exits. Wait on `child` by reference, so on a
    // timeout it is still alive (not yet killed by `kill_on_drop`) while the
    // tree kill looks for its descendants, or `taskkill /T` finds no tree.
    let finished = tokio::time::timeout(timeout, async {
        let status = child.wait().await?;
        Ok::<_, anyhow::Error>(Output {
            status,
            stdout: (&mut stdout).await.unwrap_or_default(),
            stderr: (&mut stderr).await.unwrap_or_default(),
        })
    })
    .await;
    if let Ok(output) = finished {
        set_in_flight(None);
        return output;
    }
    if let Some(pid) = pid {
        crate::proc::kill_tree(pid).await;
    }
    set_in_flight(None);
    let _ = child.kill().await;
    stdout.abort();
    stderr.abort();
    bail!("did not finish within {}s", timeout.as_secs())
}

/// Read a child's pipe to the end in the background.
fn read_all<R>(pipe: Option<R>) -> tokio::task::JoinHandle<Vec<u8>>
where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
{
    tokio::spawn(async move {
        let mut buf = Vec::new();
        if let Some(mut pipe) = pipe {
            let _ = tokio::io::AsyncReadExt::read_to_end(&mut pipe, &mut buf).await;
        }
        buf
    })
}

fn set_in_flight(pid: Option<u32>) {
    if let Ok(mut slot) = IN_FLIGHT.lock() {
        *slot = pid;
    }
}

/// Stop the CLI this process is running, and what it started. For the
/// daemon's shutdown: dropping the task would end only `npx`, leaving the
/// CLI it started to write the skill after the daemon (and its lock) is gone.
pub async fn stop_in_flight() {
    let pid = IN_FLIGHT.lock().ok().and_then(|mut slot| slot.take());
    if let Some(pid) = pid {
        crate::proc::kill_tree(pid).await;
    }
}

/// The CLI's last few lines, without terminal codes or npm's notices.
fn last_lines(output: &str) -> String {
    let lines: Vec<String> = output
        .lines()
        .map(strip_ansi)
        .map(|l| l.trim().to_string())
        .filter(|l| !l.is_empty() && !l.starts_with("npm notice"))
        .collect();
    lines[lines.len().saturating_sub(3)..].join(" ")
}

fn strip_ansi(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        if c != '\u{1b}' {
            out.push(c);
        } else if chars.next() == Some('[') {
            for c in chars.by_ref() {
                if ('@'..='~').contains(&c) {
                    break;
                }
            }
        }
    }
    out
}

/// `setup install-skills`: install now, or with `skip` record the opt-out.
/// Exits 2 when no AI agent was found.
pub async fn run_install(rep: &Reporter, skip: bool, force: bool) -> Result<i32> {
    let path = stamp_file()?;
    if skip || skip_env() {
        let _lock = lock(&path, INSTALL_TIMEOUT).await?;
        let mut stamp = Stamp::load(&path);
        stamp.skip = true;
        stamp.save(&path)?;
        rep.ok(&format!(
            "skipped the {SKILL_NAME} agent skill; the daemon will not install it"
        ));
        rep.info("to install it later: sealgate-stdiod setup install-skills");
        rep.result(json!({ "installed": false, "skipped": true }));
        return Ok(EXIT_OK);
    }
    crate::proc::init_child_env().await;
    let _lock = lock(&path, INSTALL_TIMEOUT).await?;
    let mut stamp = Stamp::load(&path);
    // Asking for the install ends an earlier opt-out.
    if stamp.skip {
        stamp.skip = false;
        stamp.save(&path)?;
    }
    if stamp.is_current() && !force {
        rep.ok(&format!(
            "the {SKILL_NAME} agent skill is already installed ({SKILLS_CLI})"
        ));
        rep.result(json!({ "installed": true, "already": true }));
        return Ok(EXIT_OK);
    }
    let agents = agents_here();
    if agents.is_empty() {
        rep.info(&format!(
            "no AI agent found on this computer, so the {SKILL_NAME} skill was not installed"
        ));
        rep.info("the daemon installs it when it next starts with one present");
        rep.result(json!({ "installed": false, "agents": agents }));
        return Ok(EXIT_NOT_YET);
    }
    rep.info(&format!(
        "installing the {SKILL_NAME} agent skill with npx {SKILLS_CLI}"
    ));
    stamp.install(&path).await?;
    rep.ok(&format!(
        "installed the {SKILL_NAME} agent skill for {}",
        agents.join(", ")
    ));
    rep.info(SKIP_HINT);
    rep.result(json!({ "installed": true, "agents": agents }));
    Ok(EXIT_OK)
}

/// `setup remove-skills`: remove the skill if this computer's SealGate
/// installed it. For uninstallers, which ignore its exit code and run it
/// after stopping the daemon.
pub async fn run_remove(rep: &Reporter) -> Result<i32> {
    let path = stamp_file()?;
    // Waits out an install in flight (a setup command's; a stopped daemon
    // has ended its own), so that one does not survive the removal.
    let _lock = lock(&path, INSTALL_TIMEOUT + Duration::from_secs(30)).await?;
    let stamp = Stamp::load(&path);
    if !stamp.ours_to_remove() {
        rep.info("SealGate did not install its agent skill here; nothing to remove");
        rep.result(json!({ "removed": false }));
        return Ok(EXIT_OK);
    }
    crate::proc::init_child_env().await;
    run_cli(&remove_args(), REMOVE_TIMEOUT, path.parent().unwrap_or(&path))
        .await
        .with_context(|| {
            format!("could not remove the {SKILL_NAME} skill (remove it yourself: npx {SKILLS_CLI} remove {SKILL_NAME} -g -y)")
        })?;
    Stamp {
        skip: stamp.skip,
        ..Stamp::default()
    }
    .save(&path)?;
    rep.ok(&format!(
        "removed the {SKILL_NAME} agent skill from this computer's AI agents"
    ));
    if !stamp.skip && crate::platform::is_installed().unwrap_or(false) {
        rep.info("the daemon is still installed and adds it again when it next starts");
        rep.action("to keep it off: sealgate-stdiod setup install-skills --skip");
    }
    rep.result(json!({ "removed": true }));
    Ok(EXIT_OK)
}

/// The daemon's hook: install in the background when this version has not
/// yet. Never fails the daemon; a failure is logged and the next start tries
/// again. Call after `proc::init_child_env`.
pub fn start_in_background() {
    tokio::spawn(async {
        match auto_install().await {
            Ok(Some(message)) => info!("{message}"),
            Ok(None) => {}
            Err(e) => warn!(
                "could not install the {SKILL_NAME} agent skill; the next daemon start tries again: {e:#}"
            ),
        }
    });
}

async fn auto_install() -> Result<Option<String>> {
    if skip_env() {
        return Ok(None);
    }
    let path = stamp_file()?;
    if !Stamp::load(&path).daemon_should_install() {
        return Ok(None);
    }
    // A setup command is running it now.
    let Some(_lock) = try_lock(&path)? else {
        return Ok(None);
    };
    let mut stamp = Stamp::load(&path);
    if !stamp.daemon_should_install() {
        return Ok(None);
    }
    let agents = agents_here();
    if agents.is_empty() {
        return Ok(Some(format!(
            "no AI agent found on this computer; the {SKILL_NAME} agent skill is installed on a later start"
        )));
    }
    stamp.install(&path).await?;
    Ok(Some(format!(
        "installed the {SKILL_NAME} agent skill ({SKILLS_CLI}) for {}",
        agents.join(", ")
    )))
}

#[cfg(test)]
#[path = "skills_tests.rs"]
mod tests;
