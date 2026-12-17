//! Push-to-talk recording.

use crate::capabilities::Capability;
use crate::commands::{CommandError, Decision, Effect, Reason, State, cleanup};

use super::{CommandSession, IN_FLIGHT, Voice};

impl CommandSession {
    /// Push to talk began. Partial transcripts stay native and never reach the engine.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidState`] without an active session, outside Ready
    /// or Interrupted, or while a dispatch result is outstanding, and
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn begin_listening(&mut self, now: u64) -> Result<Decision, CommandError> {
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
        active.state = State::Listening;
        active.voice = Some(Voice {
            since: now,
            released_at: None,
        });
        active.task = None;
        active.interruption = None;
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
