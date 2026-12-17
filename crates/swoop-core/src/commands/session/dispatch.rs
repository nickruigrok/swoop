//! The dispatch boundary and verification after it.

use crate::commands::policy::{ActionKind, Mode};
use crate::commands::verify::{Check, Facts, Failure};
use crate::commands::{
    CommandError, Decision, DispatchOutcome, Effect, Reason, State, flags, policy, verify,
};

use super::{CommandSession, IN_FLIGHT, Pending, describe_action, refusal};

impl CommandSession {
    /// The dispatch boundary. Call with facts re-read immediately before the
    /// native call. Only an `Effect::Perform` result authorizes the primitive.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call, or
    /// for invalid facts, which also ends the task.
    /// [`CommandError::InvalidState`] while another action's dispatch result
    /// is outstanding.
    pub fn authorize_dispatch(
        &mut self,
        action_id: u64,
        generation: u64,
        facts: Facts,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let current = self.generation;
        let caps = self.capabilities;
        let max_primitives = self.config.max_primitives;
        let in_flight = self.in_flight.is_some();
        let model_refusal = self.model_refusal();
        let Some(active) = self.active.as_mut() else {
            return Ok(self.stale());
        };
        let mode = active.mode;
        let Some(task) = active.task.as_mut() else {
            return Ok(self.stale());
        };
        let (action, approved) = match &task.pending {
            Pending::Dispatch { action, approved }
                if action.action_id == action_id && generation == current =>
            {
                (action.clone(), approved.clone())
            }
            _ => return Ok(self.stale()),
        };
        // Never reached through the public flow (new work waits for the
        // report), but one primitive at a time is a hard rule.
        if in_flight {
            return Err(CommandError::InvalidState(IN_FLIGHT));
        }
        // The last check before a model-steered primitive runs: consent, the
        // provider and credentials are re-read now, not trusted from approval.
        if let Some((reason, capability)) = model_refusal {
            return Ok(self.cancel_model_work(now, reason, capability));
        }
        if facts.validate().is_err() {
            return Err(self.abort(now, "invalid element facts"));
        }
        if mode != Mode::Act {
            return Ok(self.finish(now, Effect::Explain, Reason::GuideOnly));
        }
        if let Some(missing) = policy::missing_act_capability(&caps) {
            let mut d = self.finish(now, Effect::Explain, Reason::MissingCapability);
            d.capability = Some(missing);
            return Ok(d);
        }
        if policy::requires_approval(action.kind, action.source) && approved.is_none() {
            return Ok(self.finish(now, Effect::Explain, Reason::ApprovalRequired));
        }
        if task.primitives >= max_primitives {
            return Ok(self.finish(now, Effect::Explain, Reason::BudgetExhausted));
        }
        if let Some((reason, retry)) = refusal(&action, &facts, approved.as_ref()) {
            return Ok(self.refuse(now, reason, retry));
        }
        if let (ActionKind::Scroll, Some(direction), Some(scroll)) =
            (action.kind, action.direction, facts.scroll)
            && verify::at_boundary(&scroll, direction)
        {
            return Ok(self.finish(now, Effect::Complete, Reason::Boundary));
        }
        task.primitives += 1;
        task.pending = Pending::Perform {
            action: action.clone(),
            before: facts,
        };
        self.in_flight = Some(action.action_id);
        self.set_state(State::Executing);
        let mut d = self.decision(Effect::Perform, Reason::None);
        describe_action(&mut d, &action);
        Ok(d)
    }

    /// Reports what happened to an authorized primitive. Never pre-empted by
    /// a deadline and accepted without a session: only the outstanding
    /// action's report releases new work, any other ID is stale and inert.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn report_dispatch(
        &mut self,
        action_id: u64,
        outcome: DispatchOutcome,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        let verification_ns = self.config.verification_timeout_ns;
        let requery_ns = self.config.verification_requery_ns;
        // Only the outstanding action's report releases new work. Any other
        // ID (a duplicate, an unknown or a stale one) changes nothing. The
        // report is processed even when its task, mode, provider or session
        // has gone since: deadlines never pre-empt it.
        let was_in_flight = action_id != 0 && self.in_flight == Some(action_id);
        if was_in_flight {
            self.in_flight = None;
        }
        // A late report for a task (or session) that already ended releases
        // new work and says whether the effect may have happened.
        let late = |s: &Self| {
            let mut d = s.stale();
            if was_in_flight && outcome == DispatchOutcome::Submitted {
                d.flags |= flags::UNCERTAIN_EFFECT;
            }
            d
        };
        let Some(active) = self.active.as_mut() else {
            return Ok(late(self));
        };
        // A result for work that was interrupted only updates resumability.
        if let Some(interruption) = active.interruption.as_mut()
            && interruption.outstanding_action == Some(action_id)
        {
            interruption.outstanding_action = None;
            interruption.uncertain |= outcome == DispatchOutcome::Submitted;
            let bits = interruption.flags();
            let mut d = self.decision(Effect::None, Reason::Interrupted);
            d.flags = bits;
            return Ok(d);
        }
        let Some(task) = active.task.as_mut() else {
            return Ok(late(self));
        };
        let (action, before) = match std::mem::replace(&mut task.pending, Pending::None) {
            Pending::Perform { action, before } if action.action_id == action_id => {
                (action, before)
            }
            other => {
                task.pending = other;
                return Ok(late(self));
            }
        };
        if outcome == DispatchOutcome::NotPerformed {
            return Ok(self.finish(now, Effect::Explain, Reason::NativeFailed));
        }
        task.uncertain = true;
        // Nothing observable can confirm this effect: stop now, truthfully
        // unverified and uncertain, rather than wait for evidence that cannot
        // exist. The task ends, so the step is neither replayed nor followed.
        if !action.kind.has_observable_effect() {
            return Ok(self.finish(now, Effect::Complete, Reason::Unverified));
        }
        let deadline = now.saturating_add(verification_ns);
        let requery_at = now.saturating_add(requery_ns).min(deadline);
        task.pending = Pending::Verify {
            action: action.clone(),
            before,
            deadline,
            requery_at,
        };
        self.set_state(State::Verifying);
        let mut d = self.decision(Effect::Verify, Reason::None);
        describe_action(&mut d, &action);
        Ok(d)
    }

    /// Fresh evidence after dispatch. Evidence must be newer than the facts
    /// read before dispatch. Inconclusive evidence waits for the next re-query.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call, or
    /// for invalid evidence, which also ends the task.
    pub fn submit_evidence(
        &mut self,
        action_id: u64,
        generation: u64,
        facts: &Facts,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let current = self.generation;
        let Some(task) = self.task_mut() else {
            return Ok(self.stale());
        };
        let (action, before) = match &task.pending {
            Pending::Verify { action, before, .. }
                if action.action_id == action_id && generation == current =>
            {
                (action.clone(), before.clone())
            }
            _ => return Ok(self.stale()),
        };
        if facts.validate().is_err() {
            return Err(self.abort(now, "invalid evidence"));
        }
        if facts.element_id != action.element_id
            || facts.observation_sequence <= before.observation_sequence
        {
            return Ok(self.stale());
        }
        match verify::check(
            action.kind,
            action.direction,
            action.text.as_deref(),
            action.element_id,
            &before,
            facts,
        ) {
            Check::Verified => {
                let mut decision = self.step_done(now, &action);
                decision.flags |= flags::STEP_VERIFIED;
                Ok(decision)
            }
            Check::Boundary => Ok(self.finish(now, Effect::Complete, Reason::Boundary)),
            Check::Failed(Failure::UnexpectedFocus) => {
                Ok(self.finish(now, Effect::Complete, Reason::FocusChanged))
            }
            Check::Failed(Failure::Mismatch) => {
                Ok(self.finish(now, Effect::Complete, Reason::VerificationFailed))
            }
            Check::Pending => Ok(self.decision(Effect::None, Reason::None)),
        }
    }
}
