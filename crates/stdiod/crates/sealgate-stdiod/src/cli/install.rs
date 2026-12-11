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
pub struct InstallArgs {
    /// Record which installer ran this (for example `desktop`, `oneliner`,
    /// `beeper-setup`), with `--profile`, so `uninstall --installer` later
    /// removes only what it installed.
    #[arg(long, value_parser = paths::validate_profile)]
    pub installer: Option<String>,
}

#[derive(Debug, Args)]
pub struct RestartArgs {}

#[derive(Debug, Args)]
pub struct UninstallArgs {
    /// Also delete saved data: with `--profile <name>`, that profile's
    /// sign-in and settings; with `--all`, every profile, the logs and the
    /// install records.
    ///
    /// With `--profile`, the service keeps running while other profiles
    /// remain, and stops when the last one goes. Without `--purge`, the
    /// service stops and every sign-in stays, so a later `install` picks
    /// them up again.
    #[arg(long)]
    pub purge: bool,
    /// With `--purge`: delete everything, every profile included.
    #[arg(long, requires = "purge", conflicts_with = "keep_profiles")]
    pub all: bool,
    /// With `--purge`: delete what is outside the profiles (logs and files
    /// in the config root) and keep every profile. For desktop apps from
    /// before named profiles.
    #[arg(long, requires = "purge")]
    pub keep_profiles: bool,
    /// Uninstall what this installer installed (see `install --installer`):
    /// its profile goes (with `--purge`) or is turned off, and the service
    /// stays while another SealGate install remains.
    #[arg(long, value_parser = paths::validate_profile, conflicts_with_all = ["all", "keep_profiles"])]
    pub installer: Option<String>,
    /// With `--installer`: the uninstaller deletes this exe afterwards, so
    /// the service must move off it and installs that share it go too.
    #[arg(long, requires = "installer")]
    pub removes_exe: bool,
    /// With `--installer`: the user turned the connection off. Its profile
    /// is turned off even when another install uses it too (a plain
    /// uninstall keeps a shared profile on).
    #[arg(long, requires = "installer", conflicts_with = "purge")]
    pub turn_off: bool,
}

pub fn install(args: InstallArgs) -> Result<()> {
    if let Some(installer) = &args.installer {
        crate::installs::record_install(installer, paths::profile_name().as_deref())?;
    }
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
    let profile = paths::profile_name();
    if let Some(installer) = &args.installer {
        return crate::installs::uninstall(
            installer,
            profile.as_deref(),
            args.purge,
            args.removes_exe,
            args.turn_off,
        );
    }
    if profile.is_none() && !args.all && !args.keep_profiles {
        // A 0.6.26 setup's uninstaller, run with an exe that a newer install
        // brought up to date: remove only that setup's part.
        if let Some(setup) =
            crate::update::current_exe().and_then(|exe| crate::installs::setup_for_exe(&exe))
        {
            return crate::installs::uninstall(&setup, None, args.purge, true, false);
        }
    }
    if profile.is_some() && !args.purge {
        anyhow::bail!(
            "--profile goes with --purge: `sealgate-stdiod uninstall --purge --profile <name>`"
        );
    }
    if profile.is_some() && (args.all || args.keep_profiles) {
        anyhow::bail!("--profile cannot go with --all or --keep-profiles");
    }
    // Stop when the profiles cannot be listed: an empty list would make a
    // purge take every other backend's sign-in for the last one and delete
    // them all.
    let names = paths::profile_names().context("listing the backend profiles")?;
    if args.purge && profile.is_none() && !args.all && !args.keep_profiles && !names.is_empty() {
        anyhow::bail!(
            "choose what to delete: `--profile <name>` for one backend ({}), or `--all` for everything",
            names.join(", ")
        );
    }

    if let Some(profile) = profile {
        purge_profile(&profile)?;
        let remaining: Vec<_> = names.into_iter().filter(|name| *name != profile).collect();
        // Only profiles that still connect keep the service busy. A turned-off
        // one stays on disk for a reinstall, but the daemon does not serve it.
        let serving: Vec<_> = remaining
            .iter()
            .filter(|name| {
                paths::profile_dir(name)
                    .map(|dir| !crate::installs::is_disabled(&dir))
                    .unwrap_or(false)
            })
            .cloned()
            .collect();
        if !serving.is_empty() {
            // The running daemon drops the removed profile on its own and
            // keeps serving the others.
            if platform::is_installed().unwrap_or(false) {
                println!(
                    "Removed profile '{profile}'. The service keeps running for: {}.",
                    serving.join(", ")
                );
            } else {
                println!("Removed profile '{profile}'.");
            }
            return Ok(());
        }
        platform::uninstall()?;
        if !remaining.is_empty() {
            // Nothing connects any more, but turned-off profiles are kept
            // sign-ins: leave them and the shared files for a reinstall.
            println!(
                "Removed profile '{profile}'. No profile connects any more, so the service is stopped. Kept (turned off): {}.",
                remaining.join(", ")
            );
            return Ok(());
        }
        // The last profile: nothing is left to serve.
        return purge_user_data(false).context("purge");
    }

    platform::uninstall()?;
    // state.json is runtime data (snapshot of the daemon's connection
    // loop, rewritten on every transition by ``StateWriter``). With the
    // daemon stopped, the file becomes a misleading "last seen" record -
    // ``status`` would happily report a Connection / Backend / Servers
    // section sourced from a long-dead supervisor. Remove on every
    // uninstall, even without ``--purge``. config.toml stays because it
    // carries the user's credentials.
    remove_all_state(&names)?;
    if args.purge {
        purge_user_data(args.keep_profiles).context("purge")?;
    }
    Ok(())
}

pub(crate) fn purge_profile(profile: &str) -> Result<()> {
    let dir = paths::profile_dir(profile)?;
    // config.toml first: without it the daemon no longer counts the profile,
    // so it cannot write into a folder that is half deleted.
    match std::fs::remove_file(dir.join("config.toml")) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error).with_context(|| format!("removing {}", dir.display())),
    }
    if dir.exists() {
        std::fs::remove_dir_all(&dir).with_context(|| format!("removing {}", dir.display()))?;
    }
    info!(path = %dir.display(), "purged profile");
    Ok(())
}

/// Delete the daemon's runtime snapshots (the root's and every profile's
/// state.json) once the service is stopped, so `status` does not report a
/// stopped daemon's last connection as current.
pub(crate) fn remove_all_state(names: &[String]) -> Result<()> {
    if let Ok(root) = paths::root_config_dir() {
        remove_state(&root.join("state.json"));
    }
    for name in names {
        remove_state(&paths::profile_dir(name)?.join("state.json"));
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

/// Logs and the files in the config root; every profile stays.
pub(crate) fn purge_outside_profiles() -> Result<()> {
    purge_user_data(true)
}

fn purge_user_data(keep_profiles: bool) -> Result<()> {
    let config_dir = paths::root_config_dir()?;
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
