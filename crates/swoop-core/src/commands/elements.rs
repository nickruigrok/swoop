//! Scoped element snapshots and target matching.
//!
//! An adapter answers a [`super::Effect::QueryElements`] request with one
//! [`Snapshot`] of the selected window: opaque session-scoped element IDs,
//! roles, supported actions, state flags, bounds in window points and an
//! optional approved label. Field values are never part of a snapshot.
//!
//! Matching never guesses. Zero eligible matches is `NotFound`, several are
//! `Ambiguous`, and an incomplete enumeration cannot prove uniqueness.

use std::collections::HashSet;

use super::grammar::{self, MAX_LABEL_BYTES};

/// Largest number of elements in one snapshot (one bounded query pass).
pub const MAX_ELEMENTS: usize = 200;
/// Largest accepted absolute coordinate or dimension in window points.
pub const MAX_POINTS: f64 = 1_000_000.0;
/// Largest number of parent links followed when looking for a scroll area.
pub const MAX_PARENT_DEPTH: usize = 12;
/// Largest approved label length in UTF-8 bytes.
pub const MAX_ELEMENT_LABEL_BYTES: usize = 512;

/// Element roles the v1 policy distinguishes. Values are ABI tags.
///
/// Adapters report `MenuButton` only for a control whose exposed operation
/// opens a menu without side effects (a pop-up or menu button). Anything the
/// policy does not need is `Other`.
///
/// `CheckBox`, `RadioButton`, `Link`, `Tab` and `Switch` (since ABI 10) name
/// what a control is so Guide can point at it. They are highlight only: an
/// adapter reports them with no operations, no primitive is ever supported on
/// them and a snapshot that claims otherwise is rejected.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u32)]
pub enum Role {
    Other = 1,
    Button = 2,
    MenuButton = 3,
    TextField = 4,
    SearchField = 5,
    TextArea = 6,
    ScrollArea = 7,
    CheckBox = 8,
    RadioButton = 9,
    Link = 10,
    /// One tab of a tab group (on macOS a radio button with the tab button subrole).
    Tab = 11,
    /// An on/off switch (on macOS a check box with the switch subrole).
    Switch = 12,
}

impl Role {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::Other,
            2 => Self::Button,
            3 => Self::MenuButton,
            4 => Self::TextField,
            5 => Self::SearchField,
            6 => Self::TextArea,
            7 => Self::ScrollArea,
            8 => Self::CheckBox,
            9 => Self::RadioButton,
            10 => Self::Link,
            11 => Self::Tab,
            12 => Self::Switch,
            _ => return None,
        })
    }

    /// Accepts typed text.
    #[must_use]
    pub fn is_editable(self) -> bool {
        matches!(self, Self::TextField | Self::SearchField | Self::TextArea)
    }

    /// A single-line editable field: the only roles that may be submitted
    /// with [`super::ActionKind::ConfirmField`]. A text area never is.
    #[must_use]
    pub fn is_single_line_field(self) -> bool {
        matches!(self, Self::TextField | Self::SearchField)
    }

    /// A control Guide may only point at: never focused, pressed, toggled,
    /// followed or selected, whoever proposes it.
    #[must_use]
    pub fn is_highlight_only(self) -> bool {
        matches!(
            self,
            Self::CheckBox | Self::RadioButton | Self::Link | Self::Tab | Self::Switch
        )
    }

    /// A labeled control a user can name in "click {label}".
    #[must_use]
    pub fn is_control(self) -> bool {
        matches!(self, Self::Button | Self::MenuButton)
    }
}

/// Native operations an element exposes (a bit set). Values are ABI bits.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Actions(u32);

impl Actions {
    pub const NONE: Self = Self(0);
    pub const FOCUS: Self = Self(1);
    pub const SCROLL: Self = Self(2);
    pub const OPEN_MENU: Self = Self(4);
    pub const INSERT_TEXT: Self = Self(8);
    /// The control's default press operation (`AXPress` on macOS). Reported
    /// only for an actionable plain button (role `Button`).
    pub const PRESS: Self = Self(16);
    /// The field explicitly exposes a confirm (submit) operation (`AXConfirm`).
    /// Reported only for non-secure single-line fields.
    pub const CONFIRM: Self = Self(32);
    const ALL: u32 = 63;

    /// Rejects unknown bits.
    #[must_use]
    pub fn from_bits(bits: u32) -> Option<Self> {
        (bits & !Self::ALL == 0).then_some(Self(bits))
    }

    #[must_use]
    pub fn bits(self) -> u32 {
        self.0
    }

    #[must_use]
    pub fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }

    #[must_use]
    pub fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
}

/// A rectangle in window points (top-left origin of the selected window).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    #[must_use]
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    #[must_use]
    pub fn is_valid(&self) -> bool {
        [self.x, self.y, self.width, self.height]
            .iter()
            .all(|v| v.is_finite() && v.abs() <= MAX_POINTS)
            && self.width >= 0.0
            && self.height >= 0.0
    }

    /// Every edge within `tolerance` points of `other`.
    #[must_use]
    pub fn approx_eq(&self, other: &Rect, tolerance: f64) -> bool {
        (self.x - other.x).abs() <= tolerance
            && (self.y - other.y).abs() <= tolerance
            && (self.width - other.width).abs() <= tolerance
            && (self.height - other.height).abs() <= tolerance
    }
}

/// One element of the selected window.
#[derive(Clone, Debug, PartialEq)]
pub struct Element {
    /// Opaque, non-zero, unique within the session. Never a raw OS handle.
    pub id: u64,
    /// Nearest reported ancestor, or 0. May name an element outside the snapshot.
    pub parent_id: u64,
    pub role: Role,
    pub actions: Actions,
    pub enabled: bool,
    pub visible: bool,
    /// A secure text field. Its value is never read, typed or transmitted.
    pub secure: bool,
    pub bounds: Rect,
    /// Approved accessible label, if any.
    pub label: Option<String>,
}

impl Element {
    /// Visible, enabled and not secure.
    #[must_use]
    pub fn is_eligible(&self) -> bool {
        self.visible && self.enabled && !self.secure
    }

    fn normalized_label(&self) -> Option<String> {
        self.label.as_deref().map(grammar::normalize_label)
    }

    fn is_search_field(&self) -> bool {
        self.role == Role::SearchField
            || (self.role == Role::TextField
                && self.normalized_label().as_deref() == Some("search"))
    }
}

/// A bounded semantic query result for one request.
#[derive(Clone, Debug, PartialEq)]
pub struct Snapshot {
    /// The `QueryElements` request this answers.
    pub request_id: u64,
    pub generation: u64,
    /// Adapter observation sequence when the query ran.
    pub observation_sequence: u64,
    /// Geometry revision the bounds belong to.
    pub geometry_revision: u64,
    /// Element with keyboard focus, if known.
    pub focused_element_id: Option<u64>,
    /// The enumeration covered the whole window (no cap, timeout or missing subtree).
    pub complete: bool,
    pub elements: Vec<Element>,
}

/// Why a snapshot was rejected.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SnapshotError {
    TooManyElements,
    ZeroId,
    DuplicateId,
    SelfParent,
    InvalidBounds,
    InvalidLabel,
    /// A highlight-only role reported with an operation.
    UnsupportedActions,
}

impl Snapshot {
    /// Checks the adapter's snapshot before any decision depends on it.
    ///
    /// # Errors
    ///
    /// The first [`SnapshotError`] found: too many elements, a zero, duplicate
    /// or self-parented ID, invalid bounds, an invalid label or an operation
    /// on a highlight-only role.
    pub fn validate(&self) -> Result<(), SnapshotError> {
        if self.elements.len() > MAX_ELEMENTS {
            return Err(SnapshotError::TooManyElements);
        }
        if self.focused_element_id == Some(0) {
            return Err(SnapshotError::ZeroId);
        }
        let mut seen = HashSet::with_capacity(self.elements.len());
        for element in &self.elements {
            if element.id == 0 {
                return Err(SnapshotError::ZeroId);
            }
            if !seen.insert(element.id) {
                return Err(SnapshotError::DuplicateId);
            }
            if element.parent_id == element.id {
                return Err(SnapshotError::SelfParent);
            }
            if !element.bounds.is_valid() {
                return Err(SnapshotError::InvalidBounds);
            }
            if element.role.is_highlight_only() && element.actions != Actions::NONE {
                return Err(SnapshotError::UnsupportedActions);
            }
            if let Some(label) = &element.label
                && (label.len() > MAX_ELEMENT_LABEL_BYTES
                    || label.chars().any(grammar::is_disallowed_in_text))
            {
                return Err(SnapshotError::InvalidLabel);
            }
        }
        Ok(())
    }

    #[must_use]
    pub fn get(&self, id: u64) -> Option<&Element> {
        self.elements.iter().find(|e| e.id == id)
    }

    #[must_use]
    pub fn focused(&self) -> Option<&Element> {
        self.focused_element_id.and_then(|id| self.get(id))
    }
}

/// Result of resolving one target.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Resolution {
    /// Exactly one eligible match in a complete enumeration (or proven by focus).
    Unique(u64),
    /// No match at all in a complete enumeration.
    NotFound,
    /// Matches exist but none is visible, enabled and non-secure.
    Unavailable(Vec<u64>),
    /// Several eligible matches. Ask which one.
    Ambiguous(Vec<u64>),
    /// The enumeration is incomplete, so uniqueness cannot be claimed.
    /// Holds the eligible matches seen so far.
    Incomplete(Vec<u64>),
}

fn resolve<'a>(snapshot: &'a Snapshot, matches: impl Iterator<Item = &'a Element>) -> Resolution {
    let mut eligible = Vec::new();
    let mut ineligible = Vec::new();
    for element in matches {
        if element.is_eligible() {
            eligible.push(element.id);
        } else {
            ineligible.push(element.id);
        }
    }
    if !snapshot.complete {
        return Resolution::Incomplete(eligible);
    }
    match eligible.len() {
        0 if ineligible.is_empty() => Resolution::NotFound,
        0 => Resolution::Unavailable(ineligible),
        1 => Resolution::Unique(eligible[0]),
        _ => Resolution::Ambiguous(eligible),
    }
}

/// The search field: role `SearchField`, or a text field labeled exactly "Search".
#[must_use]
pub fn find_search_field(snapshot: &Snapshot) -> Resolution {
    resolve(
        snapshot,
        snapshot.elements.iter().filter(|e| e.is_search_field()),
    )
}

/// A control (`Button` or `MenuButton`) whose full normalized label equals
/// `normalized_label`. Static text and other roles never match.
#[must_use]
pub fn find_control_by_label(snapshot: &Snapshot, normalized_label: &str) -> Resolution {
    if normalized_label.is_empty() || normalized_label.len() > MAX_LABEL_BYTES {
        return Resolution::NotFound;
    }
    resolve(
        snapshot,
        snapshot.elements.iter().filter(|e| {
            e.role.is_control() && e.normalized_label().as_deref() == Some(normalized_label)
        }),
    )
}

/// The scroll area containing focus (focused element or nearest ancestor in
/// the snapshot), otherwise the only eligible scroll area. Areas exposing the
/// scroll operation are preferred; when there are none, an area without it is
/// still found so Guide can point at it and Act can explain the limitation.
#[must_use]
pub fn find_scroll_area(snapshot: &Snapshot) -> Resolution {
    match find_scroll_area_with(snapshot, Actions::SCROLL) {
        Resolution::NotFound => find_scroll_area_with(snapshot, Actions::NONE),
        found => found,
    }
}

fn find_scroll_area_with(snapshot: &Snapshot, required: Actions) -> Resolution {
    let mut current = snapshot.focused();
    for _ in 0..=MAX_PARENT_DEPTH {
        let Some(element) = current else { break };
        if element.role == Role::ScrollArea && element.actions.contains(required) {
            return if element.is_eligible() {
                Resolution::Unique(element.id)
            } else {
                Resolution::Unavailable(vec![element.id])
            };
        }
        current = match element.parent_id {
            0 => None,
            parent => snapshot.get(parent),
        };
    }
    resolve(
        snapshot,
        snapshot
            .elements
            .iter()
            .filter(|e| e.role == Role::ScrollArea && e.actions.contains(required)),
    )
}

/// Why the focused element cannot receive text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FocusError {
    /// Focus is unknown, outside the snapshot or not on an editable field.
    NoEditableFocus,
    Secure,
    Unavailable,
}

/// The focused editable field for "type {literal}". Uniqueness comes from
/// focus itself, so an incomplete enumeration is acceptable here.
///
/// # Errors
///
/// [`FocusError`] when focus is not on an eligible, non-secure editable field.
pub fn focused_editable(snapshot: &Snapshot) -> Result<u64, FocusError> {
    let element = snapshot.focused().ok_or(FocusError::NoEditableFocus)?;
    if element.secure {
        return Err(FocusError::Secure);
    }
    if !element.role.is_editable() || !element.actions.contains(Actions::INSERT_TEXT) {
        return Err(FocusError::NoEditableFocus);
    }
    if !element.is_eligible() {
        return Err(FocusError::Unavailable);
    }
    Ok(element.id)
}
