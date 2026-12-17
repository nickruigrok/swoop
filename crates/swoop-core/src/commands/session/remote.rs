//! Remote assistance: payloads, providers and model proposals.

use crate::capabilities::Capability;
use crate::commands::elements::Rect;
use crate::commands::policy::{Mode, Source};
use crate::commands::proposal::{
    HighlightTarget, ImageInfo, Proposal, ProposalContext, ProposalInput, Purpose,
};
use crate::commands::{
    CommandError, Decision, Effect, ProviderFailure, Reason, State, flags, proposal,
};
use crate::saturating_u32;

use super::{ActionStep, CommandSession, MAX_IMAGE_DIMENSION, Pending, Step, next_id, text_len};

impl CommandSession {
    /// The adapter built the payload requested by `PreparePayload`. `digest`
    /// identifies the exact bytes; the approved payload must be the one sent.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call, or
    /// for a zero digest or an unauthorized or malformed image, which also ends the task.
    pub fn payload_ready(
        &mut self,
        request_id: u64,
        generation: u64,
        digest: u64,
        image: Option<ImageInfo>,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let current = self.generation;
        let approval_ns = self.config.approval_timeout_ns;
        let image_refusal = self.image_refusal();
        let Some(active) = self.active.as_mut() else {
            return Ok(self.stale());
        };
        let geometry = active.geometry_revision;
        let Some(task) = active.task.as_mut() else {
            return Ok(self.stale());
        };
        let include_image = match task.pending {
            Pending::Payload {
                request_id: id,
                include_image,
            } if id == request_id && generation == current => include_image,
            _ => return Ok(self.stale()),
        };
        let purpose = task.purpose;
        if digest == 0 {
            return Err(self.abort(now, "payload digest must be non-zero"));
        }
        if let Some(image) = image {
            if !include_image {
                return Err(self.abort(now, "image not authorized for this request"));
            }
            if image.width == 0
                || image.height == 0
                || image.width > MAX_IMAGE_DIMENSION
                || image.height > MAX_IMAGE_DIMENSION
            {
                return Err(self.abort(now, "invalid image dimensions"));
            }
            if image.geometry_revision != geometry {
                return Ok(self.finish(now, Effect::Explain, Reason::TargetChanged));
            }
            if let Some((reason, capability)) = image_refusal {
                let mut d = self.finish(now, Effect::Explain, reason);
                d.capability = capability;
                return Ok(d);
            }
        } else if purpose == Purpose::VisualGuide {
            let mut d = self.finish(now, Effect::Explain, Reason::MissingCapability);
            d.capability = Some(Capability::VisualCapture);
            return Ok(d);
        }
        task.image = image;
        if image.is_none() {
            return Ok(self.transmit(request_id, now));
        }
        let approval_id = next_id(&mut self.last_id);
        task.pause(now);
        task.pending = Pending::PayloadApproval {
            approval_id,
            deadline: now.saturating_add(approval_ns),
            request_id,
            digest,
        };
        self.set_state(State::AwaitingApproval);
        let mut d = self.decision(Effect::RequestApproval, Reason::ApprovalRequired);
        d.approval_id = approval_id;
        d.request_id = request_id;
        d.flags = flags::APPROVAL_PAYLOAD | flags::INCLUDE_IMAGE;
        d.text_length = text_len(self.text_for(approval_id));
        d.candidate_count = saturating_u32(self.candidates.len());
        Ok(d)
    }

    /// The provider (scripted or remote) failed. No automatic retry.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn provider_failed(
        &mut self,
        request_id: u64,
        generation: u64,
        failure: ProviderFailure,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let current = self.generation;
        let matches = generation == current
            && self.task().is_some_and(|t| match t.pending {
                Pending::Payload { request_id: id, .. }
                | Pending::PayloadApproval { request_id: id, .. }
                | Pending::Provider { request_id: id, .. } => id == request_id,
                _ => false,
            });
        if !matches {
            return Ok(self.stale());
        }
        Ok(self.finish(now, Effect::Explain, failure.reason()))
    }

    /// Validates one untrusted proposal and applies the same policy as a
    /// local intent. `explanation` is display-only text from the model.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `now` precedes an earlier call.
    pub fn submit_proposal(
        &mut self,
        input: &ProposalInput,
        explanation: &str,
        now: u64,
    ) -> Result<Decision, CommandError> {
        self.tick(now)?;
        if let Some(d) = self.expire(now) {
            return Ok(d);
        }
        let current = self.generation;
        let model_refusal = self.model_refusal();
        let Some(active) = self.active.as_mut() else {
            return Ok(self.stale());
        };
        let geometry = active.geometry_revision;
        let mode = active.mode;
        let Some(task) = active.task.as_mut() else {
            return Ok(self.stale());
        };
        let matches = matches!(task.pending, Pending::Provider { request_id, .. } if request_id == input.request_id)
            && input.generation == current;
        if !matches {
            return Ok(self.stale());
        }
        // Each request is answered at most once.
        task.pending = Pending::None;
        // Defense in depth: revocation and provider loss already end the
        // request, so an answer is never planned without current authority.
        if let Some((reason, capability)) = model_refusal {
            return Ok(self.cancel_model_work(now, reason, capability));
        }
        // Defense in depth: `update_geometry` already ends remote work on a
        // change, so a proposal can never be planned against old bounds.
        if task
            .snapshot
            .as_ref()
            .is_some_and(|s| s.geometry_revision != geometry)
        {
            return Ok(self.finish(now, Effect::Explain, Reason::TargetChanged));
        }
        let context = ProposalContext {
            purpose: task.purpose,
            supplied: &task.supplied,
            snapshot: task.snapshot.as_ref(),
            image: task.image,
            request: &task.request,
        };
        let Ok(proposal) = proposal::validate(input, explanation, &context) else {
            return Ok(self.finish(now, Effect::Explain, Reason::ProposalRejected));
        };
        if task.last_proposal.as_ref() == Some(&proposal) && !task.progressed {
            return Ok(self.finish(now, Effect::Explain, Reason::ProposalRepeated));
        }
        task.last_proposal = Some(proposal.clone());
        task.progressed = false;
        let image_geometry = task.image.map(|i| i.geometry_revision);
        let step = match proposal {
            Proposal::Highlight(HighlightTarget::Element(element_id)) => Step::Highlight {
                element_id,
                reason: Reason::Located,
                model: true,
                direction: None,
            },
            Proposal::Highlight(HighlightTarget::ImagePixels {
                x,
                y,
                width,
                height,
            }) => {
                if image_geometry != Some(geometry) {
                    return Ok(self.finish(now, Effect::Explain, Reason::TargetChanged));
                }
                let bounds = Rect::new(
                    f64::from(x),
                    f64::from(y),
                    f64::from(width),
                    f64::from(height),
                );
                return Ok(self.highlight_image(now, bounds, geometry));
            }
            Proposal::Act {
                element_id,
                direction,
                ..
            } if mode == Mode::Guide => Step::Highlight {
                element_id,
                reason: Reason::GuideOnly,
                model: true,
                direction,
            },
            Proposal::Act {
                kind,
                element_id,
                direction,
                text,
            } => Step::Act(ActionStep {
                kind,
                element_id,
                direction,
                text,
                source: Source::Model,
            }),
            Proposal::Clarify => Step::Finish(Effect::Clarify, Reason::ModelClarify, None),
            Proposal::Done => Step::Finish(Effect::Complete, Reason::ModelDone, None),
            Proposal::Unsupported => Step::Finish(Effect::Explain, Reason::ModelUnsupported, None),
        };
        Ok(self.apply(step, now))
    }
}
