//! Push-to-talk recording.

use crate::capabilities::Capability;
use crate::commands::{CommandError, Decision, Effect, Reason, State, cleanup};

use super::{CommandSession, IN_FLIGHT, Voice};

impl CommandSession {
    /// Push to talk began. Partial transcripts stay native and never reach
    /// the engine. Any task and interruption are discarded.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidState`] without an active session, outside Ready
    /// or Interrupted, or while a dispatch result is outstanding, and
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn begin_listening(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.listen(now, false)
    }

    /// Push to talk began for speech that may replace a resumable interrupted
    /// task (a correction of it). The task is kept, paused, until a final
    /// transcript is accepted as a new task: cancelling, a recognition
    /// failure, the recording or finalization deadline, a capability loss
    /// that ends the draft, or a transcript the grammar rejects returns to
    /// Interrupted with the task resumable as it was (`RESUMABLE`). Every
    /// rule that ends or invalidates an interrupted task (a mode, provider,
    /// consent or capability change, stop) applies to the kept task as it
    /// would in Interrupted; the draft itself continues unless the rule ends
    /// it. A non-resumable interruption is never kept: it is discarded as by
    /// [`CommandSession::begin_listening`]. While a task is kept, every
    /// decision in Listening carries `RESUMABLE`.
    ///
    /// # Errors
    ///
    /// As for [`CommandSession::begin_listening`].
    pub fn begin_listening_keeping_task(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.listen(now, true)
    }

    fn listen(&mut self, now: u64, keep_task: bool) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let caps = self.capabilities;
        let in_flight = self.in_flight.is_some();
        let active = self.active_mut()?;
        if !matches!(active.state, State::Ready | State::Interrupted) {
            return Err(CommandError::InvalidState(
                "listening requires Ready or Interrupted",
            ));
        }
        if in_flight {
            return Err(CommandError::InvalidState(IN_FLIGHT));
        }
        if !caps.get(Capability::LocalTranscription).is_available() {
            let mut d = self.decision(Effect::Explain, Reason::MissingCapability);
            d.capability = Some(Capability::LocalTranscription);
            return Ok(d);
        }
        let keep = keep_task
            && active.state == State::Interrupted
            && active.task.is_some()
            && active.interruption.is_some_and(|i| i.resumable());
        active.state = State::Listening;
        active.voice = Some(Voice {
            since: now,
            released_at: None,
        });
        if !keep {
            active.task = None;
            active.interruption = None;
        }
        let mut d = self.decision(Effect::None, Reason::ListeningStarted);
        d.cleanup = cleanup::HIDE_HIGHLIGHT;
        Ok(d)
    }

    /// The push-to-talk trigger was released: audio stops and the final
    /// transcript is awaited until `voice_finalization_ns` after now, even
    /// past the recording limit. Releasing at or after the recording limit is
    /// too late (the draft is already discarded). A repeated release, or one
    /// outside Listening, changes nothing.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn release_listening(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        if let Some(active) = self.active.as_mut()
            && active.state == State::Listening
            && let Some(voice) = active.voice.as_mut()
            && voice.released_at.is_none()
        {
            voice.released_at = Some(now);
        }
        Ok(self.decision(Effect::None, Reason::None))
    }

    /// Escape or release without a final transcript: discard the draft.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn cancel_listening(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        Ok(self.stop_listening(now, Reason::ListeningCancelled))
    }

    /// Recognition failure, audio loss or overflow: discard the incomplete command.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn listening_failed(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        Ok(self.stop_listening(now, Reason::VoiceFailed))
    }
}
