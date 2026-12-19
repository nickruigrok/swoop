//! Requests, element snapshots and approvals.

use crate::commands::elements::Snapshot;
use crate::commands::grammar::{Intent, IntentKind, LiteralError, ParseError};
use crate::commands::verify::Facts;
use crate::commands::{
    CommandError, Decision, Effect, Reason, RequestSource, State, cleanup, grammar,
};

use super::{
    CommandSession, IN_FLIGHT, Interpretation, Pending, Task, describe_action, next_id, refusal,
    task_mut,
};

impl CommandSession {
    /// Submits a typed request (Ready or Interrupted) or a final voice
    /// transcript (Listening). Typed and spoken text take the same path: the
    /// local grammar first, then (only for [`ParseError::Unrecognized`]) the
    /// open path of [`CommandSession::submit_goal`].
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidState`] without an active session, in a state
    /// that does not accept `source`, or while a dispatch result is
    /// outstanding, and [`CommandError::InvalidArgument`] if `now` precedes an
    /// earlier call.
    pub fn submit_request(
        &mut self,
        text: &str,
        source: RequestSource,
        now: u64,
    ) -> Result<Decision, CommandError> {
        if let Some(d) = self.accept_submission(source, now)? {
            return Ok(d);
        }
        match grammar::parse(text) {
            Ok(intent) => self.begin_task(text, Some(intent), Interpretation::LocalFirst, now),
            Err(ParseError::Unrecognized) => {
                self.begin_task(text, None, Interpretation::LocalFirst, now)
            }
            Err(error) => {
                let attempted = grammar::attempted_intent(text);
                Ok(self.reject_submission(now, parse_reason(error), attempted))
            }
        }
    }

    /// Submits a free-form goal: typed (Ready or Interrupted) or a final voice
    /// transcript (Listening), with the same arguments, states and lifecycle
    /// rules as [`CommandSession::submit_request`].
    ///
    /// The local grammar never interprets a goal, even one that spells a
    /// known command such as `focus search` or `type ...`: the text is only
    /// validated ([`grammar::validate_goal`]) and always takes the open path.
    /// That path is the one an unrecognized request takes, with every
    /// protection it has: without a ready remote selection and text consent
    /// the goal ends with `Explain` / [`Reason::Unrecognized`] and nothing
    /// leaves; otherwise each step is planned from a fresh element query, the
    /// exact payload (and any image approval) is prepared before transmit,
    /// every model proposal is validated against the elements supplied for
    /// that request and held to the Guide/Act, approval, fact re-read and
    /// verification rules, and a verified step re-observes the window before
    /// the next proposal. Budgets, takeover and interruption apply unchanged.
    ///
    /// With image consent (the session's explicit image opt-in, which the
    /// model must support and visual capture must allow), every payload of a
    /// goal asks for one freshly captured image of the selected window, also
    /// when the snapshot is complete: each re-planned step asks again and
    /// never reuses an earlier image. Every image payload stops for its own
    /// approval, and a rectangle the model proposes in that image is only
    /// ever a highlight, in Guide and Act alike.
    ///
    /// # Errors
    ///
    /// As for [`CommandSession::submit_request`].
    pub fn submit_goal(
        &mut self,
        text: &str,
        source: RequestSource,
        now: u64,
    ) -> Result<Decision, CommandError> {
        if let Some(d) = self.accept_submission(source, now)? {
            return Ok(d);
        }
        match grammar::validate_goal(text) {
            Ok(goal) => self.begin_task(goal, None, Interpretation::ModelFirst, now),
            Err(error) => Ok(self.reject_submission(now, parse_reason(error), IntentKind::Open)),
        }
    }

    /// Lifecycle validation shared by every text submission: applies the
    /// clock and deadlines, checks the session, the state for `source` and
    /// any outstanding dispatch, then discards the previous draft, task and
    /// interruption under a new generation. A task kept while listening
    /// (see [`CommandSession::begin_listening_keeping_task`]) is discarded
    /// only once the transcript starts a new task, never by a deadline
    /// reached first or a transcript the grammar rejects.
    ///
    /// Returns the expiry decision when a deadline applied first, in which
    /// case nothing was submitted.
    fn accept_submission(
        &mut self,
        source: RequestSource,
        now: u64,
    ) -> Result<Option<Decision>, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(Some(d));
        }
        let in_flight = self.in_flight.is_some();
        let active = self.active_mut()?;
        let allowed = match source {
            RequestSource::Typed => matches!(active.state, State::Ready | State::Interrupted),
            RequestSource::Voice => active.state == State::Listening,
        };
        if !allowed {
            return Err(CommandError::InvalidState(
                "request not accepted in this state",
            ));
        }
        if in_flight {
            return Err(CommandError::InvalidState(IN_FLIGHT));
        }
        if !active.keeps_task() {
            active.interruption = None;
            active.task = None;
        }
        active.voice = None;
        self.generation += 1;
        self.candidates.clear();
        Ok(None)
    }

    /// Asks locally about a submission that never became a task.
    /// A task kept while listening is Interrupted again, as resumable as it was.
    fn reject_submission(&mut self, now: u64, reason: Reason, intent: IntentKind) -> Decision {
        let mut kept = None;
        if let Some(active) = self.active.as_mut() {
            kept = active.task.as_ref().and(active.interruption);
            active.last_intent = intent;
            active.state = if kept.is_some() {
                State::Interrupted
            } else {
                State::Ready
            };
            active.idle_since = now;
        }
        let mut d = self.decision(Effect::Clarify, reason);
        d.cleanup = cleanup::HIDE_HIGHLIGHT;
        if let Some(interruption) = kept {
            d.flags |= interruption.flags();
        }
        d
    }

    /// Starts a task for accepted `text`. `None` is the open path.
    fn begin_task(
        &mut self,
        text: &str,
        intent: Option<Intent>,
        interpretation: Interpretation,
        now: u64,
    ) -> Result<Decision, CommandError> {
        let active = self.active_mut()?;
        active.last_intent = intent.as_ref().map_or(IntentKind::Open, Intent::kind);
        // The transcript replaces any task kept while it was spoken.
        active.interruption = None;
        active.task = Some(Task::new(
            grammar::trim_horizontal(text).to_owned(),
            intent,
            interpretation,
            now,
        ));
        let mut d = self.begin_resolution(now, Reason::None);
        d.cleanup |= cleanup::HIDE_HIGHLIGHT;
        Ok(d)
    }

    /// Answers a `QueryElements` request.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call, or
    /// for an invalid snapshot, which also ends the task.
    pub fn submit_elements(
        &mut self,
        snapshot: Snapshot,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let generation = self.generation;
        let Some(active) = self.active.as_mut() else {
            return Ok(self.stale());
        };
        let current_geometry = active.geometry_revision;
        let Some(task) = active.task.as_mut() else {
            return Ok(self.stale());
        };
        let matches = matches!(task.pending, Pending::Query { request_id } if request_id == snapshot.request_id)
            && snapshot.generation == generation;
        if !matches {
            return Ok(self.stale());
        }
        if snapshot.validate().is_err() {
            return Err(self.abort(now, "invalid element snapshot"));
        }
        task.pending = Pending::None;
        if snapshot.geometry_revision < current_geometry {
            return Ok(self.re_resolve(now));
        }
        active.geometry_revision = snapshot.geometry_revision;
        task.snapshot = Some(snapshot);
        let step = self.choose();
        Ok(self.apply(step, now))
    }

    /// Answers a `ReadFacts` request before an approval prompt.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call, or
    /// for invalid facts, which also ends the task.
    pub fn submit_facts(
        &mut self,
        request_id: u64,
        generation: u64,
        facts: Facts,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let current = self.generation;
        let model_refusal = self.model_refusal();
        let Some(task) = task_mut(&mut self.active) else {
            return Ok(self.stale());
        };
        let action = match &task.pending {
            Pending::Facts {
                request_id: id,
                action,
            } if *id == request_id && generation == current => action.clone(),
            _ => return Ok(self.stale()),
        };
        if let Some((reason, capability)) = model_refusal {
            return Ok(self.cancel_model_work(now, reason, capability));
        }
        if facts.validate().is_err() {
            return Err(self.abort(now, "invalid element facts"));
        }
        if let Some((reason, retry)) = refusal(&action, &facts, None) {
            return Ok(self.refuse(now, reason, retry));
        }
        let approval_id = next_id(&mut self.last_id);
        let deadline = now.saturating_add(self.config.approval_timeout_ns);
        task.pause(now);
        task.pending = Pending::ActionApproval {
            approval_id,
            deadline,
            action: action.clone(),
            facts,
        };
        self.set_state(State::AwaitingApproval);
        let mut d = self.decision(Effect::RequestApproval, Reason::ApprovalRequired);
        d.approval_id = approval_id;
        describe_action(&mut d, &action);
        // The prompt shows exactly the field contents that would be submitted.
        if action.kind == crate::commands::ActionKind::ConfirmField {
            d.text_length = super::text_len(self.text_for(approval_id));
        }
        Ok(d)
    }

    /// Approves exactly one pending approval. `payload_digest` must match the
    /// prepared payload for a payload approval and is ignored otherwise.
    /// Unknown, expired or already used IDs never approve anything.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn approve(
        &mut self,
        approval_id: u64,
        payload_digest: u64,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let model_refusal = self.model_refusal();
        let Some(task) = self.task_mut() else {
            return Ok(self.stale());
        };
        match std::mem::replace(&mut task.pending, Pending::None) {
            Pending::ActionApproval {
                approval_id: id,
                action,
                facts,
                ..
            } if id == approval_id => {
                // An approval for model work is single-use and never outlives
                // the consent, provider or credentials it was proposed under.
                if let Some((reason, capability)) = model_refusal {
                    return Ok(self.cancel_model_work(now, reason, capability));
                }
                task.unpause(now);
                task.pending = Pending::Dispatch {
                    action: action.clone(),
                    approved: Some(facts),
                };
                self.set_state(State::Executing);
                let mut d = self.decision(Effect::PrepareDispatch, Reason::None);
                describe_action(&mut d, &action);
                Ok(d)
            }
            Pending::PayloadApproval {
                approval_id: id,
                request_id,
                digest,
                ..
            } if id == approval_id => {
                task.unpause(now);
                if digest != payload_digest {
                    return Ok(self.finish(now, Effect::Explain, Reason::PayloadChanged));
                }
                Ok(self.transmit(request_id, now))
            }
            other => {
                task.pending = other;
                Ok(self.stale())
            }
        }
    }

    /// Rejects a pending approval. The task is discarded.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn reject(&mut self, approval_id: u64, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let matches = self.task().is_some_and(|t| match t.pending {
            Pending::ActionApproval {
                approval_id: id, ..
            }
            | Pending::PayloadApproval {
                approval_id: id, ..
            } => id == approval_id,
            _ => false,
        });
        if !matches {
            return Ok(self.stale());
        }
        Ok(self.finish(now, Effect::Explain, Reason::ApprovalRejected))
    }
}

fn parse_reason(error: ParseError) -> Reason {
    match error {
        ParseError::Empty => Reason::EmptyRequest,
        ParseError::TooLong => Reason::RequestTooLong,
        ParseError::ControlCharacter => Reason::ControlCharacter,
        ParseError::InvalidLabel => Reason::InvalidLabel,
        ParseError::Unrecognized => Reason::Unrecognized,
        ParseError::Literal(LiteralError::Empty) => Reason::LiteralEmpty,
        ParseError::Literal(LiteralError::ControlCharacter) => Reason::LiteralControlCharacter,
        ParseError::Literal(LiteralError::LineBreak) => Reason::LiteralLineBreak,
        ParseError::Literal(LiteralError::TooLong) => Reason::LiteralTooLong,
    }
}
