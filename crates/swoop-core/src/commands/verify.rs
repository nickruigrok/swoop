//! Element facts and post-action verification.
//!
//! Adapters translate native evidence into [`Facts`]: identity, geometry,
//! focus, state flags and, where readable, field value, selection, scroll
//! position and menu state. They never declare success; [`check`] does.
//! A successful OS return code alone never establishes completion.

use std::fmt;

use super::elements::{Actions, Rect, Role};
use super::grammar::Direction;
use super::policy::ActionKind;

/// Largest field value an adapter may report. Longer values are reported as unreadable.
pub const MAX_VALUE_BYTES: usize = 65_536;

/// A text selection in UTF-8 bytes of the field value.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextRange {
    pub start: u32,
    pub length: u32,
}

/// Scroll state of a scroll area.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ScrollFacts {
    /// Vertical offset in points, increasing downwards. Any adapter-defined
    /// unit works if it is monotonic within one scroll area.
    pub position: f64,
    pub at_start: bool,
    pub at_end: bool,
}

/// A fresh re-read of one element and its window. `Debug` omits the value.
#[derive(Clone, PartialEq)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "independent facts, each read separately from the platform"
)]
pub struct Facts {
    pub element_id: u64,
    /// Adapter observation sequence when read. Evidence must be newer than the
    /// facts read before dispatch.
    pub observation_sequence: u64,
    pub geometry_revision: u64,
    pub focused_element_id: Option<u64>,
    pub role: Role,
    pub actions: Actions,
    pub enabled: bool,
    pub visible: bool,
    pub secure: bool,
    /// A dialog or sheet obstructs the target.
    pub blocked: bool,
    pub bounds: Rect,
    /// Field value, only when readable and needed. Never for secure fields.
    pub value: Option<String>,
    /// Selection within `value`, when readable.
    pub selection: Option<TextRange>,
    pub scroll: Option<ScrollFacts>,
    /// Menu open state, when readable.
    pub menu_open: Option<bool>,
    /// The element's approved label no longer matches the label in the
    /// snapshot the action was planned (and shown for approval) from.
    pub label_changed: bool,
}

impl fmt::Debug for Facts {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Facts")
            .field("element_id", &self.element_id)
            .field("observation_sequence", &self.observation_sequence)
            .field("geometry_revision", &self.geometry_revision)
            .field("focused_element_id", &self.focused_element_id)
            .field("role", &self.role)
            .field("enabled", &self.enabled)
            .field("visible", &self.visible)
            .field("secure", &self.secure)
            .field("blocked", &self.blocked)
            .field("value_len", &self.value.as_ref().map(String::len))
            .field("selection", &self.selection)
            .field("scroll", &self.scroll)
            .field("menu_open", &self.menu_open)
            .field("label_changed", &self.label_changed)
            .finish_non_exhaustive()
    }
}

/// Why facts were rejected.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FactsError {
    ZeroId,
    InvalidBounds,
    ValueTooLong,
    /// A secure field's value was supplied. Adapters must never read it.
    SecureValue,
    InvalidSelection,
    NonFiniteScroll,
    /// A highlight-only role reported with an operation.
    UnsupportedActions,
}

impl Facts {
    /// Checks re-read facts before any decision depends on them.
    ///
    /// # Errors
    ///
    /// The first [`FactsError`] found: a zero ID, invalid bounds, selection or
    /// scroll values, an overlong value, any value for a secure field, or an
    /// operation on a highlight-only role.
    pub fn validate(&self) -> Result<(), FactsError> {
        if self.element_id == 0 || self.focused_element_id == Some(0) {
            return Err(FactsError::ZeroId);
        }
        if !self.bounds.is_valid() {
            return Err(FactsError::InvalidBounds);
        }
        if self.role.is_highlight_only() && self.actions != Actions::NONE {
            return Err(FactsError::UnsupportedActions);
        }
        if let Some(value) = &self.value {
            if self.secure {
                return Err(FactsError::SecureValue);
            }
            if value.len() > MAX_VALUE_BYTES {
                return Err(FactsError::ValueTooLong);
            }
        }
        if let Some(selection) = self.selection {
            if let Some(value) = &self.value {
                if splice_bounds(value, selection).is_none() {
                    return Err(FactsError::InvalidSelection);
                }
            } else if selection.start as usize > MAX_VALUE_BYTES
                || selection.length as usize > MAX_VALUE_BYTES
            {
                return Err(FactsError::InvalidSelection);
            }
        }
        if let Some(scroll) = self.scroll
            && !scroll.position.is_finite()
        {
            return Err(FactsError::NonFiniteScroll);
        }
        Ok(())
    }
}

fn splice_bounds(value: &str, selection: TextRange) -> Option<(usize, usize)> {
    let start = selection.start as usize;
    let end = start.checked_add(selection.length as usize)?;
    (end <= value.len() && value.is_char_boundary(start) && value.is_char_boundary(end))
        .then_some((start, end))
}

/// The value expected after inserting `text` over `selection` in `value`.
#[must_use]
pub fn expected_insertion(value: &str, selection: TextRange, text: &str) -> Option<String> {
    let (start, end) = splice_bounds(value, selection)?;
    let mut out = String::with_capacity(value.len() - (end - start) + text.len());
    out.push_str(&value[..start]);
    out.push_str(text);
    out.push_str(&value[end..]);
    Some(out)
}

/// Outcome of comparing evidence with the expected postcondition.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Check {
    Verified,
    /// A scroll area was already at its edge. Nothing changed.
    Boundary,
    /// No conclusive evidence yet. Re-query until the deadline, then report unverified.
    Pending,
    /// The evidence contradicts the expected outcome. Stop; never replay.
    Failed(Failure),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    /// Focus moved somewhere other than the target.
    UnexpectedFocus,
    /// The value or position changed, but not as expected.
    Mismatch,
}

/// Whether a scroll area is already at its edge for `direction`.
#[must_use]
pub fn at_boundary(scroll: &ScrollFacts, direction: Direction) -> bool {
    match direction {
        Direction::Up => scroll.at_start,
        Direction::Down => scroll.at_end,
    }
}

/// Compares fresh evidence against the facts read just before dispatch.
#[must_use]
pub fn check(
    kind: ActionKind,
    direction: Option<Direction>,
    text: Option<&str>,
    target: u64,
    before: &Facts,
    after: &Facts,
) -> Check {
    match kind {
        // Focus may update asynchronously (web views): unchanged focus waits
        // for a re-query. Only a move to another element fails.
        ActionKind::Focus => match after.focused_element_id {
            Some(id) if id == target => Check::Verified,
            None => Check::Pending,
            unchanged if unchanged == before.focused_element_id => Check::Pending,
            Some(_) => Check::Failed(Failure::UnexpectedFocus),
        },
        ActionKind::Scroll => {
            let (Some(pre), Some(post), Some(direction)) = (before.scroll, after.scroll, direction)
            else {
                return Check::Pending;
            };
            let delta = post.position - pre.position;
            let epsilon = f64::EPSILON * pre.position.abs().max(1.0) * 4.0;
            if delta.abs() <= epsilon {
                if at_boundary(&post, direction) {
                    Check::Boundary
                } else {
                    Check::Pending
                }
            } else if (delta > 0.0) == (direction == Direction::Down) {
                Check::Verified
            } else {
                Check::Failed(Failure::Mismatch)
            }
        }
        ActionKind::OpenMenu => match after.menu_open {
            Some(true) => Check::Verified,
            _ => Check::Pending,
        },
        // No fact proves what a press did (see `has_observable_effect`):
        // evidence never verifies it. The session stops before asking.
        ActionKind::Press => Check::Pending,
        ActionKind::InsertText => {
            let (Some(text), Some(pre), Some(selection), Some(post)) = (
                text,
                before.value.as_deref(),
                before.selection,
                after.value.as_deref(),
            ) else {
                return Check::Pending;
            };
            match expected_insertion(pre, selection, text) {
                Some(expected) if expected == post => Check::Verified,
                _ if post == pre => Check::Pending,
                _ => Check::Failed(Failure::Mismatch),
            }
        }
        ActionKind::ConfirmField => check_confirm(target, before, after),
    }
}

/// What submitting a field may prove. The effect of `AXConfirm` belongs to
/// the application, so only an observable response of the field itself
/// counts: its value changed (cleared or committed), focus left it for
/// another element, it was hidden, or a dialog or sheet now blocks it. A
/// successful return code, unchanged facts or unknown focus prove nothing:
/// the check waits and the task ends "couldn't verify" at the deadline. The
/// submission is never repeated either way.
fn check_confirm(target: u64, before: &Facts, after: &Facts) -> Check {
    let value_changed = matches!(
        (before.value.as_deref(), after.value.as_deref()),
        (Some(pre), Some(post)) if pre != post
    );
    let focus_left = matches!(after.focused_element_id, Some(id) if id != target)
        && before.focused_element_id == Some(target);
    let hidden = before.visible && !after.visible;
    let blocked = !before.blocked && after.blocked;
    if value_changed || focus_left || hidden || blocked {
        Check::Verified
    } else {
        Check::Pending
    }
}
