//! `confirmField`: submitting the focused, non-secure single-line field
//! through the confirm operation it exposes, proposed by a model only.
//!
//! Synthetic elements and injected time only. A decision with
//! `Effect::Perform` is the only thing that would reach native input, so the
//! harness counts those to prove "no dispatch" and "exactly once".
#![cfg(test)]

use swoop_core::capabilities::{Capabilities, CapabilityStatus};
use swoop_core::commands::elements::{Actions, Element, Rect, Role, Snapshot};
use swoop_core::commands::policy::{self, Source};
use swoop_core::commands::proposal::{self, ProposalContext, field, kind};
use swoop_core::commands::verify::{self, Check};
use swoop_core::commands::{
    ActionKind, CommandConfig, CommandSession, Consent, Decision, DispatchOutcome, Effect, Facts,
    InputDestination, InputEvent, InputKind, Mode, ProposalError, ProposalInput, Provenance,
    Purpose, Reason, RemoteSelection, RequestSource, State, flags,
};

const MS: u64 = 1_000_000;
const S: u64 = 1_000_000_000;

/// A message field exposing `AXConfirm`.
const FIELD: u64 = 1;
/// A text field without a confirm operation.
const PLAIN: u64 = 2;
/// A multi-line area that (oddly) reports confirm: never submitted.
const AREA: u64 = 3;
const SEND: u64 = 4;
const OTHER_FIELD: u64 = 5;

const CONNECTION: u64 = 7;
const MODEL: u64 = 9;

fn confirmable() -> Actions {
    Actions::FOCUS
        .union(Actions::INSERT_TEXT)
        .union(Actions::CONFIRM)
}

fn element(id: u64, role: Role, actions: Actions, label: &str) -> Element {
    Element {
        id,
        parent_id: 0,
        role,
        actions,
        enabled: true,
        visible: true,
        secure: false,
        bounds: Rect::new(
            10.0,
            30.0 * f64::from(u32::try_from(id).unwrap()),
            200.0,
            24.0,
        ),
        label: Some(label.to_owned()),
    }
}

fn elements() -> Vec<Element> {
    vec![
        element(FIELD, Role::TextField, confirmable(), "Message"),
        element(
            PLAIN,
            Role::TextField,
            Actions::FOCUS.union(Actions::INSERT_TEXT),
            "Name",
        ),
        element(AREA, Role::TextArea, confirmable(), "Notes"),
        element(SEND, Role::Button, Actions::FOCUS, "Send"),
        element(OTHER_FIELD, Role::SearchField, confirmable(), "Search"),
    ]
}

fn find(id: u64) -> Element {
    elements().into_iter().find(|e| e.id == id).unwrap()
}

/// Facts for `id` with a readable value and keyboard focus on `focused`.
fn facts(id: u64, sequence: u64, focused: Option<u64>, value: Option<&str>) -> Facts {
    let e = find(id);
    Facts {
        element_id: id,
        label_changed: false,
        observation_sequence: sequence,
        geometry_revision: 1,
        focused_element_id: focused,
        role: e.role,
        actions: e.actions,
        enabled: true,
        visible: true,
        secure: false,
        blocked: false,
        bounds: e.bounds,
        value: value.map(str::to_owned),
        selection: None,
        scroll: None,
        menu_open: None,
    }
}

fn field_facts(sequence: u64, value: &str) -> Facts {
    facts(FIELD, sequence, Some(FIELD), Some(value))
}

struct Harness {
    s: CommandSession,
    now: u64,
    performs: u32,
}

impl Harness {
    fn new(mode: Mode) -> Self {
        let mut s = CommandSession::new(CommandConfig::default()).unwrap();
        s.set_capabilities(Capabilities::all(CapabilityStatus::Available), 0)
            .unwrap();
        s.start(1, 42, 0).unwrap();
        if mode == Mode::Act {
            assert_eq!(
                s.set_mode(Mode::Act, 0).unwrap().reason,
                Reason::ModeChanged
            );
        }
        s.set_remote(
            RemoteSelection {
                connection_id: CONNECTION,
                model_id: MODEL,
                available: true,
                supports_images: false,
            },
            0,
        )
        .unwrap();
        let d = s
            .set_consent(
                CONNECTION,
                MODEL,
                Consent {
                    text: true,
                    images: false,
                },
                0,
            )
            .unwrap();
        assert_eq!(d.reason, Reason::ConsentChanged);
        Self {
            s,
            now: 0,
            performs: 0,
        }
    }

    fn tick(&mut self) -> u64 {
        self.now += MS;
        self.now
    }

    fn track(&mut self, d: Decision) -> Decision {
        if d.effect == Effect::Perform {
            self.performs += 1;
        }
        d
    }

    /// Drives an open request to `Transmit` with focus on `focused`.
    fn transmit(&mut self, focused: Option<u64>) -> Decision {
        let now = self.tick();
        let d = self
            .s
            .submit_request("send my message", RequestSource::Typed, now)
            .unwrap();
        assert_eq!(d.effect, Effect::QueryElements, "{d:?}");
        let snapshot = Snapshot {
            request_id: d.request_id,
            generation: d.generation,
            observation_sequence: 10,
            geometry_revision: 1,
            focused_element_id: focused,
            complete: true,
            elements: elements(),
        };
        let now = self.tick();
        let d = self.s.submit_elements(snapshot, now).unwrap();
        assert_eq!(d.effect, Effect::PreparePayload, "{d:?}");
        let now = self.tick();
        let d = self
            .s
            .payload_ready(d.request_id, d.generation, 0xfeed, None, now)
            .unwrap();
        assert_eq!(d.effect, Effect::Transmit, "{d:?}");
        d
    }

    fn reference(&self, id: u64) -> u32 {
        u32::try_from(self.s.candidates().iter().position(|c| *c == id).unwrap()).unwrap() + 1
    }

    fn propose_confirm(&mut self, t: &Decision, id: u64) -> Decision {
        let input = ProposalInput {
            request_id: t.request_id,
            generation: t.generation,
            kind: kind::CONFIRM_FIELD,
            fields: field::ELEMENT,
            element_ref: self.reference(id),
            ..ProposalInput::default()
        };
        let now = self.tick();
        let d = self.s.submit_proposal(&input, "Sending it", now).unwrap();
        self.track(d)
    }

    fn submit_facts(&mut self, d: &Decision, f: Facts) -> Decision {
        assert_eq!(d.effect, Effect::ReadFacts, "{d:?}");
        let now = self.tick();
        let d = self
            .s
            .submit_facts(d.request_id, d.generation, f, now)
            .unwrap();
        self.track(d)
    }

    fn approve(&mut self, d: &Decision) -> Decision {
        assert_eq!(d.effect, Effect::RequestApproval, "{d:?}");
        let now = self.tick();
        let d = self.s.approve(d.approval_id, 0, now).unwrap();
        self.track(d)
    }

    fn authorize(&mut self, d: &Decision, f: Facts) -> Decision {
        assert_eq!(d.effect, Effect::PrepareDispatch, "{d:?}");
        let now = self.tick();
        let d = self
            .s
            .authorize_dispatch(d.action_id, d.generation, f, now)
            .unwrap();
        self.track(d)
    }

    fn report(&mut self, d: &Decision, outcome: DispatchOutcome) -> Decision {
        assert_eq!(d.effect, Effect::Perform, "{d:?}");
        let now = self.tick();
        self.s.report_dispatch(d.action_id, outcome, now).unwrap()
    }

    fn evidence(&mut self, d: &Decision, f: &Facts) -> Decision {
        let now = self.tick();
        let d = self
            .s
            .submit_evidence(d.action_id, d.generation, f, now)
            .unwrap();
        self.track(d)
    }

    /// Proposal, facts with `value` and approval: returns the `PrepareDispatch`.
    fn approved(&mut self, value: &str) -> Decision {
        let t = self.transmit(Some(FIELD));
        let d = self.propose_confirm(&t, FIELD);
        let approval = self.submit_facts(&d, field_facts(11, value));
        self.approve(&approval)
    }
}

// ----- Policy and ABI tags --------------------------------------------------------------

#[test]
fn tags_follow_the_reserved_numbering() {
    assert_eq!(ActionKind::ConfirmField as u32, 6);
    assert_eq!(Actions::CONFIRM.bits(), 32);
    assert_eq!(kind::CONFIRM_FIELD, 10);
    assert_eq!(Actions::from_bits(32), Some(Actions::CONFIRM));
    assert_eq!(Actions::from_bits(64), None);
}

#[test]
fn only_single_line_fields_that_expose_confirm_qualify() {
    let k = ActionKind::ConfirmField;
    assert_eq!(k.required_action(), Actions::CONFIRM);
    assert!(k.supported_by(Role::TextField, Actions::CONFIRM));
    assert!(k.supported_by(Role::SearchField, Actions::CONFIRM));
    assert!(!k.supported_by(Role::TextArea, Actions::CONFIRM));
    assert!(!k.supported_by(Role::Button, Actions::CONFIRM));
    assert!(!k.supported_by(Role::Other, Actions::CONFIRM));
    assert!(!k.supported_by(Role::TextField, Actions::FOCUS.union(Actions::INSERT_TEXT)));
    let mut secure = find(FIELD);
    secure.secure = true;
    assert!(!k.eligible_target(&secure));
    let mut disabled = find(FIELD);
    disabled.enabled = false;
    assert!(!k.eligible_target(&disabled));
    assert!(k.eligible_target(&find(FIELD)));
}

#[test]
fn submitting_always_needs_approval_whatever_proposed_it() {
    assert!(policy::requires_approval(
        ActionKind::ConfirmField,
        Source::Local
    ));
    assert!(policy::requires_approval(
        ActionKind::ConfirmField,
        Source::Model
    ));
}

// ----- Proposal validation --------------------------------------------------------------

fn validate(
    input: ProposalInput,
    focused: Option<u64>,
    purpose: Purpose,
) -> Result<swoop_core::commands::Proposal, ProposalError> {
    let snapshot = Snapshot {
        request_id: 1,
        generation: 1,
        observation_sequence: 1,
        geometry_revision: 1,
        focused_element_id: focused,
        complete: true,
        elements: elements(),
    };
    let supplied = [FIELD, PLAIN, AREA, SEND, OTHER_FIELD];
    let context = ProposalContext {
        purpose,
        supplied: &supplied,
        snapshot: Some(&snapshot),
        image: None,
        request: "send my message",
    };
    proposal::validate(&input, "", &context)
}

fn confirm_input(element_ref: u32) -> ProposalInput {
    ProposalInput {
        kind: kind::CONFIRM_FIELD,
        fields: field::ELEMENT,
        element_ref,
        ..ProposalInput::default()
    }
}

#[test]
fn proposals_name_only_the_focused_confirmable_field() {
    let ok = validate(confirm_input(1), Some(FIELD), Purpose::Open).unwrap();
    assert_eq!(
        ok,
        swoop_core::commands::Proposal::Act {
            kind: ActionKind::ConfirmField,
            element_id: FIELD,
            direction: None,
            text: None,
        }
    );
    // Focus elsewhere or unknown: never moved there to submit.
    for focused in [None, Some(SEND), Some(OTHER_FIELD)] {
        assert_eq!(
            validate(confirm_input(1), focused, Purpose::Open),
            Err(ProposalError::IneligibleElement),
            "{focused:?}"
        );
    }
    // No confirm operation, a text area, a button.
    for (reference, focused) in [(2, PLAIN), (3, AREA), (4, SEND)] {
        assert_eq!(
            validate(confirm_input(reference), Some(focused), Purpose::Open),
            Err(ProposalError::IneligibleElement)
        );
    }
    assert_eq!(
        validate(confirm_input(9), Some(FIELD), Purpose::Open),
        Err(ProposalError::UnknownElement)
    );
    // Element only: text, direction or a rectangle are malformed.
    for extra in [
        ProposalInput {
            fields: field::ELEMENT | field::TEXT,
            text_length: 4,
            ..confirm_input(1)
        },
        ProposalInput {
            fields: field::ELEMENT | field::DIRECTION,
            direction: 1,
            ..confirm_input(1)
        },
        ProposalInput {
            fields: 0,
            element_ref: 0,
            ..confirm_input(1)
        },
        ProposalInput {
            text_offset: 1,
            ..confirm_input(1)
        },
    ] {
        assert_eq!(
            validate(extra, Some(FIELD), Purpose::Open),
            Err(ProposalError::FieldCombination)
        );
    }
    assert_eq!(
        validate(confirm_input(1), Some(FIELD), Purpose::VisualGuide),
        Err(ProposalError::KindNotAllowed)
    );
}

#[test]
fn secure_fields_are_never_described_or_submitted() {
    let mut secure = find(FIELD);
    secure.secure = true;
    let snapshot = Snapshot {
        request_id: 1,
        generation: 1,
        observation_sequence: 1,
        geometry_revision: 1,
        focused_element_id: Some(FIELD),
        complete: true,
        elements: vec![secure],
    };
    let context = ProposalContext {
        purpose: Purpose::Open,
        supplied: &[FIELD],
        snapshot: Some(&snapshot),
        image: None,
        request: "send",
    };
    assert_eq!(
        proposal::validate(&confirm_input(1), "", &context),
        Err(ProposalError::IneligibleElement)
    );
}

// ----- End to end -----------------------------------------------------------------------

#[test]
fn approval_shows_the_exact_contents_and_a_response_verifies_once() {
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    assert_eq!(
        (d.effect, d.action, d.element_id),
        (Effect::ReadFacts, Some(ActionKind::ConfirmField), FIELD)
    );
    assert_ne!(d.flags & flags::MODEL_PROPOSED, 0);

    let approval = h.submit_facts(&d, field_facts(11, "See you at 6"));
    assert_eq!(
        (approval.effect, approval.reason, approval.action),
        (
            Effect::RequestApproval,
            Reason::ApprovalRequired,
            Some(ActionKind::ConfirmField)
        )
    );
    // The prompt carries exactly what would be submitted, for the approval only.
    assert_eq!(approval.text_length, 12);
    assert_eq!(h.s.text_for(approval.approval_id), Some("See you at 6"));
    assert_eq!(h.s.text_for(approval.action_id), None);

    let d = h.approve(&approval);
    assert_eq!(d.text_length, 0);
    assert_eq!(h.s.text_for(d.action_id), None);
    let perform = h.authorize(&d, field_facts(12, "See you at 6"));
    assert_eq!(
        (perform.effect, perform.action),
        (Effect::Perform, Some(ActionKind::ConfirmField))
    );
    let v = h.report(&perform, DispatchOutcome::Submitted);
    assert_eq!((v.effect, v.state), (Effect::Verify, State::Verifying));

    // Unchanged facts prove nothing: keep waiting, never resubmit.
    let d = h.evidence(&v, &field_facts(13, "See you at 6"));
    assert_eq!((d.effect, d.reason), (Effect::None, Reason::None));
    // The field cleared: the application took the submission.
    let d = h.evidence(&v, &field_facts(14, ""));
    assert_eq!(
        (d.effect, d.reason, d.state),
        (Effect::Complete, Reason::Verified, State::Ready)
    );
    assert_eq!(d.flags & flags::UNCERTAIN_EFFECT, 0);
    assert_eq!(h.performs, 1);
}

#[test]
fn a_verified_submission_ends_the_task_without_another_model_round() {
    let mut h = Harness::new(Mode::Act);
    let d = h.approved("hello");
    let perform = h.authorize(&d, field_facts(12, "hello"));
    let v = h.report(&perform, DispatchOutcome::Submitted);
    // Focus moved on to another element after the submission.
    let d = h.evidence(&v, &facts(FIELD, 13, Some(SEND), Some("hello")));
    assert_eq!((d.effect, d.reason), (Effect::Complete, Reason::Verified));
    assert_ne!(d.effect, Effect::QueryElements);
    // Nothing further is pending: a late duplicate of the evidence is stale.
    let late = h.evidence(&v, &field_facts(14, ""));
    assert_eq!(late.reason, Reason::StaleResultIgnored);
    assert_eq!(h.performs, 1);
}

#[test]
fn no_evidence_ends_unverified_and_never_repeats() {
    let mut h = Harness::new(Mode::Act);
    let d = h.approved("hello");
    let perform = h.authorize(&d, field_facts(12, "hello"));
    let v = h.report(&perform, DispatchOutcome::Submitted);
    let deadline = v.deadline_ns.unwrap();
    assert!(deadline > h.now);
    // Re-queries with nothing new keep waiting.
    let d = h.evidence(&v, &field_facts(13, "hello"));
    assert_eq!(d.effect, Effect::None);
    let d = h.evidence(&v, &facts(FIELD, 14, None, Some("hello")));
    assert_eq!(d.effect, Effect::None, "unknown focus is not evidence");
    let d = h.s.poll(h.now + 2 * S).unwrap();
    assert_eq!((d.effect, d.reason), (Effect::Complete, Reason::Unverified));
    assert_ne!(d.flags & flags::UNCERTAIN_EFFECT, 0);
    assert_eq!(d.state, State::Ready);
    assert_eq!(h.performs, 1);
}

#[test]
fn submission_requires_displayable_contents() {
    for value in [
        "",
        "  ",
        "first\nsecond",
        "send \u{202e}now",
        &"a".repeat(4097),
    ] {
        let mut h = Harness::new(Mode::Act);
        let t = h.transmit(Some(FIELD));
        let d = h.propose_confirm(&t, FIELD);
        let d = h.submit_facts(&d, field_facts(11, value));
        assert_eq!(
            (d.effect, d.reason),
            (Effect::Explain, Reason::ValueUnreadable)
        );
    }
}

#[test]
fn refused_before_any_effect_without_a_readable_focused_field() {
    // Value unreadable: no approval is ever requested.
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    let d = h.submit_facts(&d, facts(FIELD, 11, Some(FIELD), None));
    assert_eq!(
        (d.effect, d.reason),
        (Effect::Explain, Reason::ValueUnreadable)
    );

    // Focus moved away before the approval.
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    let d = h.submit_facts(&d, facts(FIELD, 11, Some(SEND), Some("x")));
    assert_eq!(
        (d.effect, d.reason),
        (Effect::Explain, Reason::FocusChanged)
    );

    // The field became secure.
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    let d = h.submit_facts(
        &d,
        Facts {
            secure: true,
            ..facts(FIELD, 11, Some(FIELD), None)
        },
    );
    assert_eq!((d.effect, d.reason), (Effect::Explain, Reason::SecureField));

    // The field no longer exposes confirm.
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    let d = h.submit_facts(
        &d,
        Facts {
            actions: Actions::FOCUS.union(Actions::INSERT_TEXT),
            ..field_facts(11, "x")
        },
    );
    assert_eq!(
        (d.effect, d.reason),
        (Effect::Explain, Reason::ActionUnsupported)
    );

    // Proposed while focus was elsewhere: rejected outright.
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(SEND));
    let d = h.propose_confirm(&t, FIELD);
    assert_eq!(
        (d.effect, d.reason),
        (Effect::Explain, Reason::ProposalRejected)
    );
    assert_eq!(h.performs, 0);
}

#[test]
fn dispatch_re_read_must_match_what_was_approved() {
    let changes: [(Facts, Reason); 5] = [
        (field_facts(12, "hello!"), Reason::TargetChanged),
        (facts(FIELD, 12, Some(FIELD), None), Reason::ValueUnreadable),
        (
            facts(FIELD, 12, Some(SEND), Some("hello")),
            Reason::FocusChanged,
        ),
        (
            Facts {
                blocked: true,
                ..field_facts(12, "hello")
            },
            Reason::BlockedByDialog,
        ),
        // Not newer than the approval's observation.
        (field_facts(11, "hello"), Reason::TargetChanged),
    ];
    for (fresh, reason) in changes {
        let mut h = Harness::new(Mode::Act);
        let d = h.approved("hello");
        let d = h.authorize(&d, fresh);
        assert_eq!((d.effect, d.reason), (Effect::Explain, reason));
        assert_eq!(h.performs, 0, "{reason:?}");
        assert_eq!(d.state, State::Ready);
    }
}

#[test]
fn rejection_and_expiry_submit_nothing() {
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    let approval = h.submit_facts(&d, field_facts(11, "hello"));
    let now = h.tick();
    let d = h.s.reject(approval.approval_id, now).unwrap();
    assert_eq!(d.reason, Reason::ApprovalRejected);
    assert_eq!(h.s.text_for(approval.approval_id), None);

    let mut h = Harness::new(Mode::Act);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    let approval = h.submit_facts(&d, field_facts(11, "hello"));
    let d = h.s.poll(approval.deadline_ns.unwrap()).unwrap();
    assert_eq!(d.reason, Reason::ApprovalExpired);
    let d =
        h.s.approve(approval.approval_id, 0, h.now + 31 * S)
            .unwrap();
    assert_eq!(d.reason, Reason::StaleResultIgnored);
    assert_eq!(h.performs, 0);
}

#[test]
fn guide_only_points_at_the_field() {
    let mut h = Harness::new(Mode::Guide);
    let t = h.transmit(Some(FIELD));
    let d = h.propose_confirm(&t, FIELD);
    assert_eq!(
        (d.effect, d.reason, d.element_id),
        (Effect::Highlight, Reason::GuideOnly, FIELD)
    );
    assert_ne!(d.flags & flags::MODEL_PROPOSED, 0);
    assert_eq!(h.performs, 0);
}

#[test]
fn a_refused_native_call_ends_the_task() {
    let mut h = Harness::new(Mode::Act);
    let d = h.approved("hello");
    let perform = h.authorize(&d, field_facts(12, "hello"));
    let d = h.report(&perform, DispatchOutcome::NotPerformed);
    assert_eq!(
        (d.effect, d.reason),
        (Effect::Explain, Reason::NativeFailed)
    );
    assert_eq!(d.state, State::Ready);
    assert_eq!(h.performs, 1);
}

#[test]
fn takeover_while_verifying_cannot_resume_a_possible_submission() {
    let mut h = Harness::new(Mode::Act);
    let d = h.approved("hello");
    let perform = h.authorize(&d, field_facts(12, "hello"));
    h.report(&perform, DispatchOutcome::Submitted);
    let now = h.tick();
    let d =
        h.s.input(
            InputEvent {
                kind: InputKind::Key,
                destination: InputDestination::Target,
                provenance: Provenance::Physical,
            },
            now,
        )
        .unwrap();
    assert_eq!(d.effect, Effect::Interrupted);
    assert_ne!(d.flags & flags::UNCERTAIN_EFFECT, 0);
    assert_eq!(d.flags & flags::RESUMABLE, 0);
    let now = h.tick();
    let d = h.s.resume(now).unwrap();
    assert_eq!(d.reason, Reason::ResumeNotAllowed);
    assert_eq!(h.performs, 1);
}

// ----- Verification ---------------------------------------------------------------------

fn confirm_check(before: &Facts, after: &Facts) -> Check {
    verify::check(ActionKind::ConfirmField, None, None, FIELD, before, after)
}

#[test]
fn only_a_response_of_the_field_verifies() {
    let before = field_facts(1, "hi");
    assert_eq!(
        confirm_check(&before, &field_facts(2, "hi")),
        Check::Pending
    );
    assert_eq!(confirm_check(&before, &field_facts(2, "")), Check::Verified);
    assert_eq!(
        confirm_check(&before, &facts(FIELD, 2, Some(SEND), Some("hi"))),
        Check::Verified
    );
    assert_eq!(
        confirm_check(&before, &facts(FIELD, 2, None, Some("hi"))),
        Check::Pending
    );
    assert_eq!(
        confirm_check(&before, &facts(FIELD, 2, Some(FIELD), None)),
        Check::Pending,
        "an unreadable value is not a change"
    );
    assert_eq!(
        confirm_check(
            &before,
            &Facts {
                visible: false,
                ..field_facts(2, "hi")
            }
        ),
        Check::Verified
    );
    assert_eq!(
        confirm_check(
            &before,
            &Facts {
                blocked: true,
                ..field_facts(2, "hi")
            }
        ),
        Check::Verified
    );
}
