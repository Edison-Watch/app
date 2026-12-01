//! Discovery and lifecycle of backend sessions in one daemon process.

use std::collections::HashSet;
use std::time::Duration;

use anyhow::Result;
use tokio::sync::watch;
use tracing::{warn, Instrument};

use crate::config::PersistedConfig;
use crate::daemon_auth::RunArgs;
use crate::{daemon, paths};

const PROFILE_POLL_INTERVAL: Duration = Duration::from_secs(1);

pub async fn run(args: RunArgs) -> Result<()> {
    #[cfg(windows)]
    crate::platform::windows::kill_children_on_exit();
    crate::proc::init_child_env().await;

    let (shutdown, signal) = watch::channel(false);
    let mut sessions = tokio::task::JoinSet::new();
    let mut active_profiles = HashSet::new();
    let mut poll = tokio::time::interval(PROFILE_POLL_INTERVAL);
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
    let result = paths::with_profile(profile.clone(), daemon::run_backend(args, signal))
        .instrument(span)
        .await;
    (profile, result)
}

pub(crate) async fn wait_for_shutdown(mut signal: watch::Receiver<bool>) {
    let _ = signal.wait_for(|shutdown| *shutdown).await;
}

/// A single installed daemon can start with any usable backend profile.
pub fn ensure_daemon_installable() -> Result<()> {
    let default = PersistedConfig::load().and_then(|config| config.ensure_installable());
    if default.is_ok() {
        return default;
    }
    for name in paths::profile_names()? {
        let path = paths::profile_dir(&name)?.join("config.toml");
        if PersistedConfig::load_from(&path)
            .and_then(|config| config.ensure_installable())
            .is_ok()
        {
            return Ok(());
        }
    }
    default
}
