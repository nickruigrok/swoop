//! Takeover, Escape, resume and time.

use crate::commands::{
    CommandError, Decision, Effect, InputDestination, InputEvent, InputKind, Provenance, Reason,
    State, flags,
};

use super::{CommandSession, Pending, describe_action};

impl CommandSession {
    /// Physical or synthetic input. Takeover during Resolving, Executing or
    /// Verifying invalidates the generation immediately.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn input(&mut self, event: InputEvent, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let Some(active) = self.active.as_ref() else {
            return Ok(self.decision(Effect::None, Reason::None));
        };
        if event.provenance == Provenance::SelfGenerated
            || event.destination == InputDestination::SwoopPanel
        {
            return Ok(self.decision(Effect::None, Reason::None));
        }
        let takeover = match active.state {
            // Pointer travel to the panel is allowed while dispatch is suspended.
            State::AwaitingApproval => event.kind != InputKind::PointerMove,
            State::Resolving | State::Executing | State::Verifying => true,
            _ => false,
        };
        if takeover {
            Ok(self.interrupt(now))
        } else {
            Ok(self.decision(Effect::None, Reason::None))
        }
    }

    /// Escape: cancels a draft, rejects a pending approval or interrupts work.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn escape(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        match self.state() {
            State::Listening => Ok(self.stop_listening(now, Reason::ListeningCancelled)),
            State::AwaitingApproval => {
                Ok(self.finish(now, Effect::Explain, Reason::ApprovalRejected))
            }
            State::Resolving | State::Executing | State::Verifying => Ok(self.interrupt(now)),
            _ => Ok(self.decision(Effect::None, Reason::None)),
        }
    }

    /// Resumes an interrupted task with a new generation and fresh resolution.
    /// Refused if a prior effect may have completed: ask for a new request.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidState`] without an active session or outside
    /// Interrupted, and [`CommandError::InvalidArgument`] if `now` precedes an
    /// earlier call.
    pub fn resume(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let in_flight = self.in_flight.is_some();
        let active = self.active_mut()?;
        if active.state != State::Interrupted {
            return Err(CommandError::InvalidState("nothing to resume"));
        }
        let resumable = !in_flight
            && active.task.is_some()
            && active.interruption.is_some_and(|i| i.resumable());
        if !resumable {
            let bits = if in_flight {
                flags::UNCERTAIN_EFFECT
            } else {
                active.interruption.map_or(0, |i| i.flags())
            };
            let mut d = self.decision(Effect::Explain, Reason::ResumeNotAllowed);
            d.flags = bits;
            return Ok(d);
        }
        active.interruption = None;
        if let Some(task) = active.task.as_mut() {
            task.unpause(now);
            // Nothing observed before the interruption is trusted again:
            // the target, its controls, focus and geometry may all have
            // changed, and the mode or capabilities with them. The
            // interrupted proposal never took effect, so the model may
            // propose it again.
            task.forget_observation();
        }
        self.candidates.clear();
        self.generation += 1;
        Ok(self.begin_resolution(now, Reason::Resumed))
    }

    /// The user edited the request draft in Swoop's panel (typed, deleted or
    /// pasted; not focus, caret movement or a programmatic change). Only in
    /// Ready does it restart the idle timeout, so a session is not ended
    /// while someone is composing. Deadlines reached by `now` apply first:
    /// an expired session ends and is never revived. Elsewhere it changes
    /// nothing: no task, approval, provider, verification or recording
    /// deadline, no generation and no outstanding dispatch. Without a
    /// session it is inert.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn draft_edited(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        if let Some(active) = self.active.as_mut()
            && active.state == State::Ready
        {
            active.idle_since = now;
        }
        Ok(self.decision(Effect::None, Reason::None))
    }

    /// Processes expired deadlines and verification re-queries. Call at
    /// `Decision::deadline_ns` or later.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn poll(&mut self, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let requery_ns = self.config.verification_requery_ns;
        if let Some(task) = self.task_mut()
            && let Pending::Verify {
                action,
                deadline,
                requery_at,
                ..
            } = &mut task.pending
            && now >= *requery_at
        {
            *requery_at = now.saturating_add(requery_ns).min(*deadline);
            let action = action.clone();
            let mut d = self.decision(Effect::Verify, Reason::None);
            describe_action(&mut d, &action);
            return Ok(d);
        }
        Ok(self.decision(Effect::None, Reason::None))
    }
}
