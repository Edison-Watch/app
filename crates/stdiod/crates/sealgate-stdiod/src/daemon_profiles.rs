//! Discovery and lifecycle of backend sessions in one daemon process.

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use anyhow::Result;
use tokio::sync::watch;
use tokio::time::sleep;
use tracing::{info, warn, Instrument};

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
    // Each profile's own stop signal, so a profile that is removed while the
    // daemon runs (an uninstaller's purge) disconnects.
    let mut active: HashMap<String, watch::Sender<bool>> = HashMap::new();
    let mut poll = tokio::time::interval(PROFILE_POLL_INTERVAL);
    // The last error from moving a root sign-in: the poll retries every
    // second, so the same error is logged only once.
    let mut migrate_error: Option<String> = None;
    let stop = crate::process_shutdown::wait();
    tokio::pin!(stop);

    // A sign-in given on the command line or in the environment
    // (SEALGATE_BACKEND_URL, SEALGATE_API_KEY) has no profile: it runs from
    // the config root, as it always did.
    if args.backend.is_some() || args.api_key.is_some() {
        sessions.spawn(run_profile(None, args.clone(), signal.clone()));
    }

    let outcome = loop {
        tokio::select! {
            _ = &mut stop => break Ok(()),
            _ = poll.tick() => {
                // An older client can still sign in to the config root.
                match crate::profiles::migrate_root() {
                    Ok(_) => migrate_error = None,
                    Err(error) => {
                        let error = format!("{error:#}");
                        if migrate_error.as_deref() != Some(error.as_str()) {
                            warn!(%error, "could not move the sign-in into its profile");
                            migrate_error = Some(error);
                        }
                    }
                }
                match enabled_profiles() {
                    Ok(names) => {
                        active.retain(|name, stop| {
                            let keep = names.contains(name);
                            if !keep {
                                info!(profile = %name, "profile removed; disconnecting it");
                                stop.send_replace(true);
                            }
                            keep
                        });
                        for name in names {
                            if active.contains_key(&name) {
                                continue;
                            }
                            let (stop, profile_signal) = watch::channel(false);
                            active.insert(name.clone(), stop);
                            sessions.spawn(run_profile(
                                Some(name),
                                RunArgs::default(),
                                either(signal.clone(), profile_signal),
                            ));
                        }
                    }
                    Err(error) => warn!(%error, "could not discover backend profiles"),
                }
            }
            Some(result) = sessions.join_next() => {
                // A session exits normally only when it is told to stop.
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

/// A signal that turns true when either input does: the daemon's shutdown or
/// the profile's own stop.
fn either(
    mut first: watch::Receiver<bool>,
    mut second: watch::Receiver<bool>,
) -> watch::Receiver<bool> {
    let (sender, receiver) = watch::channel(*first.borrow() || *second.borrow());
    tokio::spawn(async move {
        tokio::select! {
            _ = first.wait_for(|stop| *stop) => {}
            _ = second.wait_for(|stop| *stop) => {}
            _ = sender.closed() => return,
        }
        sender.send_replace(true);
    });
    receiver
}

async fn run_profile(profile: Option<String>, args: RunArgs, signal: watch::Receiver<bool>) {
    let span = tracing::info_span!(
        "backend_session",
        profile = profile.as_deref().unwrap_or("environment")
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

/// Profiles to connect: every one an uninstaller did not turn off.
fn enabled_profiles() -> Result<HashSet<String>> {
    let mut names = HashSet::new();
    for name in paths::profile_names()? {
        if !crate::installs::is_disabled(&paths::profile_dir(&name)?) {
            names.insert(name);
        }
    }
    Ok(names)
}

/// The daemon can start once a profile has a usable sign-in.
pub fn ensure_daemon_installable() -> Result<()> {
    let mut names: Vec<_> = enabled_profiles()?.into_iter().collect();
    names.sort();
    let mut first_error = None;
    for name in &names {
        let path = paths::profile_dir(name)?.join("config.toml");
        match PersistedConfig::load_from(&path).and_then(|config| config.ensure_installable()) {
            Ok(()) => return Ok(()),
            Err(error) => {
                first_error.get_or_insert(error.context(format!("profile '{name}'")));
            }
        }
    }
    Err(first_error.unwrap_or_else(|| {
        anyhow::anyhow!("not signed in: run `sealgate-stdiod login --backend <url>` first")
    }))
}
