//! Reconnect backoff for one backend session loop.
//!
//! The wait before a reconnect doubles from [`BACKOFF_MIN`] to [`BACKOFF_MAX`],
//! with jitter on every wait. It returns to the floor only after a session
//! proved healthy: the handshake completed and the session then lasted
//! [`STABLE_SESSION_AFTER`]. A session that connects and dies sooner counts as
//! a failure, like a connect error. Without that rule an overloaded backend
//! that accepts connections and then answers too slowly is reconnected to
//! about once a second by every device, which keeps it overloaded.

use std::hash::{BuildHasher, Hasher};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use anyhow::Result;
use tokio::sync::Mutex;

use crate::tunnel::SessionCloseError;

/// First wait after a healthy session ends. The curve is 1s, 2s, 4s, 8s, ...
/// so a device is back within seconds of a short backend restart.
pub(crate) const BACKOFF_MIN: Duration = Duration::from_secs(1);

/// Ceiling of the curve (before jitter): 1, 2, 4, 8, 16, 32, 64, 120s.
///
/// Attempts fall 1, 3, 7, 15, 31, 63 and 127s into an outage, then every two
/// minutes. With the previous 30s cap they fell at 1, 3, 7, 15, 31, 61, 91 and
/// 121s, so the first half minute is unchanged and an outage of one to two
/// minutes can be noticed up to about 36s later (127s where it was 91s). After
/// a longer outage a device returns at most one capped wait (150s with jitter,
/// 60s on average) after the backend does. Against a backend that stays
/// unhealthy, each device makes one attempt every two minutes, where the
/// previous cap allowed four.
pub(crate) const BACKOFF_MAX: Duration = Duration::from_secs(120);

/// How long a session must last after `server_hello` before its end returns
/// the backoff to the floor. Longer than the 25 to 40 seconds a session
/// survives against a backend that is too slow to answer pings, so that
/// pattern keeps backing off.
pub(crate) const STABLE_SESSION_AFTER: Duration = Duration::from_secs(120);

/// Each wait is the base plus or minus this share of it, the capped one
/// included, so a fleet that lost its backend at one moment spreads out.
const JITTER_PERCENT: u64 = 25;

/// When one session completed its handshake and when it last heard from the
/// backend.
pub(crate) struct SessionClock {
    /// Set on `server_hello`.
    pub(crate) handshake: OnceLock<Instant>,
    /// Bumped by every inbound frame.
    pub(crate) last_inbound: Arc<Mutex<Instant>>,
}

impl SessionClock {
    pub(crate) fn new() -> Self {
        Self {
            handshake: OnceLock::new(),
            last_inbound: Arc::new(Mutex::new(Instant::now())),
        }
    }

    /// From `server_hello` to the last inbound frame, or `None` when the
    /// handshake never completed. The silence before a stale teardown is not
    /// time the session was healthy, so it does not count.
    pub(crate) async fn connected_for(&self) -> Option<Duration> {
        let heard = *self.last_inbound.lock().await;
        self.handshake
            .get()
            .map(|hello| heard.saturating_duration_since(*hello))
    }
}

/// How `run_one_session` returned without an error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SessionExit {
    /// The WebSocket closed without a reason.
    Closed,
    /// This machine ended the session: the configuration changed, or the
    /// machine resumed from sleep.
    Local,
}

/// How a session ended, as far as the backoff is concerned.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SessionEnd {
    /// Ended by this machine for a local reason. Says nothing about the
    /// backend, so the next attempt starts from the floor.
    Local,
    /// The backend gave this device to another connection (1008 `connection
    /// replaced`). Something else connects with the same device id, and a
    /// reconnect evicts it in turn, so this end always backs off, however
    /// long the session lasted.
    Replaced,
    /// Any other end, connect errors included. `connected_for` is the time from
    /// `server_hello` to the last inbound frame, or `None` when the handshake
    /// never completed.
    Remote { connected_for: Option<Duration> },
}

impl SessionEnd {
    /// `connected_for` runs from this session's `server_hello` to its last
    /// inbound frame, so the silence before a stale teardown does not count.
    pub(crate) fn classify(result: &Result<SessionExit>, connected_for: Option<Duration>) -> Self {
        match result {
            Ok(SessionExit::Local) => Self::Local,
            Err(error)
                if error
                    .downcast_ref::<SessionCloseError>()
                    .is_some_and(SessionCloseError::replaced) =>
            {
                Self::Replaced
            }
            _ => Self::Remote { connected_for },
        }
    }

    fn resets_backoff(self) -> bool {
        match self {
            Self::Local => true,
            Self::Replaced => false,
            Self::Remote { connected_for } => {
                connected_for.is_some_and(|lasted| lasted >= STABLE_SESSION_AFTER)
            }
        }
    }
}

/// The wait before the next connect attempt.
#[derive(Debug)]
pub(crate) struct Backoff {
    base: Duration,
}

impl Backoff {
    pub(crate) fn new() -> Self {
        Self { base: BACKOFF_MIN }
    }

    /// Start again from the floor: the connection configuration changed, so
    /// the history belongs to another connection.
    pub(crate) fn reset(&mut self) {
        self.base = BACKOFF_MIN;
    }

    /// Record how a session ended and return the wait before the next one.
    pub(crate) fn after_session(&mut self, end: SessionEnd) -> Duration {
        self.after_session_with(end, entropy())
    }

    fn after_session_with(&mut self, end: SessionEnd, entropy: u64) -> Duration {
        if end.resets_backoff() {
            self.base = BACKOFF_MIN;
        }
        let delay = jittered(self.base, entropy);
        self.base = (self.base * 2).min(BACKOFF_MAX);
        delay
    }
}

fn jittered(base: Duration, entropy: u64) -> Duration {
    let base_ms = base.as_millis() as u64;
    let spread_ms = base_ms * JITTER_PERCENT / 100;
    // Uniform over base - spread ..= base + spread.
    Duration::from_millis(base_ms - spread_ms + entropy % (2 * spread_ms + 1))
}

/// Random bits without an RNG crate: every `RandomState` is keyed from OS
/// randomness, so two devices do not draw the same sequence of waits.
fn entropy() -> u64 {
    std::collections::hash_map::RandomState::new()
        .build_hasher()
        .finish()
}

#[cfg(test)]
mod tests {
    use anyhow::anyhow;

    use super::*;

    /// Entropy for which `jittered` returns the base itself.
    fn no_jitter(base: Duration) -> u64 {
        base.as_millis() as u64 * JITTER_PERCENT / 100
    }

    fn wait(backoff: &mut Backoff, end: SessionEnd) -> Duration {
        let base = if end.resets_backoff() {
            BACKOFF_MIN
        } else {
            backoff.base
        };
        let entropy = no_jitter(base);
        backoff.after_session_with(end, entropy)
    }

    fn remote(connected_secs: Option<u64>) -> SessionEnd {
        SessionEnd::Remote {
            connected_for: connected_secs.map(Duration::from_secs),
        }
    }

    fn secs(waits: &[Duration]) -> Vec<u64> {
        waits.iter().map(Duration::as_secs).collect()
    }

    #[test]
    fn connect_failures_double_from_one_second_to_the_cap() {
        let mut backoff = Backoff::new();
        let waits: Vec<_> = (0..10).map(|_| wait(&mut backoff, remote(None))).collect();
        assert_eq!(secs(&waits), [1, 2, 4, 8, 16, 32, 64, 120, 120, 120]);
    }

    #[test]
    fn a_stale_heartbeat_teardown_advances_the_backoff() {
        // The overloaded-backend loop: the handshake completes, the backend
        // stops answering, and the heartbeat ends the session about 35s in.
        let stale: Result<SessionExit> = Err(anyhow!("no traffic from the backend"));
        let end = SessionEnd::classify(&stale, Some(Duration::from_secs(35)));
        assert_eq!(end, remote(Some(35)));

        let mut backoff = Backoff::new();
        let waits: Vec<_> = (0..4).map(|_| wait(&mut backoff, end)).collect();
        assert_eq!(secs(&waits), [1, 2, 4, 8]);
    }

    #[test]
    fn a_short_session_advances_however_it_ended() {
        let closed = SessionEnd::classify(&Ok(SessionExit::Closed), Some(Duration::from_secs(119)));
        let mut backoff = Backoff::new();
        let waits: Vec<_> = (0..3).map(|_| wait(&mut backoff, closed)).collect();
        assert_eq!(secs(&waits), [1, 2, 4]);
    }

    #[test]
    fn an_upgrade_without_a_handshake_is_not_a_success() {
        // The WebSocket opened and closed again, and server_hello never came.
        let end = SessionEnd::classify(&Ok(SessionExit::Closed), None);
        let mut backoff = Backoff::new();
        wait(&mut backoff, end);
        wait(&mut backoff, end);
        assert_eq!(wait(&mut backoff, end), Duration::from_secs(4));
    }

    #[test]
    fn a_session_stable_beyond_the_threshold_resets() {
        let mut backoff = Backoff::new();
        for _ in 0..6 {
            wait(&mut backoff, remote(None));
        }
        let stable = remote(Some(STABLE_SESSION_AFTER.as_secs()));
        assert_eq!(wait(&mut backoff, stable), BACKOFF_MIN);
        // The reconnect after it fails: the curve starts again from there.
        assert_eq!(wait(&mut backoff, remote(None)), Duration::from_secs(2));
        // An error does not undo a stable session.
        let failed: Result<SessionExit> = Err(anyhow!("WS recv failed"));
        let end = SessionEnd::classify(&failed, Some(Duration::from_secs(3600)));
        assert_eq!(wait(&mut backoff, end), BACKOFF_MIN);
    }

    #[test]
    fn being_replaced_backs_off_even_after_a_long_session() {
        let replaced: Result<SessionExit> = Err(SessionCloseError::Closed {
            code: 1008,
            reason: "connection replaced".into(),
        }
        .into());
        let end = SessionEnd::classify(&replaced, Some(Duration::from_secs(3600)));
        assert_eq!(end, SessionEnd::Replaced);

        let mut backoff = Backoff::new();
        let waits: Vec<_> = (0..9).map(|_| wait(&mut backoff, end)).collect();
        assert_eq!(secs(&waits), [1, 2, 4, 8, 16, 32, 64, 120, 120]);

        // Any other close is judged on how long the session lasted.
        let other: Result<SessionExit> = Err(SessionCloseError::Closed {
            code: 1008,
            reason: "organization policy changed".into(),
        }
        .into());
        let end = SessionEnd::classify(&other, Some(Duration::from_secs(3600)));
        assert_eq!(end, remote(Some(3600)));
    }

    #[test]
    fn a_local_end_and_a_reset_start_from_the_floor() {
        let mut backoff = Backoff::new();
        for _ in 0..6 {
            wait(&mut backoff, remote(None));
        }
        let local = SessionEnd::classify(&Ok(SessionExit::Local), None);
        assert_eq!(wait(&mut backoff, local), BACKOFF_MIN);

        for _ in 0..6 {
            wait(&mut backoff, remote(None));
        }
        backoff.reset();
        assert_eq!(wait(&mut backoff, remote(None)), BACKOFF_MIN);
    }

    #[test]
    fn every_wait_is_jittered_within_a_quarter_of_its_base() {
        let mut base = BACKOFF_MIN;
        loop {
            let base_ms = base.as_millis() as u64;
            let (low, high) = (base_ms * 3 / 4, base_ms * 5 / 4);
            let waits: Vec<u64> = (0..=2 * high)
                .map(|entropy| jittered(base, entropy).as_millis() as u64)
                .collect();
            // Both ends are reached and nothing falls outside, at the cap too.
            assert_eq!(waits.iter().min(), Some(&low), "{base:?}");
            assert_eq!(waits.iter().max(), Some(&high), "{base:?}");
            if base == BACKOFF_MAX {
                break;
            }
            base = (base * 2).min(BACKOFF_MAX);
        }
        assert_eq!(jittered(BACKOFF_MAX, 60_000), Duration::from_secs(150));
    }

    #[test]
    fn waits_at_the_cap_differ_between_devices() {
        let waits: std::collections::HashSet<Duration> = (0..64)
            .map(|_| {
                let mut backoff = Backoff { base: BACKOFF_MAX };
                backoff.after_session(remote(None))
            })
            .collect();
        assert!(waits.len() > 1, "64 devices drew the same capped wait");
        assert!(waits
            .iter()
            .all(|wait| (90..=150).contains(&wait.as_secs())));
    }

    #[tokio::test]
    async fn the_silence_before_a_stale_teardown_is_not_healthy_time() {
        let clock = SessionClock::new();
        assert_eq!(clock.connected_for().await, None, "no handshake yet");

        let hello = Instant::now();
        clock.handshake.set(hello).unwrap();
        // Traffic for 90s, then nothing until the teardown: 90s, whenever it is read.
        *clock.last_inbound.lock().await = hello + Duration::from_secs(90);
        let connected_for = clock.connected_for().await;
        assert_eq!(connected_for, Some(Duration::from_secs(90)));

        let stale: Result<SessionExit> = Err(anyhow::anyhow!("no traffic"));
        let mut backoff = Backoff::new();
        backoff.after_session(SessionEnd::classify(&stale, connected_for));
        assert!(
            backoff.base > BACKOFF_MIN,
            "a session healthy for 90s must back off"
        );
    }
}
