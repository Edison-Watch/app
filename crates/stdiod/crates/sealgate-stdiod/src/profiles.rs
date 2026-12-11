//! Named backend profiles: the fixed name for each SealGate backend, and the
//! move of a sign-in from the config root into `profiles/<name>/`.
//!
//! Every sign-in lives in a named profile. Releases before profiles kept the
//! one sign-in in the config root (`~/.config/sealgate-stdiod/config.toml`),
//! and an older installer, desktop app or script can still write one there.
//! [`migrate_root`] moves such a sign-in into the profile named after its
//! backend. Every command and the daemon call it, so the root never stays the
//! place a sign-in is read from.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};
use serde::Serialize;
use tracing::{info, warn};

use crate::config::{self, PersistedConfig};
use crate::paths;

/// A SealGate backend with a fixed profile name. Installers name the same
/// profile for the same backend, so each backend gets one sign-in per user.
struct KnownBackend {
    host: &'static str,
    profile: &'static str,
    label: &'static str,
}

const KNOWN_BACKENDS: &[KnownBackend] = &[
    KnownBackend {
        host: "dashboard.sealgate.ai",
        profile: "release",
        label: "SealGate gateway",
    },
    KnownBackend {
        host: "beeper.sealgate.ai",
        profile: "beeper",
        label: "ChatGPT app",
    },
    KnownBackend {
        host: "demo-dashboard.sealgate.ai",
        profile: "demo",
        label: "SealGate gateway (demo)",
    },
    KnownBackend {
        host: "demo-beeper-backend.up.railway.app",
        profile: "beeper-demo",
        label: "ChatGPT app (demo)",
    },
];

const LOCAL_PROFILE: &str = "local";
const LOCAL_LABEL: &str = "SealGate (local development)";

/// The backend's host, lowercased, from a URL [`config::normalize_backend_url`]
/// accepts.
fn backend_host(backend: &str) -> Result<String> {
    let normalized = config::normalize_backend_url(backend)?;
    let parsed = url::Url::parse(&normalized)?;
    let host = parsed
        .host_str()
        .ok_or_else(|| anyhow!("backend URL has no host"))?;
    Ok(host.trim_matches(['[', ']']).to_ascii_lowercase())
}

fn is_local(host: &str) -> bool {
    host == "localhost"
        || host
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
}

/// The profile name for a backend: fixed for SealGate's own backends,
/// `local` for a loopback one, and otherwise made from the host name
/// (`gateway.example.com` -> `gateway-example-com`).
pub fn profile_for_backend(backend: &str) -> Result<String> {
    let host = backend_host(backend)?;
    if let Some(known) = KNOWN_BACKENDS.iter().find(|known| known.host == host) {
        return Ok(known.profile.to_owned());
    }
    if is_local(&host) {
        return Ok(LOCAL_PROFILE.to_owned());
    }
    Ok(name_from_host(&host))
}

fn name_from_host(host: &str) -> String {
    let mut name = String::new();
    for character in host.chars() {
        if character.is_ascii_alphanumeric() {
            name.push(character.to_ascii_lowercase());
        } else if !name.ends_with('-') && !name.is_empty() {
            name.push('-');
        }
    }
    let mut name = name.trim_end_matches('-').to_owned();
    if !name.starts_with(|c: char| c.is_ascii_lowercase()) {
        name.insert_str(0, "backend-");
    }
    name.truncate(48);
    name.trim_end_matches('-').to_owned()
}

/// What an uninstaller or the desktop app shows for a profile, without the
/// host: "ChatGPT app", "SealGate gateway", or the host for other backends.
pub fn label_for(profile: &str, backend: Option<&str>) -> String {
    if let Some(known) = KNOWN_BACKENDS.iter().find(|known| known.profile == profile) {
        return known.label.to_owned();
    }
    if profile == LOCAL_PROFILE {
        return LOCAL_LABEL.to_owned();
    }
    backend
        .and_then(|backend| backend_host(backend).ok())
        .unwrap_or_else(|| profile.to_owned())
}

/// The files of one sign-in. `config.toml` goes last: a profile counts only
/// once its `config.toml` is there, so a move that stops halfway leaves a
/// profile nobody reads and a root sign-in that the next run moves again.
const SIGN_IN_FILES: &[&str] = &[
    "state.json",
    "server_envs.json",
    "server_envs",
    "config.toml",
];

/// Move a sign-in in the config root into its profile. Returns the profile
/// it went to, or `None` when the root holds no sign-in.
///
/// A root sign-in that meets an existing profile replaces it, file by file:
/// only a client from before profiles writes the root, and what it wrote is
/// the newer sign-in (a login, a logout, a server it added). Server settings
/// of the profile that the root does not have stay.
pub fn migrate_root() -> Result<Option<String>> {
    let moved = migrate_root_in(&paths::root_config_dir()?)?;
    if let Some(profile) = &moved {
        // The old install that wrote the root sign-in still uses it.
        if let Err(error) = crate::installs::adopt_legacy(profile) {
            warn!(error = %format!("{error:#}"), "could not record the installs from before profiles");
        }
    }
    Ok(moved)
}

pub(crate) fn migrate_root_in(root: &Path) -> Result<Option<String>> {
    let root_config = root.join("config.toml");
    if !root_config.try_exists()? {
        return Ok(None);
    }
    // The same lock that keep-awake, login and logout take, so none of them
    // writes the root file while it moves.
    crate::power::with_power_lock(&root_config, || {
        if !root_config.try_exists()? {
            return Ok(None); // Another process moved it.
        }
        let cfg = PersistedConfig::load_from(&root_config)?;
        let Some(backend) = cfg.backend_url.as_deref().filter(|url| !url.is_empty()) else {
            // Settings without a sign-in (keep-awake before any login). No
            // backend names a profile, and nothing reads the root any more.
            return Ok(None);
        };
        let profile = profile_for_backend(backend)?;
        let target = root.join(paths::PROFILES_DIRECTORY).join(&profile);
        std::fs::create_dir_all(&target)
            .with_context(|| format!("creating {}", target.display()))?;
        crate::power::with_power_lock(&target.join("config.toml"), || {
            for name in SIGN_IN_FILES {
                move_replacing(&root.join(name), &target.join(name))?;
            }
            Ok(())
        })?;
        info!(profile, backend, "moved the sign-in into its profile");
        Ok(Some(profile))
    })
}

/// Move `from` to `to`, replacing what is there. A folder is merged entry by
/// entry, so the target keeps the files `from` does not have.
fn move_replacing(from: &Path, to: &Path) -> Result<()> {
    let metadata = match std::fs::symlink_metadata(from) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error).with_context(|| format!("reading {}", from.display())),
    };
    if metadata.is_dir() {
        std::fs::create_dir_all(to)?;
        for entry in std::fs::read_dir(from)? {
            let entry = entry?;
            move_replacing(&entry.path(), &to.join(entry.file_name()))?;
        }
        std::fs::remove_dir(from).with_context(|| format!("removing {}", from.display()))?;
        return Ok(());
    }
    if to.is_dir() {
        std::fs::remove_dir_all(to)?;
    }
    // A rename replaces an existing file on every platform the daemon runs on.
    std::fs::rename(from, to)
        .with_context(|| format!("moving {} to {}", from.display(), to.display()))
}

/// [`migrate_root`] for callers that must go on whatever happens: a failed
/// move is logged, and the root stays for the next try.
pub fn migrate_root_logged() {
    if let Err(error) = migrate_root() {
        warn!(error = %format!("{error:#}"), "could not move the sign-in into its profile");
    }
}

/// One line of `sealgate-stdiod profiles`.
#[derive(Debug, Serialize)]
pub struct ProfileInfo {
    pub name: String,
    pub label: String,
    pub backend: Option<String>,
    pub signed_in: bool,
    /// False when an uninstaller kept the profile but turned it off.
    pub enabled: bool,
    pub dir: PathBuf,
}

pub fn list() -> Result<Vec<ProfileInfo>> {
    let mut profiles = Vec::new();
    for name in paths::profile_names()? {
        let dir = paths::profile_dir(&name)?;
        let cfg = PersistedConfig::load_from(&dir.join("config.toml")).unwrap_or_default();
        profiles.push(ProfileInfo {
            label: label_for(&name, cfg.backend_url.as_deref()),
            signed_in: cfg.usable_credential().is_some(),
            enabled: !crate::installs::is_disabled(&dir),
            backend: cfg.backend_url,
            name,
            dir,
        });
    }
    Ok(profiles)
}

/// The profile a command without `--profile` acts on: the only one there is.
/// With none, `None` (the command reports that nothing is signed in). With
/// several, an error that names them.
pub fn only_profile() -> Result<Option<String>> {
    let mut names = paths::profile_names()?;
    match names.len() {
        0 | 1 => Ok(names.pop()),
        _ => Err(anyhow!(
            "this computer is signed in to more than one backend: {}. Choose one with --profile, for example `--profile {}`.",
            names.join(", "),
            names[0]
        )),
    }
}

#[derive(Debug, clap::Args)]
pub struct ProfilesArgs {
    /// Print a JSON array instead of readable text.
    #[arg(long)]
    pub json: bool,
    /// Print only the profile name for this backend URL: the profile already
    /// signed in to it, or the name `login --backend <url>` would create. For
    /// install scripts, which then pass it as `--profile`.
    #[arg(long, value_name = "URL", conflicts_with = "json")]
    pub name_for: Option<String>,
}

/// The profile for `backend`: an existing one signed in to it, whatever its
/// name, or the fixed name for the backend.
pub fn name_for(backend: &str) -> Result<String> {
    if let Some(existing) = list()?
        .into_iter()
        .find(|profile| config::same_backend(profile.backend.as_deref(), backend))
    {
        return Ok(existing.name);
    }
    profile_for_backend(backend)
}

/// `sealgate-stdiod profiles`: the backends this computer is signed in to.
pub fn run(args: ProfilesArgs) -> Result<()> {
    if let Some(backend) = &args.name_for {
        println!("{}", name_for(backend)?);
        return Ok(());
    }
    let profiles = list()?;
    if args.json {
        println!("{}", serde_json::to_string(&profiles)?);
        return Ok(());
    }
    if profiles.is_empty() {
        println!("No backend profiles. Run `sealgate-stdiod login --backend <url>`.");
    }
    for profile in profiles {
        println!(
            "{}  {} ({}){}",
            profile.name,
            profile.label,
            profile.backend.as_deref().unwrap_or("no backend"),
            match (profile.signed_in, profile.enabled) {
                (_, false) => ", turned off",
                (false, true) => ", signed out",
                (true, true) => "",
            }
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!(
            "stdiod-migrate-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn known_backends_have_fixed_names() {
        assert_eq!(
            profile_for_backend("https://dashboard.sealgate.ai").unwrap(),
            "release"
        );
        assert_eq!(
            profile_for_backend("https://beeper.sealgate.ai/").unwrap(),
            "beeper"
        );
        assert_eq!(
            profile_for_backend("https://Demo-Dashboard.sealgate.ai").unwrap(),
            "demo"
        );
        assert_eq!(
            profile_for_backend("https://demo-beeper-backend.up.railway.app").unwrap(),
            "beeper-demo"
        );
        assert_eq!(
            profile_for_backend("http://127.0.0.1:3001").unwrap(),
            "local"
        );
        assert_eq!(
            profile_for_backend("http://localhost:3001").unwrap(),
            "local"
        );
        assert_eq!(profile_for_backend("http://[::1]:3001").unwrap(), "local");
    }

    #[test]
    fn other_backends_are_named_after_their_host() {
        assert_eq!(
            profile_for_backend("https://gateway.example.com").unwrap(),
            "gateway-example-com"
        );
        assert_eq!(
            profile_for_backend("https://10.0.0.7").unwrap(),
            "backend-10-0-0-7"
        );
        let long = format!("https://{}.example.com", "a".repeat(60));
        let name = profile_for_backend(&long).unwrap();
        assert!(paths::validate_profile(&name).is_ok(), "{name}");
    }

    #[test]
    fn labels() {
        assert_eq!(label_for("beeper", None), "ChatGPT app");
        assert_eq!(label_for("release", None), "SealGate gateway");
        assert_eq!(
            label_for("gateway-example-com", Some("https://gateway.example.com")),
            "gateway.example.com"
        );
    }

    #[test]
    fn root_sign_in_moves_into_its_profile() {
        let root = temp_root("move");
        std::fs::write(
            root.join("config.toml"),
            "backend_url = \"https://beeper.sealgate.ai\"\nclient_access_token = \"t\"\n",
        )
        .unwrap();
        std::fs::write(root.join("state.json"), "{}").unwrap();
        std::fs::create_dir_all(root.join("server_envs")).unwrap();
        std::fs::write(root.join("server_envs").join("abc.json"), "{}").unwrap();
        std::fs::write(root.join("install-receipt.json"), "{}").unwrap();

        assert_eq!(migrate_root_in(&root).unwrap().as_deref(), Some("beeper"));
        let profile = root.join("profiles").join("beeper");
        assert!(profile.join("config.toml").is_file());
        assert!(profile.join("state.json").is_file());
        assert!(profile.join("server_envs").join("abc.json").is_file());
        assert!(!root.join("config.toml").exists());
        assert!(!root.join("server_envs").exists());
        // Files of the whole installation stay in the root.
        assert!(root.join("install-receipt.json").is_file());
        // Nothing left to move.
        assert_eq!(migrate_root_in(&root).unwrap(), None);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_root_sign_in_from_an_old_client_replaces_the_profile() {
        let root = temp_root("inbox");
        let profile = root.join("profiles").join("release");
        std::fs::create_dir_all(profile.join("server_envs")).unwrap();
        std::fs::write(
            profile.join("config.toml"),
            "backend_url = \"https://dashboard.sealgate.ai\"\nclient_access_token = \"old\"\n",
        )
        .unwrap();
        std::fs::write(profile.join("server_envs").join("kept.json"), "kept").unwrap();
        std::fs::write(profile.join("server_envs").join("both.json"), "old").unwrap();

        std::fs::write(
            root.join("config.toml"),
            "backend_url = \"https://dashboard.sealgate.ai\"\nclient_access_token = \"new\"\n",
        )
        .unwrap();
        std::fs::create_dir_all(root.join("server_envs")).unwrap();
        std::fs::write(root.join("server_envs").join("both.json"), "new").unwrap();

        assert_eq!(migrate_root_in(&root).unwrap().as_deref(), Some("release"));
        let config = std::fs::read_to_string(profile.join("config.toml")).unwrap();
        assert!(config.contains("\"new\""), "{config}");
        let envs = profile.join("server_envs");
        assert_eq!(
            std::fs::read_to_string(envs.join("kept.json")).unwrap(),
            "kept"
        );
        assert_eq!(
            std::fs::read_to_string(envs.join("both.json")).unwrap(),
            "new"
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_move_that_stopped_halfway_finishes_on_the_next_run() {
        let root = temp_root("resume");
        // The state file already moved; the config is still in the root.
        let profile = root.join("profiles").join("beeper");
        std::fs::create_dir_all(&profile).unwrap();
        std::fs::write(profile.join("state.json"), "{}").unwrap();
        std::fs::write(
            root.join("config.toml"),
            "backend_url = \"https://beeper.sealgate.ai\"\n",
        )
        .unwrap();
        assert_eq!(migrate_root_in(&root).unwrap().as_deref(), Some("beeper"));
        assert!(profile.join("config.toml").is_file());
        assert!(profile.join("state.json").is_file());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn root_settings_without_a_backend_stay() {
        let root = temp_root("nobackend");
        std::fs::write(root.join("config.toml"), "[power]\nkeep_awake = \"on\"\n").unwrap();
        assert_eq!(migrate_root_in(&root).unwrap(), None);
        assert!(root.join("config.toml").is_file());
        std::fs::remove_dir_all(root).unwrap();
    }
}
