//! Discovery and lifecycle of backend sessions in one daemon process.

use std::collections::HashSet;
use std::time::Duration;

use anyhow::Result;
use tokio::sync::watch;
use tokio::time::sleep;
use tracing::{warn, Instrument};

use crate::config::PersistedConfig;
use crate::daemon_auth::RunArgs;
use crate::{daemon, paths};

const PROFILE_POLL_INTERVAL: Duration = Duration::from_secs(1);
const PROFILE_RETRY_DELAY: Duration = Duration::from_secs(10);

pub async fn run(args: RunArgs) -> Result<()> {
    #[cfg(windows)]
    crate::platform::windows::kill_children_on_exit();
    crate::proc::init_child_env().await;
    // SealGate's agent skill, once per version and per machine (not per
    // profile), off the connection path.
    crate::setup::skills::start_in_background();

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
            Some(result) = sessions.join_next() => {
                // A session exits normally only after shutdown is requested.
                // A panic is a daemon failure so the service manager can restart it.
                if let Err(error) = result {
                    break Err(error.into());
                }
            },
        }
    };

    shutdown.send_replace(true);
    // End the skills CLI with its whole tree, so it cannot write the skill
    // after the daemon (and its lock) is gone.
    crate::setup::skills::stop_in_flight().await;
    while let Some(result) = sessions.join_next().await {
        result?;
    }
    outcome
}

async fn run_profile(profile: Option<String>, args: RunArgs, signal: watch::Receiver<bool>) {
    let span = tracing::info_span!(
        "backend_session",
        profile = profile.as_deref().unwrap_or("default")
    );
    paths::with_profile(profile, async {
        loop {
            match daemon::run_backend(args.clone(), signal.clone()).await {
                Ok(()) => return,
                Err(error) => warn!(%error, "backend session stopped; will retry"),
            }
            tokio::select! {
                _ = sleep(PROFILE_RETRY_DELAY) => {}
                _ = wait_for_shutdown(signal.clone()) => return,
            }
        }
    })
    .instrument(span)
    .await;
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
