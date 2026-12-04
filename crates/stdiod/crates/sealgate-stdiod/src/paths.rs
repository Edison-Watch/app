//! Per-user filesystem layout for the daemon.
//!
//! Layout (macOS / Linux):
//!
//! ```text
//! ~/.config/sealgate-stdiod/
//!     config.toml          backend URL + credentials (mode 0600)
//!     state.json           live connection + child snapshot for the tray
//!     profiles/<name>/    separate config, state and server environment per backend
//! ~/Library/Logs/sealgate-stdiod/    (macOS)
//! ~/.local/state/sealgate-stdiod/    (Linux, XDG_STATE_HOME)
//!     daemon.log           rotated by the supervisor unit
//!     child-<name>.log     per-child stdout+stderr capture
//! ```
//!
//! Path lookups fall back to the user's home directory if the
//! platform-specific accessor isn't available, so the daemon never crashes
//! on an exotic environment - it just lands files under `~/.sealgate-stdiod/`.

use std::{future::Future, path::PathBuf};

use anyhow::{anyhow, Result};

// Scope synchronous CLI and session file lookups to a profile. Spawned
// workers receive resolved paths or stores because task locals do not propagate.
tokio::task_local! {
    static PROFILE: String;
}

pub fn validate_profile(name: &str) -> Result<String, String> {
    if (1..=48).contains(&name.len())
        && name.as_bytes()[0].is_ascii_lowercase()
        && name
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
    {
        Ok(name.to_owned())
    } else {
        Err("use 1–48 lowercase letters, digits or hyphens, starting with a letter".into())
    }
}

pub async fn with_profile<T>(profile: Option<String>, work: impl Future<Output = T>) -> T {
    match profile {
        Some(profile) => PROFILE.scope(profile, work).await,
        None => work.await,
    }
}

pub fn profile_name() -> Option<String> {
    PROFILE.try_with(Clone::clone).ok()
}

pub const PROFILES_DIRECTORY: &str = "profiles";

pub fn profile_dir(name: &str) -> Result<PathBuf> {
    Ok(root_config_dir()?.join(PROFILES_DIRECTORY).join(name))
}

pub fn profile_names() -> Result<Vec<String>> {
    let directory = root_config_dir()?.join(PROFILES_DIRECTORY);
    let entries = match std::fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.into()),
    };
    let mut names = Vec::new();
    for entry in entries {
        let entry = entry?;
        if entry.file_type()?.is_dir() && entry.path().join("config.toml").is_file() {
            if let Some(name) = entry
                .file_name()
                .to_str()
                .and_then(|name| validate_profile(name).ok())
            {
                names.push(name);
            }
        }
    }
    names.sort();
    Ok(names)
}

/// The default config directory whatever profile is selected, for state
/// that belongs to the user rather than to one backend (the agent skill).
pub(crate) fn root_config_dir() -> Result<PathBuf> {
    let home =
        dirs::home_dir().ok_or_else(|| anyhow!("could not resolve home dir; HOME not set?"))?;
    Ok(home.join(".config").join("sealgate-stdiod"))
}

/// Returns the default config directory, or the selected named profile's
/// directory under `profiles/`. Only the default directory is created here.
///
/// We pin to `~/.config/` on every platform (including macOS, where the
/// OS convention is `~/Library/Application Support/`) so the docs in
/// ARCHITECTURE.md can name a single canonical path
/// and so admins shelling into a user's machine know where to look.
pub fn config_dir() -> Result<PathBuf> {
    if let Some(profile) = profile_name() {
        return profile_dir(&profile);
    }
    let dir = root_config_dir()?;
    std::fs::create_dir_all(&dir)?;
    Ok(dir)
}

/// `~/.config/sealgate-stdiod/config.toml`. Created with mode 0600 on Unix
/// by [`crate::config::write_persisted`].
pub fn config_file() -> Result<PathBuf> {
    Ok(config_dir()?.join("config.toml"))
}

/// `~/.config/sealgate-stdiod/state.json`. Atomically rewritten by the daemon
/// whenever connection state changes; read by `status` and by the desktop
/// tray.
#[allow(dead_code)] // wired up by the `status` subcommand (next commit)
pub fn state_file() -> Result<PathBuf> {
    Ok(config_dir()?.join("state.json"))
}

/// Per-platform log directory.
#[allow(dead_code)] // wired up by the `logs` subcommand (later commit)
pub fn log_dir() -> Result<PathBuf> {
    let dir = if cfg!(target_os = "macos") {
        dirs::home_dir()
            .ok_or_else(|| anyhow!("could not resolve home dir"))?
            .join("Library/Logs/sealgate-stdiod")
    } else {
        dirs::state_dir()
            .or_else(|| dirs::home_dir().map(|h| h.join(".local/state")))
            .ok_or_else(|| anyhow!("could not resolve state dir"))?
            .join("sealgate-stdiod")
    };
    std::fs::create_dir_all(&dir)?;
    Ok(dir)
}

/// `<log_dir>/daemon.log`.
#[allow(dead_code)] // wired up by the `logs` subcommand (later commit)
pub fn daemon_log_file() -> Result<PathBuf> {
    Ok(log_dir()?.join("daemon.log"))
}
