//! The remote selection and the consent bound to it.

use crate::commands::policy::{Consent, Mode, RemoteSelection};
use crate::commands::{CommandError, Decision, Effect, Reason, State, cleanup, flags, policy};

use super::{CommandSession, Task, after_expiry};

impl CommandSession {
    /// Records the selected connection and model. Changing either clears
    /// consent; during a task it cancels the task and returns to Guide.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn set_remote(
        &mut self,
        selection: RemoteSelection,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        let changed = !self.remote.same_binding(&selection);
        self.remote = selection;
        // The selection is recorded whatever happens, but deadlines reached
        // by now apply first: an expired idle session ends, never resumes.
        let had_work = self
            .active
            .as_ref()
            .is_some_and(|a| a.task.is_some() || a.interruption.is_some());
        let expired = self.expire(now);
        let Some(active) = self.active.as_mut() else {
            return Ok(expired.unwrap_or_else(|| self.decision(Effect::None, Reason::None)));
        };
        if changed {
            active.consent = Consent::default();
            if had_work {
                active.mode = Mode::Guide;
                // A `Perform` cancelled here stays `in_flight` until reported.
                let uncertain = active.drop_work();
                if active.state != State::Listening {
                    active.state = State::Ready;
                    active.idle_since = now;
                }
                self.generation += 1;
                let mut d = self.decision(Effect::None, Reason::ProviderChanged);
                d.cleanup = cleanup::TASK;
                if uncertain {
                    d.flags |= flags::UNCERTAIN_EFFECT;
                }
                return Ok(after_expiry(expired, d));
            }
            let d = self.decision(Effect::None, Reason::ProviderChanged);
            return Ok(after_expiry(expired, d));
        }
        // Same connection and model, but its verified abilities may have
        // changed. Image consent never outlives image support.
        if !selection.supports_images {
            active.consent.images = false;
        }
        // Model work, not just a request in flight: a model-proposed primitive
        // awaiting facts, approval, dispatch or verification, or an
        // interrupted model task, ends with the provider it came from.
        let model_work = active.task.as_ref().is_some_and(Task::model_driven);
        let image_work = active.task.as_ref().is_some_and(Task::image_work);
        let image_sent = active.task.as_ref().is_some_and(|t| t.image_sent);
        if model_work && !policy::remote_ready(&self.capabilities, &selection, active.consent) {
            let d = self.cancel_model_work(now, Reason::RemoteUnavailable, None);
            return Ok(after_expiry(expired, d));
        }
        if image_work && let Some((reason, capability)) = self.image_refusal() {
            let mut d = self.finish(now, Effect::Explain, reason);
            d.capability = capability;
            return Ok(after_expiry(expired, d));
        }
        // A proposal made from an image does not outlive image support.
        if image_sent && !selection.supports_images {
            let d = self.cancel_model_work(now, Reason::ProviderChanged, None);
            return Ok(after_expiry(expired, d));
        }
        let d = self.decision(Effect::None, Reason::None);
        Ok(after_expiry(expired, d))
    }

    /// Grants or revokes consent for the current session, bound to the exact
    /// connection and model the user saw in the consent preview. Deadlines
    /// reached by `now` apply first, so an expired idle session ends instead
    /// of receiving consent.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] for image consent without text consent
    /// or if `now` precedes an earlier call, and [`CommandError::InvalidState`]
    /// without an active session.
    pub fn set_consent(
        &mut self,
        connection_id: u64,
        model_id: u64,
        consent: Consent,
        now: u64,
    ) -> Result<Decision, CommandError> {
        if consent.images && !consent.text {
            return Err(CommandError::InvalidArgument(
                "image consent requires text consent",
            ));
        }
        self.tick(now)?;
        let expired = self.expire(now);
        if self.active.is_none()
            && let Some(d) = expired
        {
            return Ok(d);
        }
        let remote = self.remote;
        let active = self.active_mut()?;
        if consent.text
            && (!remote.is_selected()
                || remote.connection_id != connection_id
                || remote.model_id != model_id)
        {
            let d = self.decision(Effect::Explain, Reason::ProviderChanged);
            return Ok(after_expiry(expired, d));
        }
        let granted = Consent {
            text: consent.text,
            images: consent.images && remote.supports_images,
        };
        let revoked =
            (active.consent.text && !granted.text) || (active.consent.images && !granted.images);
        active.consent = granted;
        // Revocation ends every model-driven task, wherever it is: a payload,
        // its approval or a request in flight, and equally a model-proposed
        // primitive awaiting facts, approval, dispatch or verification, or an
        // interrupted model task. Local-only tasks are unaffected.
        if revoked && active.task.as_ref().is_some_and(Task::model_driven) {
            let d = self.cancel_model_work(now, Reason::ConsentChanged, None);
            return Ok(after_expiry(expired, d));
        }
        let mut d = self.decision(Effect::None, Reason::ConsentChanged);
        if granted.images {
            d.flags |= flags::INCLUDE_IMAGE;
        }
        Ok(after_expiry(expired, d))
    }
}
