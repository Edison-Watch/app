//! `sealgate-stdiod install` / `uninstall` - register/unregister the
//! per-user supervisor unit.
//!
//! Delegates the platform-specific plumbing to ``crate::platform``;
//! this file exists only to host the clap [`Args`] structs and the
//! [`--purge`] flag so the daemon module stays focused on the
//! supervisor loop.

use anyhow::{Context, Result};
use clap::Args;
use tracing::info;

use crate::paths;
use crate::platform;

#[derive(Debug, Args)]
pub struct InstallArgs {}

#[derive(Debug, Args)]
pub struct RestartArgs {}

#[derive(Debug, Args)]
pub struct UninstallArgs {
    /// Also delete the daemon's persisted config and logs.
    ///
    /// Without `--purge` the user data under `~/.config/sealgate-stdiod/`
    /// and `~/Library/Logs/sealgate-stdiod/` is left in place so a later
    /// `install` picks up the previously-saved credentials. Pass
    /// `--purge` to wipe everything stdiod-related.
    #[arg(long)]
    pub purge: bool,
    /// Preserve named backend credentials and preferences during a default sign-in reset.
    #[arg(long, requires = "purge")]
    pub keep_profiles: bool,
}

pub fn install(_args: InstallArgs) -> Result<()> {
    platform::install()
}

/// Restart the already-registered daemon without re-rendering the unit.
///
/// `install` doubles as a restart (it boots out and bootstraps again), but it
/// also rewrites the unit from the current binary path and refuses to run
/// without credentials on disk - so it is the wrong tool for "the daemon is
/// wedged, bounce it", and the name gives no hint that it restarts anything.
pub fn restart(_args: RestartArgs) -> Result<()> {
    platform::restart()
}

pub fn uninstall(args: UninstallArgs) -> Result<()> {
    platform::uninstall()?;
    // state.json is runtime data (snapshot of the daemon's connection
    // loop, rewritten on every transition by ``StateWriter``). With the
    // daemon stopped, the file becomes a misleading "last seen" record -
    // ``status`` would happily report a Connection / Backend / Servers
    // section sourced from a long-dead supervisor. Remove on every
    // uninstall, even without ``--purge``. config.toml stays because it
    // carries the user's credentials.
    if let Ok(state_path) = paths::state_file() {
        remove_state(&state_path);
    }
    match paths::profile_names() {
        Ok(names) => {
            for name in names {
                remove_state(&paths::profile_dir(&name)?.join("state.json"));
            }
        }
        Err(error) => tracing::warn!(%error, "could not discover backend profiles"),
    }
    if args.purge {
        purge_user_data(args.keep_profiles).context("purge")?;
    }
    Ok(())
}

fn remove_state(path: &std::path::Path) {
    match std::fs::remove_file(path) {
        Ok(()) => info!(path = %path.display(), "removed state.json"),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => tracing::warn!(%error, path = %path.display(), "failed to remove state.json"),
    }
}

fn purge_config(config_dir: &std::path::Path, keep_profiles: bool) -> Result<()> {
    if keep_profiles {
        for entry in std::fs::read_dir(config_dir)? {
            let entry = entry?;
            if entry.file_name() == paths::PROFILES_DIRECTORY {
                continue;
            }
            let path = entry.path();
            let remove = if entry.file_type()?.is_dir() {
                std::fs::remove_dir_all(&path)
            } else {
                std::fs::remove_file(&path)
            };
            remove.with_context(|| format!("removing {}", path.display()))?;
        }
    } else if config_dir.exists() {
        std::fs::remove_dir_all(config_dir)
            .with_context(|| format!("removing {}", config_dir.display()))?;
        info!(path = %config_dir.display(), "purged config dir");
    }
    Ok(())
}

fn purge_user_data(keep_profiles: bool) -> Result<()> {
    let config_dir = paths::config_dir()?;
    purge_config(&config_dir, keep_profiles)?;
    let log_dir = paths::log_dir()?;
    if log_dir.exists() {
        std::fs::remove_dir_all(&log_dir)
            .with_context(|| format!("removing {}", log_dir.display()))?;
        info!(path = %log_dir.display(), "purged log dir");
    }
    println!("Purged config and logs.");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_reset_preserves_named_profile_credentials() {
        let root =
            std::env::temp_dir().join(format!("stdiod-profile-purge-{}", std::process::id()));
        let profile = root.join(paths::PROFILES_DIRECTORY).join("staging");
        std::fs::create_dir_all(&profile).unwrap();
        std::fs::write(root.join("config.toml"), "default-config").unwrap();
        std::fs::write(profile.join("config.toml"), "staging-config").unwrap();

        purge_config(&root, true).unwrap();
        assert!(!root.join("config.toml").exists());
        assert_eq!(
            std::fs::read_to_string(profile.join("config.toml")).unwrap(),
            "staging-config"
        );
        purge_config(&root, false).unwrap();
        assert!(!root.exists());
    }
}
