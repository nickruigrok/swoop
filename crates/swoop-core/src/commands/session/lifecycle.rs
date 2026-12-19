//! Session lifecycle: starting and stopping, capabilities, mode and geometry.

use crate::capabilities::{Capabilities, Capability};
use crate::commands::grammar::IntentKind;
use crate::commands::policy::{Consent, Mode};
use crate::commands::{CommandError, Decision, Effect, Reason, State, cleanup, flags, policy};

use super::{Active, CommandSession, Pending, after_expiry};

impl CommandSession {
    /// Starts a fresh Guide session for a selected target. An existing
    /// session ends first (changing target never carries work over).
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] for a zero session or target ID, or if
    /// `now` precedes an earlier call.
    pub fn start(
        &mut self,
        session_id: u64,
        target_id: u64,
        now: u64,
    ) -> Result<Decision, CommandError> {
        if session_id == 0 || target_id == 0 {
            return Err(CommandError::InvalidArgument(
                "session and target IDs must be non-zero",
            ));
        }
        self.tick(now)?;
        let had_session = self.active.is_some();
        // An outstanding `Perform` survives the restart (`in_flight`): the new
        // session's requests wait for its report, which still says whether
        // it took effect.
        let uncertain = if had_session {
            self.end_session(Reason::TargetLost).flags & flags::UNCERTAIN_EFFECT
        } else {
            0
        };
        if !self
            .capabilities
            .get(Capability::TargetSelection)
            .is_available()
        {
            let mut d = self.decision(Effect::Explain, Reason::MissingCapability);
            d.capability = Some(Capability::TargetSelection);
            d.cleanup = if had_session { cleanup::ALL } else { 0 };
            d.flags |= uncertain;
            return Ok(d);
        }
        self.generation += 1;
        self.candidates.clear();
        self.active = Some(Active {
            session_id,
            target_id,
            mode: Mode::Guide,
            state: State::Ready,
            consent: Consent::default(),
            geometry_revision: 0,
            idle_since: now,
            voice: None,
            last_intent: IntentKind::None,
            task: None,
            interruption: None,
        });
        let mut d = self.decision(Effect::None, Reason::SessionStarted);
        d.cleanup = if had_session { cleanup::ALL } else { 0 };
        d.flags |= uncertain;
        Ok(d)
    }

    /// Stop from any state. Never fails, even with an out-of-order clock.
    pub fn stop(&mut self, now: u64) -> Decision {
        self.last_now_ns = self.last_now_ns.max(now);
        self.end_session(Reason::Stopped)
    }

    /// Replaces the capability snapshot and applies loss rules.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn set_capabilities(
        &mut self,
        capabilities: Capabilities,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        self.capabilities = capabilities;
        // A deadline reached at this instant applies first: an idle session
        // ends, and nothing below revives it.
        let expired = self.expire(now);
        if self.active.is_none() {
            return Ok(expired.unwrap_or_else(|| self.decision(Effect::None, Reason::None)));
        }
        let d = self.apply_capabilities(now);
        Ok(after_expiry(expired, d))
    }

    /// Applies the loss rules for the stored capabilities to the active session.
    fn apply_capabilities(&mut self, now: u64) -> Decision {
        let capabilities = self.capabilities;
        let Some(active) = self.active.as_mut() else {
            return self.decision(Effect::None, Reason::None);
        };
        if !capabilities.get(Capability::TargetSelection).is_available() {
            return self.end_session(Reason::TargetLost);
        }
        let (image_work, model_work, query_pending) = match &active.task {
            Some(task) => (
                task.image_sent || task.image_work(),
                task.model_driven(),
                matches!(task.pending, Pending::Query { .. }),
            ),
            None => (false, false, false),
        };
        if image_work && !capabilities.can_capture() {
            return self.end_session(Reason::CaptureRevoked);
        }
        let credential_lost = !capabilities
            .get(Capability::CredentialStorage)
            .is_available();
        if credential_lost {
            active.consent = Consent::default();
        }
        // Mode follows the capabilities whatever else this update ends.
        let act_lost = match active.mode {
            Mode::Act => policy::missing_act_capability(&capabilities),
            Mode::Guide => None,
        };
        let busy = matches!(
            active.state,
            State::Resolving | State::AwaitingApproval | State::Executing | State::Verifying
        );
        let listening = active.state == State::Listening;
        let listening_lost = listening
            && !capabilities
                .get(Capability::LocalTranscription)
                .is_available();
        if act_lost.is_some() {
            active.mode = Mode::Guide;
            self.generation += 1;
        }
        // Model work (remote requests and every step planned from a
        // proposal) ends because the credentials, and with them consent,
        // went; the reason and the capability say so together. A
        // simultaneous Act loss shows as the decision's mode (Guide).
        if credential_lost && model_work {
            // The credential loss owns the reason, but a simultaneous loss
            // of transcription or Act must still end the spoken draft.
            let stop_audio = listening_lost || (listening && act_lost.is_some());
            if stop_audio {
                self.stop_listening(now, Reason::CapabilityLost);
            }
            let mut d = self.cancel_model_work(
                now,
                Reason::RemoteUnavailable,
                Some(Capability::CredentialStorage),
            );
            if stop_audio {
                d.cleanup |= cleanup::CANCEL_AUDIO;
            }
            return d;
        }
        if let Some(missing) = act_lost {
            // A draft dictated in Act is discarded with the mode it was
            // spoken for, even while transcription itself still works.
            let mut d = if busy {
                self.interrupt(now)
            } else if listening {
                self.stop_listening(now, Reason::CapabilityLost)
            } else {
                self.decision(Effect::Explain, Reason::CapabilityLost)
            };
            d.reason = Reason::CapabilityLost;
            d.capability = Some(missing);
            return d;
        }
        if listening_lost {
            let mut d = self.stop_listening(now, Reason::CapabilityLost);
            d.capability = Some(Capability::LocalTranscription);
            return d;
        }
        if query_pending && !capabilities.get(Capability::SemanticAccess).is_available() {
            let mut d = self.finish(now, Effect::Explain, Reason::MissingCapability);
            d.capability = Some(Capability::SemanticAccess);
            return d;
        }
        self.decision(Effect::None, Reason::None)
    }

    /// Switches Guide/Act. Act needs every capability in
    /// [`policy::ACT_CAPABILITIES`]. Any change cancels active work and
    /// invalidates approvals. Deadlines reached by `now` apply first, so an
    /// expired idle session ends instead of switching.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidState`] without an active session, and
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn set_mode(&mut self, mode: Mode, now: u64) -> Result<Decision, CommandError> {
        self.tick(now)?;
        let expired = self.expire(now);
        if self.active.is_none()
            && let Some(d) = expired
        {
            return Ok(d);
        }
        let caps = self.capabilities;
        let active = self.active_mut()?;
        if mode == Mode::Act
            && let Some(missing) = policy::missing_act_capability(&caps)
        {
            let mut d = self.decision(Effect::Explain, Reason::ActUnavailable);
            d.capability = Some(missing);
            return Ok(after_expiry(expired, d));
        }
        if active.mode == mode {
            return Ok(after_expiry(
                expired,
                self.decision(Effect::None, Reason::None),
            ));
        }
        let was_listening = active.state == State::Listening;
        active.mode = mode;
        // A `Perform` cancelled here stays `in_flight` until reported.
        let uncertain = active.drop_work();
        active.state = State::Ready;
        active.idle_since = now;
        active.voice = None;
        self.generation += 1;
        let mut d = self.decision(Effect::None, Reason::ModeChanged);
        d.cleanup = cleanup::TASK
            | if was_listening {
                cleanup::CANCEL_AUDIO
            } else {
                0
            };
        if uncertain {
            d.flags |= flags::UNCERTAIN_EFFECT;
        }
        Ok(after_expiry(expired, d))
    }

    /// Records the selected window's current geometry revision. Pending
    /// targets and approvals bound to an older revision are invalidated.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidState`] without an active session, and
    /// [`CommandError::InvalidArgument`] if the revision or `now` moves backwards.
    pub fn update_geometry(
        &mut self,
        geometry_revision: u64,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let active = self.active_mut()?;
        if geometry_revision < active.geometry_revision {
            return Err(CommandError::InvalidArgument(
                "geometry revision moved backwards",
            ));
        }
        if geometry_revision == active.geometry_revision {
            return Ok(self.decision(Effect::None, Reason::None));
        }
        active.geometry_revision = geometry_revision;
        let Some(task) = active.task.as_mut() else {
            return Ok(self.decision(Effect::None, Reason::None));
        };
        // An authorized primitive may not have reached the OS yet. Invalidate
        // the generation so the dispatcher's cancellation check refuses it,
        // and hold resume until its dispatch result is known.
        if matches!(&task.pending, Pending::Perform { action, .. } if action.geometry_revision < geometry_revision)
        {
            let mut d = self.interrupt(now);
            d.reason = Reason::TargetChanged;
            return Ok(d);
        }
        let stale_action = match &task.pending {
            Pending::Facts { action, .. }
            | Pending::ActionApproval { action, .. }
            | Pending::Dispatch { action, .. } => action.geometry_revision < geometry_revision,
            _ => false,
        };
        if stale_action {
            task.unpause(now);
            return Ok(self.re_resolve(now));
        }
        // Remote work describes the old geometry: the element list, its
        // bounds and any image. Whatever the model answers would be planned
        // against it, so the payload (text-only too), its approval and any
        // request in flight are discarded.
        if task.pending.is_remote() {
            return Ok(self.finish(now, Effect::Explain, Reason::TargetChanged));
        }
        Ok(self.decision(Effect::None, Reason::None))
    }
}
