//! Pure planning policy: local intents to steps, and re-read facts to refusals.

use crate::commands::elements::{Resolution, Snapshot};
use crate::commands::grammar::Intent;
use crate::commands::policy::{ActionKind, Source};
use crate::commands::verify::Facts;
use crate::commands::{Effect, Reason, elements, verify};

use super::{ActionStep, BOUNDS_TOLERANCE, Planned, Step};

pub(super) fn choose_local(intent: &Intent, snapshot: &Snapshot, act: bool) -> Step {
    let highlight = |element_id, reason| Step::Highlight {
        element_id,
        reason,
        model: false,
        direction: None,
    };
    let highlight_toward = |element_id, reason, direction| Step::Highlight {
        element_id,
        reason,
        model: false,
        direction,
    };
    let local = |kind, element_id, direction, text| {
        Step::Act(ActionStep {
            kind,
            element_id,
            direction,
            text,
            source: Source::Local,
        })
    };
    // In Act, a target that cannot take the primitive is highlighted and explained.
    let act_or_explain = |kind: ActionKind, element_id: u64, direction, text| match snapshot
        .get(element_id)
    {
        Some(element) if kind.eligible_target(element) => local(kind, element_id, direction, text),
        _ => highlight_toward(element_id, Reason::ActionUnsupported, direction),
    };
    match intent {
        Intent::ShowSearchField => match elements::find_search_field(snapshot) {
            Resolution::Unique(id) => highlight(id, Reason::Located),
            // Guide only: a partial enumeration with exactly one usable
            // search field is pointed at without claiming it is the only one.
            // The highlight authorizes nothing; Act still asks.
            Resolution::Incomplete(ids)
                if !act
                    && ids.len() == 1
                    && snapshot.get(ids[0]).is_some_and(|e| {
                        e.is_eligible()
                            && e.bounds.is_valid()
                            && e.bounds.width > 0.0
                            && e.bounds.height > 0.0
                    }) =>
            {
                highlight(ids[0], Reason::IncompleteEnumeration)
            }
            other => Step::Resolved(other),
        },
        Intent::FocusSearch => match elements::find_search_field(snapshot) {
            Resolution::Unique(id) if act => act_or_explain(ActionKind::Focus, id, None, None),
            Resolution::Unique(id) => highlight(id, Reason::GuideOnly),
            other => Step::Resolved(other),
        },
        Intent::Scroll(direction) => match elements::find_scroll_area(snapshot) {
            Resolution::Unique(id) if act => {
                act_or_explain(ActionKind::Scroll, id, Some(*direction), None)
            }
            Resolution::Unique(id) => highlight_toward(id, Reason::GuideOnly, Some(*direction)),
            other => Step::Resolved(other),
        },
        Intent::Type(text) => match elements::focused_editable(snapshot) {
            Ok(id) if act => local(ActionKind::InsertText, id, None, Some(text.clone())),
            Ok(id) => highlight(id, Reason::GuideOnly),
            Err(elements::FocusError::Secure) => {
                Step::Finish(Effect::Explain, Reason::SecureField, None)
            }
            Err(elements::FocusError::Unavailable) => {
                Step::Finish(Effect::Explain, Reason::TargetUnavailable, None)
            }
            Err(elements::FocusError::NoEditableFocus) => {
                Step::Finish(Effect::Clarify, Reason::NoFocusedField, None)
            }
        },
        Intent::Click(label) => match elements::find_control_by_label(snapshot, label) {
            Resolution::Unique(id) if act => act_or_explain(ActionKind::OpenMenu, id, None, None),
            Resolution::Unique(id) => highlight(id, Reason::GuideOnly),
            other => Step::Resolved(other),
        },
        Intent::FindSettings => match elements::find_control_by_label(snapshot, "settings") {
            Resolution::Unique(id) => highlight(id, Reason::Located),
            Resolution::NotFound => Step::VisualFallback(Reason::NotFound, None),
            other => Step::Resolved(other),
        },
        Intent::FindSearchAndType(text) => match elements::find_search_field(snapshot) {
            Resolution::Unique(id) if !act => highlight(id, Reason::GuideOnly),
            Resolution::Unique(id) => match snapshot.get(id) {
                Some(field) if field.secure => {
                    Step::Finish(Effect::Explain, Reason::SecureField, None)
                }
                Some(field) if !ActionKind::InsertText.eligible_target(field) => {
                    highlight(id, Reason::ActionUnsupported)
                }
                _ if snapshot.focused_element_id == Some(id) => {
                    local(ActionKind::InsertText, id, None, Some(text.clone()))
                }
                _ => act_or_explain(ActionKind::Focus, id, None, None),
            },
            other => Step::Resolved(other),
        },
    }
}

/// Checks re-read facts against the planned action. Returns the refusal
/// reason and whether a fresh resolution may retry.
pub(super) fn refusal(
    action: &Planned,
    facts: &Facts,
    approved: Option<&Facts>,
) -> Option<(Reason, bool)> {
    // The dispatch re-read must be a new observation, never the approval's.
    if let Some(approved) = approved
        && facts.observation_sequence <= approved.observation_sequence
    {
        return Some((Reason::TargetChanged, false));
    }
    if facts.element_id != action.element_id
        || facts.geometry_revision != action.geometry_revision
        || facts.role != action.role
        || !facts.bounds.approx_eq(&action.bounds, BOUNDS_TOLERANCE)
    {
        return Some((Reason::TargetChanged, true));
    }
    // Relabeled since it was planned and shown: the user never saw this control.
    if facts.label_changed {
        return Some((Reason::TargetChanged, false));
    }
    if facts.blocked {
        return Some((Reason::BlockedByDialog, false));
    }
    if facts.secure {
        return Some((Reason::SecureField, false));
    }
    if !facts.enabled || !facts.visible {
        return Some((Reason::TargetUnavailable, false));
    }
    if !action.kind.supported_by(facts.role, facts.actions) {
        return Some((Reason::ActionUnsupported, false));
    }
    // Focus decided the target (the scroll area containing it, the field
    // typed into) or is about to be moved deliberately. Any other change
    // since resolution, programmatic or not, refuses: the user saw and, for
    // approvals, approved the action under this focus. The approved facts
    // were held to the same rule, so they agree with these too.
    if facts.focused_element_id != action.focus {
        return Some((Reason::FocusChanged, false));
    }
    if action.kind == ActionKind::InsertText {
        if facts.focused_element_id != Some(action.element_id) {
            return Some((Reason::FocusChanged, false));
        }
        // Without the value and a valid selection the result could never be
        // verified, so the insertion is neither approved nor dispatched.
        let expected = match (
            facts.value.as_deref(),
            facts.selection,
            action.text.as_deref(),
        ) {
            (Some(value), Some(selection), Some(text)) => {
                verify::expected_insertion(value, selection, text)
            }
            _ => None,
        };
        if expected.is_none_or(|v| v.len() > verify::MAX_VALUE_BYTES) {
            return Some((Reason::ValueUnreadable, false));
        }
        if let Some(approved) = approved
            && (approved.selection != facts.selection || approved.value != facts.value)
        {
            return Some((Reason::TargetChanged, false));
        }
    }
    if action.kind == ActionKind::ConfirmField {
        return confirm_refusal(action, facts, approved);
    }
    None
}

/// Submitting a field needs the field itself focused (never moved there for
/// the submission) and its value readable, so the approval can show exactly
/// what is submitted and the result can be checked. The dispatch re-read must
/// show the very value the user approved. None of these refusals retries.
fn confirm_refusal(
    action: &Planned,
    facts: &Facts,
    approved: Option<&Facts>,
) -> Option<(Reason, bool)> {
    if facts.focused_element_id != Some(action.element_id) {
        return Some((Reason::FocusChanged, false));
    }
    // A single-line approval must be able to display all the submitted
    // text without line breaks, directional overrides or truncation.
    if facts
        .value
        .as_deref()
        .is_none_or(|value| crate::commands::grammar::validate_literal(value).is_err())
    {
        return Some((Reason::ValueUnreadable, false));
    }
    if let Some(approved) = approved
        && approved.value != facts.value
    {
        return Some((Reason::TargetChanged, false));
    }
    None
}
