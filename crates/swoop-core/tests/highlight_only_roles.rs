//! Highlight-only roles (check box, radio button, link, tab, switch): a
//! text-only model request may point at them in Guide, and nothing, in Guide
//! or Act, local or model-proposed, can focus, press or otherwise act on them.
//!
//! Synthetic elements and injected time only. A decision with
//! `Effect::Perform` is the only thing that would reach native input, so the
//! harness counts those to prove "no dispatch".
#![cfg(test)]

use swoop_core::capabilities::{Capabilities, CapabilityStatus};
use swoop_core::commands::elements::{Actions, Element, Rect, Role, Snapshot, SnapshotError};
use swoop_core::commands::proposal::{field, kind};
use swoop_core::commands::verify::FactsError;
use swoop_core::commands::{
    ActionKind, CommandConfig, CommandError, CommandSession, Consent, Decision, Effect, Facts,
    Mode, ProposalInput, Reason, RemoteSelection, RequestSource, State, flags,
};

const MS: u64 = 1_000_000;

const SEARCH: u64 = 1;
const SAVE: u64 = 2;
const REMEMBER: u64 = 3;
const DAILY: u64 = 4;
const PRIVACY: u64 = 5;
const GENERAL: u64 = 6;
const WIFI: u64 = 7;
const HIDDEN_CHECK: u64 = 8;
const DISABLED_TAB: u64 = 9;
const SECURE_CHECK: u64 = 10;

const CONNECTION: u64 = 7;
const MODEL: u64 = 9;

/// Every highlight-only role with the element that carries it.
const HIGHLIGHT_ONLY: [(u64, Role); 5] = [
    (REMEMBER, Role::CheckBox),
    (DAILY, Role::RadioButton),
    (PRIVACY, Role::Link),
    (GENERAL, Role::Tab),
    (WIFI, Role::Switch),
];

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
            160.0,
            22.0,
        ),
        label: (!label.is_empty()).then(|| label.to_owned()),
    }
}

fn elements() -> Vec<Element> {
    let mut hidden = element(HIDDEN_CHECK, Role::CheckBox, Actions::NONE, "Beta updates");
    hidden.visible = false;
    let mut disabled = element(DISABLED_TAB, Role::Tab, Actions::NONE, "Advanced");
    disabled.enabled = false;
    let mut secure = element(SECURE_CHECK, Role::CheckBox, Actions::NONE, "");
    secure.secure = true;
    vec![
        element(
            SEARCH,
            Role::SearchField,
            Actions::FOCUS.union(Actions::INSERT_TEXT),
            "Search",
        ),
        element(
            SAVE,
            Role::Button,
            Actions::FOCUS.union(Actions::PRESS),
            "Save",
        ),
        element(REMEMBER, Role::CheckBox, Actions::NONE, "Remember me"),
        element(DAILY, Role::RadioButton, Actions::NONE, "Daily"),
        element(PRIVACY, Role::Link, Actions::NONE, "Privacy policy"),
        element(GENERAL, Role::Tab, Actions::NONE, "General"),
        element(WIFI, Role::Switch, Actions::NONE, "Wi-Fi"),
        hidden,
        disabled,
        secure,
    ]
}

fn find(id: u64) -> Element {
    elements().into_iter().find(|e| e.id == id).unwrap()
}

fn facts(id: u64, sequence: u64) -> Facts {
    let e = find(id);
    Facts {
        element_id: id,
        observation_sequence: sequence,
        geometry_revision: 1,
        focused_element_id: None,
        role: e.role,
        actions: e.actions,
        enabled: e.enabled,
        visible: e.visible,
        secure: e.secure,
        blocked: false,
        bounds: e.bounds,
        value: None,
        selection: None,
        scroll: None,
        menu_open: None,
        label_changed: false,
    }
}

struct Harness {
    s: CommandSession,
    now: u64,
    performs: u32,
}

impl Harness {
    /// A session with text-only remote assistance: no image is ever allowed.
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

    fn request(&mut self, text: &str) -> Decision {
        let now = self.tick();
        let d = self
            .s
            .submit_request(text, RequestSource::Typed, now)
            .unwrap();
        assert_eq!(d.effect, Effect::QueryElements, "{d:?}");
        d
    }

    fn snapshot(d: &Decision, elements: Vec<Element>) -> Snapshot {
        Snapshot {
            request_id: d.request_id,
            generation: d.generation,
            observation_sequence: 10,
            geometry_revision: 1,
            focused_element_id: None,
            complete: true,
            elements,
        }
    }

    /// Drives an open request to `Transmit` without any image.
    fn transmit(&mut self, text: &str) -> Decision {
        let d = self.request(text);
        let now = self.tick();
        let d = self
            .s
            .submit_elements(Self::snapshot(&d, elements()), now)
            .unwrap();
        assert_eq!(d.effect, Effect::PreparePayload, "{d:?}");
        assert_eq!(d.flags & flags::INCLUDE_IMAGE, 0, "text only");
        let now = self.tick();
        let d = self
            .s
            .payload_ready(d.request_id, d.generation, 0xfeed, None, now)
            .unwrap();
        assert_eq!(d.effect, Effect::Transmit, "{d:?}");
        d
    }

    fn reference(&self, id: u64) -> Option<u32> {
        self.s
            .candidates()
            .iter()
            .position(|c| *c == id)
            .map(|i| u32::try_from(i).unwrap() + 1)
    }

    fn propose(&mut self, t: &Decision, kind: u32, fields: u32, id: u64) -> Decision {
        let input = ProposalInput {
            request_id: t.request_id,
            generation: t.generation,
            kind,
            fields,
            element_ref: self.reference(id).unwrap(),
            direction: if fields & field::DIRECTION != 0 { 2 } else { 0 },
            text_length: if fields & field::TEXT != 0 { 3 } else { 0 },
            ..ProposalInput::default()
        };
        let now = self.tick();
        let d = self.s.submit_proposal(&input, "", now).unwrap();
        self.track(d)
    }
}

#[test]
fn roles_are_new_abi_tags_and_highlight_only() {
    for (raw, role) in [
        (8, Role::CheckBox),
        (9, Role::RadioButton),
        (10, Role::Link),
        (11, Role::Tab),
        (12, Role::Switch),
    ] {
        assert_eq!(Role::from_raw(raw), Some(role));
        assert_eq!(role as u32, raw);
        assert!(role.is_highlight_only());
        assert!(!role.is_control(), "a local click never names it");
        assert!(!role.is_editable() && !role.is_single_line_field());
    }
    assert_eq!(Role::from_raw(13), None);
    assert_eq!(Role::from_raw(0), None);
    for raw in 1..=7 {
        assert!(!Role::from_raw(raw).unwrap().is_highlight_only());
    }
}

#[test]
fn no_primitive_is_supported_whatever_operations_are_claimed() {
    let every = Actions::from_bits(63).unwrap();
    for (_, role) in HIGHLIGHT_ONLY {
        for kind in [
            ActionKind::Focus,
            ActionKind::Scroll,
            ActionKind::OpenMenu,
            ActionKind::InsertText,
            ActionKind::Press,
            ActionKind::ConfirmField,
        ] {
            assert!(!kind.supported_by(role, every), "{kind:?} on {role:?}");
            let mut e = element(REMEMBER, role, every, "Remember me");
            assert!(!kind.eligible_target(&e), "{kind:?} on {role:?}");
            e.actions = Actions::NONE;
            assert!(!kind.eligible_target(&e), "{kind:?} on {role:?}");
        }
    }
    // Unchanged for the roles that can act.
    assert!(ActionKind::Focus.supported_by(Role::Other, Actions::FOCUS));
    assert!(ActionKind::Press.supported_by(Role::Button, Actions::PRESS));
}

#[test]
fn snapshots_and_facts_claiming_operations_are_rejected() {
    let base = Snapshot {
        request_id: 1,
        generation: 1,
        observation_sequence: 1,
        geometry_revision: 1,
        focused_element_id: None,
        complete: true,
        elements: elements(),
    };
    assert_eq!(base.validate(), Ok(()));
    for (id, _) in HIGHLIGHT_ONLY {
        for bits in [1, 2, 4, 8, 16, 32] {
            let mut s = base.clone();
            let index = s.elements.iter().position(|e| e.id == id).unwrap();
            s.elements[index].actions = Actions::from_bits(bits).unwrap();
            assert_eq!(s.validate(), Err(SnapshotError::UnsupportedActions));
        }
        assert_eq!(facts(id, 1).validate(), Ok(()));
        let claimed = Facts {
            actions: Actions::FOCUS,
            ..facts(id, 1)
        };
        assert_eq!(claimed.validate(), Err(FactsError::UnsupportedActions));
    }
}

#[test]
fn a_snapshot_with_an_operation_on_a_check_box_cancels_the_task() {
    let mut h = Harness::new(Mode::Guide);
    let d = h.request("where is remember me");
    let mut bad = elements();
    bad[2].actions = Actions::FOCUS;
    let now = h.tick();
    let error = h.s.submit_elements(Harness::snapshot(&d, bad), now);
    assert_eq!(
        error,
        Err(CommandError::InvalidArgument("invalid element snapshot"))
    );
    assert_eq!(h.s.state(), State::Ready);
    assert_eq!(h.s.candidates(), [0_u64; 0]);
}

#[test]
fn text_only_guide_highlights_each_new_role_from_a_model_proposal() {
    for (id, role) in HIGHLIGHT_ONLY {
        let mut h = Harness::new(Mode::Guide);
        let t = h.transmit("which option keeps me signed in");
        let supplied = h.s.candidates().to_vec();
        for (other, _) in HIGHLIGHT_ONLY {
            assert!(supplied.contains(&other), "{other} described to the model");
        }
        for never in [HIDDEN_CHECK, DISABLED_TAB, SECURE_CHECK] {
            assert!(
                !supplied.contains(&never),
                "ineligible {never} never described"
            );
        }
        let d = h.propose(&t, kind::HIGHLIGHT, field::ELEMENT, id);
        assert_eq!(
            (d.effect, d.reason, d.element_id),
            (Effect::Highlight, Reason::Located, id),
            "{role:?}"
        );
        assert_eq!(d.bounds, Some(find(id).bounds));
        assert_eq!(d.geometry_revision, 1);
        assert_ne!(d.flags & flags::MODEL_PROPOSED, 0);
        assert_eq!(d.flags & flags::IMAGE_PIXELS, 0);
        assert_eq!(d.action, None);
        assert_eq!(d.state, State::Ready);
        assert_eq!(h.performs, 0);
    }
}

#[test]
fn act_also_only_highlights_them() {
    let mut h = Harness::new(Mode::Act);
    let t = h.transmit("show me the privacy policy");
    let d = h.propose(&t, kind::HIGHLIGHT, field::ELEMENT, PRIVACY);
    assert_eq!(
        (d.effect, d.reason, d.element_id),
        (Effect::Highlight, Reason::Located, PRIVACY)
    );
    assert_eq!(d.mode, Mode::Act);
    assert_eq!(h.performs, 0);
}

#[test]
fn every_action_proposal_on_them_is_refused_in_guide_and_act() {
    let proposals = [
        (kind::FOCUS, field::ELEMENT),
        (kind::PRESS, field::ELEMENT),
        (kind::OPEN_MENU, field::ELEMENT),
        (kind::CONFIRM_FIELD, field::ELEMENT),
        (kind::SCROLL, field::ELEMENT | field::DIRECTION),
        (kind::INSERT_USER_TEXT, field::ELEMENT | field::TEXT),
    ];
    for mode in [Mode::Guide, Mode::Act] {
        for (id, role) in HIGHLIGHT_ONLY {
            for (kind, fields) in proposals {
                let mut h = Harness::new(mode);
                let t = h.transmit("tick the box");
                let d = h.propose(&t, kind, fields, id);
                // Never turned into a Guide highlight: the proposal is invalid.
                assert_eq!(
                    (d.effect, d.reason),
                    (Effect::Explain, Reason::ProposalRejected),
                    "{mode:?} {kind} on {role:?}"
                );
                assert_eq!(d.element_id, 0);
                assert_eq!(h.performs, 0);
            }
        }
    }
}

#[test]
fn a_model_proposal_cannot_reach_ineligible_or_secure_ones() {
    let mut h = Harness::new(Mode::Guide);
    let t = h.transmit("show the beta updates box");
    for never in [HIDDEN_CHECK, DISABLED_TAB, SECURE_CHECK] {
        assert_eq!(h.reference(never), None);
    }
    // Reference one past the supplied elements: unknown, so rejected.
    let input = ProposalInput {
        request_id: t.request_id,
        generation: t.generation,
        kind: kind::HIGHLIGHT,
        fields: field::ELEMENT,
        element_ref: u32::try_from(h.s.candidates().len()).unwrap() + 1,
        ..ProposalInput::default()
    };
    let now = h.tick();
    let d = h.s.submit_proposal(&input, "", now).unwrap();
    assert_eq!(
        (d.effect, d.reason),
        (Effect::Explain, Reason::ProposalRejected)
    );
    assert_eq!(h.performs, 0);
}

#[test]
fn local_click_still_names_only_buttons_and_menu_buttons() {
    // The local grammar is unchanged: "click Remember me" never resolves to
    // the check box, so it stays a refusal and nothing is highlighted.
    let mut h = Harness::new(Mode::Act);
    let d = h.request("click Remember me");
    let now = h.tick();
    let d =
        h.s.submit_elements(Harness::snapshot(&d, elements()), now)
            .unwrap();
    assert_ne!(d.effect, Effect::Highlight, "{d:?}");
    assert_eq!(d.element_id, 0);
    assert_eq!(h.performs, 0);
}
