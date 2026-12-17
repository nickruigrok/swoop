//! Capture stream lifecycle: start on first use, release after the last
//! consumer lets go (with a short reuse grace period), stop immediately on
//! cancellation or loss of scope.

use crate::observation::{CONSUMER_COUNT, Consumer};

/// Default reuse grace period after the last consumer releases the capture.
pub const DEFAULT_RELEASE_GRACE_NS: u64 = 500_000_000;

/// What the adapter must do with its capture stream.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum CaptureCommand {
    /// Leave the stream as it is.
    None = 0,
    /// Start the scoped stream.
    Start = 1,
    /// Stop the stream and release every retained buffer.
    Stop = 2,
    /// The reuse grace period had already expired when a consumer acquired
    /// the stream: stop the old stream and release every retained buffer,
    /// then start a fresh stream. Frames from the old stream are discontinuous.
    Restart = 3,
}

/// A command plus the next time the adapter must call `poll`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CaptureUpdate {
    pub command: CaptureCommand,
    pub next_deadline_ns: Option<u64>,
}

impl CaptureUpdate {
    pub const NONE: Self = Self {
        command: CaptureCommand::None,
        next_deadline_ns: None,
    };
}

#[derive(Debug)]
pub(crate) struct CaptureLease {
    grace_ns: u64,
    holders: [bool; CONSUMER_COUNT],
    running: bool,
    stop_at: Option<u64>,
}

impl CaptureLease {
    pub(crate) fn new(grace_ns: u64) -> Self {
        Self {
            grace_ns,
            holders: [false; CONSUMER_COUNT],
            running: false,
            stop_at: None,
        }
    }

    pub(crate) fn is_running(&self) -> bool {
        self.running
    }

    pub(crate) fn holds(&self, consumer: Consumer) -> bool {
        self.holders[consumer.index()]
    }

    /// Attaches `consumer`. An expired grace deadline is processed first, so a
    /// stream that should already have stopped is restarted, never silently reused.
    pub(crate) fn acquire(&mut self, consumer: Consumer, now: u64) -> CaptureUpdate {
        let expired = self.stop_at.is_some_and(|stop_at| now >= stop_at);
        self.holders[consumer.index()] = true;
        self.stop_at = None;
        if expired {
            // Still running afterwards: the new stream replaces the old one.
            CaptureUpdate {
                command: CaptureCommand::Restart,
                next_deadline_ns: None,
            }
        } else if self.running {
            CaptureUpdate::NONE
        } else {
            self.running = true;
            CaptureUpdate {
                command: CaptureCommand::Start,
                next_deadline_ns: None,
            }
        }
    }

    pub(crate) fn release(&mut self, consumer: Consumer, now: u64) -> CaptureUpdate {
        self.holders[consumer.index()] = false;
        if self.running && self.holders.iter().all(|held| !held) {
            let stop_at = now.saturating_add(self.grace_ns);
            self.stop_at = Some(stop_at);
            if self.grace_ns == 0 {
                return self.poll(now);
            }
        }
        self.update()
    }

    /// Stops the stream once the grace deadline is reached. A deadline reached
    /// exactly at its timestamp is expired.
    pub(crate) fn poll(&mut self, now: u64) -> CaptureUpdate {
        if let Some(stop_at) = self.stop_at
            && now >= stop_at
        {
            self.stop_at = None;
            self.running = false;
            return CaptureUpdate {
                command: CaptureCommand::Stop,
                next_deadline_ns: None,
            };
        }
        self.update()
    }

    /// Stops immediately and forgets every holder.
    pub(crate) fn stop_now(&mut self) -> CaptureUpdate {
        self.holders = [false; CONSUMER_COUNT];
        self.stop_at = None;
        if self.running {
            self.running = false;
            CaptureUpdate {
                command: CaptureCommand::Stop,
                next_deadline_ns: None,
            }
        } else {
            CaptureUpdate::NONE
        }
    }

    fn update(&self) -> CaptureUpdate {
        CaptureUpdate {
            command: CaptureCommand::None,
            next_deadline_ns: self.stop_at,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn release_on_idle_after_grace() {
        let mut lease = CaptureLease::new(500);
        assert_eq!(
            lease.acquire(Consumer::Verifier, 0).command,
            CaptureCommand::Start
        );
        assert_eq!(
            lease.acquire(Consumer::Model, 0).command,
            CaptureCommand::None
        );
        assert_eq!(lease.release(Consumer::Verifier, 10), CaptureUpdate::NONE);
        let update = lease.release(Consumer::Model, 100);
        assert_eq!(update.next_deadline_ns, Some(600));
        assert_eq!(lease.poll(599).command, CaptureCommand::None);
        assert_eq!(
            lease.poll(600).command,
            CaptureCommand::Stop,
            "exact deadline expires"
        );
        assert!(!lease.is_running());
    }

    #[test]
    fn reacquire_within_grace_keeps_stream() {
        let mut lease = CaptureLease::new(500);
        lease.acquire(Consumer::Verifier, 0);
        lease.release(Consumer::Verifier, 0);
        assert_eq!(
            lease.acquire(Consumer::Verifier, 499).command,
            CaptureCommand::None
        );
        assert_eq!(lease.poll(10_000).command, CaptureCommand::None);
        assert!(lease.is_running());
    }

    #[test]
    fn stop_now_is_immediate() {
        let mut lease = CaptureLease::new(500);
        lease.acquire(Consumer::Model, 0);
        assert_eq!(lease.stop_now().command, CaptureCommand::Stop);
        assert_eq!(lease.stop_now().command, CaptureCommand::None);
        assert!(!lease.holds(Consumer::Model));
    }

    #[test]
    fn acquire_after_expired_grace_restarts() {
        let mut lease = CaptureLease::new(500);
        lease.acquire(Consumer::Verifier, 0);
        lease.release(Consumer::Verifier, 0);
        // The deadline expired at exactly 500 before anyone polled.
        let update = lease.acquire(Consumer::Model, 500);
        assert_eq!(update.command, CaptureCommand::Restart);
        assert_eq!(update.next_deadline_ns, None);
        assert!(lease.is_running());
        assert!(lease.holds(Consumer::Model));
        assert_eq!(lease.poll(10_000), CaptureUpdate::NONE, "deadline cleared");
        assert_eq!(
            lease.acquire(Consumer::Verifier, 10_000),
            CaptureUpdate::NONE
        );
    }
}
