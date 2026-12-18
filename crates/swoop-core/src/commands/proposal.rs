//! Validation of untrusted model proposals.
//!
//! The scripted provider and every real adapter decode their response into
//! one [`ProposalInput`] (strict schema, unknown fields rejected in the
//! adapter). Everything in it is untrusted. Validation checks the kind,
//! the exact field combination, element references against the elements
//! actually supplied for this request, roles, directions, the user-text
//! reference and the image rectangle. A valid proposal still goes through the
//! same Guide/Act policy and approval as a local intent.

use super::elements::{Rect, Snapshot};
use super::grammar::{self, Direction};
use super::policy::ActionKind;

/// Largest model explanation in UTF-8 bytes. Display only, never executed.
pub const MAX_EXPLANATION_BYTES: usize = 500;
/// Largest number of elements described to a provider in one request.
pub const MAX_SUPPLIED_ELEMENTS: usize = 64;

/// Proposal kinds. Values are ABI tags.
pub mod kind {
    pub const HIGHLIGHT: u32 = 1;
    pub const FOCUS: u32 = 2;
    pub const SCROLL: u32 = 3;
    pub const OPEN_MENU: u32 = 4;
    pub const INSERT_USER_TEXT: u32 = 5;
    pub const CLARIFY: u32 = 6;
    pub const DONE: u32 = 7;
    pub const UNSUPPORTED: u32 = 8;
    /// Press one labeled, actionable button (since ABI 9).
    pub const PRESS: u32 = 9;
    /// Submit the focused, non-secure single-line field through its own
    /// confirm operation. Element only.
    pub const CONFIRM_FIELD: u32 = 10;
}

/// Field presence bits. A field that is absent must be zero.
pub mod field {
    pub const ELEMENT: u32 = 1;
    pub const DIRECTION: u32 = 2;
    pub const TEXT: u32 = 4;
    pub const RECT: u32 = 8;
    pub(crate) const ALL: u32 = 15;
}

/// A decoded, not yet trusted, proposal.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ProposalInput {
    pub request_id: u64,
    pub generation: u64,
    pub kind: u32,
    /// `field::*` bits present in the response.
    pub fields: u32,
    /// 1-based index into the elements supplied with the request.
    pub element_ref: u32,
    pub direction: u32,
    /// Byte range of the user's request (as returned for the request) to insert.
    pub text_offset: u32,
    pub text_length: u32,
    /// Normalized rectangle (0...1) in the supplied image.
    pub rect: Rect,
}

/// Why the provider asked for help.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Purpose {
    /// A request outside the local grammar. Any supported kind may be proposed.
    Open,
    /// Visual guidance for a local find request. Highlight only.
    VisualGuide,
}

/// The single image supplied with a request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ImageInfo {
    pub width: u32,
    pub height: u32,
    pub geometry_revision: u64,
}

/// What a valid proposal may point at.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HighlightTarget {
    Element(u64),
    /// Integer rectangle in the supplied image's pixels.
    ImagePixels {
        x: u32,
        y: u32,
        width: u32,
        height: u32,
    },
}

/// A structurally valid proposal, bound to scoped element IDs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Proposal {
    Highlight(HighlightTarget),
    Act {
        kind: ActionKind,
        element_id: u64,
        direction: Option<Direction>,
        /// Text copied from the user's own request.
        text: Option<String>,
    },
    Clarify,
    Done,
    Unsupported,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProposalError {
    UnknownKind,
    /// Not allowed for this request's purpose.
    KindNotAllowed,
    /// Missing, extra or non-zero absent fields.
    FieldCombination,
    UnknownElement,
    /// Not visible, enabled and non-secure, or the role or operation does not
    /// fit, or (to confirm a field) not the element with keyboard focus.
    IneligibleElement,
    InvalidDirection,
    InvalidTextReference,
    InvalidRect,
    /// A rectangle was proposed but no image was supplied.
    NoImage,
    InvalidExplanation,
}

/// Request context the proposal is validated against.
#[derive(Clone, Copy, Debug)]
pub struct ProposalContext<'a> {
    pub purpose: Purpose,
    /// Scoped IDs in the order they were described (reference `n` is index `n - 1`).
    pub supplied: &'a [u64],
    pub snapshot: Option<&'a Snapshot>,
    pub image: Option<ImageInfo>,
    /// The request text exactly as handed to the payload builder.
    pub request: &'a str,
}

/// Validates one untrusted model proposal against the request it answers.
///
/// # Errors
///
/// The [`ProposalError`] for the first field, element, reference or
/// rectangle that does not fit the request's context.
pub fn validate(
    input: &ProposalInput,
    explanation: &str,
    context: &ProposalContext<'_>,
) -> Result<Proposal, ProposalError> {
    if explanation.len() > MAX_EXPLANATION_BYTES
        || explanation.chars().any(grammar::is_disallowed_in_text)
    {
        return Err(ProposalError::InvalidExplanation);
    }
    if input.fields & !field::ALL != 0 {
        return Err(ProposalError::FieldCombination);
    }
    let required = match input.kind {
        kind::HIGHLIGHT => {
            if input.fields == field::ELEMENT || input.fields == field::RECT {
                input.fields
            } else {
                return Err(ProposalError::FieldCombination);
            }
        }
        kind::FOCUS | kind::OPEN_MENU | kind::PRESS | kind::CONFIRM_FIELD => field::ELEMENT,
        kind::SCROLL => field::ELEMENT | field::DIRECTION,
        kind::INSERT_USER_TEXT => field::ELEMENT | field::TEXT,
        kind::CLARIFY | kind::DONE | kind::UNSUPPORTED => 0,
        _ => return Err(ProposalError::UnknownKind),
    };
    if input.fields != required || !absent_fields_zero(input) {
        return Err(ProposalError::FieldCombination);
    }
    if context.purpose == Purpose::VisualGuide
        && !matches!(
            input.kind,
            kind::HIGHLIGHT | kind::CLARIFY | kind::DONE | kind::UNSUPPORTED
        )
    {
        return Err(ProposalError::KindNotAllowed);
    }
    if input.kind == kind::CLARIFY && explanation.trim().is_empty() {
        return Err(ProposalError::InvalidExplanation);
    }

    let action = match input.kind {
        kind::HIGHLIGHT if input.fields == field::RECT => {
            return image_target(input.rect, context.image).map(Proposal::Highlight);
        }
        kind::HIGHLIGHT => None,
        kind::FOCUS => Some(ActionKind::Focus),
        kind::SCROLL => Some(ActionKind::Scroll),
        kind::OPEN_MENU => Some(ActionKind::OpenMenu),
        kind::INSERT_USER_TEXT => Some(ActionKind::InsertText),
        kind::PRESS => Some(ActionKind::Press),
        kind::CONFIRM_FIELD => Some(ActionKind::ConfirmField),
        kind::CLARIFY => return Ok(Proposal::Clarify),
        kind::DONE => return Ok(Proposal::Done),
        _ => return Ok(Proposal::Unsupported),
    };

    let element_id = resolve_ref(input.element_ref, context)?;
    let element = context
        .snapshot
        .and_then(|s| s.get(element_id))
        .ok_or(ProposalError::UnknownElement)?;
    let Some(kind) = action else {
        return if element.is_eligible() {
            Ok(Proposal::Highlight(HighlightTarget::Element(element_id)))
        } else {
            Err(ProposalError::IneligibleElement)
        };
    };
    if !kind.eligible_target(element) {
        return Err(ProposalError::IneligibleElement);
    }
    // A field is only ever submitted where the user's caret already is: the
    // proposal never moves focus to make a submission possible.
    if kind == ActionKind::ConfirmField
        && context.snapshot.and_then(|s| s.focused_element_id) != Some(element_id)
    {
        return Err(ProposalError::IneligibleElement);
    }
    let direction = if kind == ActionKind::Scroll {
        Some(Direction::from_raw(input.direction).ok_or(ProposalError::InvalidDirection)?)
    } else {
        None
    };
    let text = if kind == ActionKind::InsertText {
        Some(user_text(input, context.request)?.to_owned())
    } else {
        None
    };
    Ok(Proposal::Act {
        kind,
        element_id,
        direction,
        text,
    })
}

fn absent_fields_zero(input: &ProposalInput) -> bool {
    let has = |bit| input.fields & bit != 0;
    (has(field::ELEMENT) || input.element_ref == 0)
        && (has(field::DIRECTION) || input.direction == 0)
        && (has(field::TEXT) || (input.text_offset == 0 && input.text_length == 0))
        && (has(field::RECT) || input.rect == Rect::default())
}

fn resolve_ref(element_ref: u32, context: &ProposalContext<'_>) -> Result<u64, ProposalError> {
    let index = (element_ref as usize)
        .checked_sub(1)
        .ok_or(ProposalError::UnknownElement)?;
    context
        .supplied
        .get(index)
        .copied()
        .ok_or(ProposalError::UnknownElement)
}

fn user_text<'a>(input: &ProposalInput, request: &'a str) -> Result<&'a str, ProposalError> {
    let start = input.text_offset as usize;
    let end = start
        .checked_add(input.text_length as usize)
        .ok_or(ProposalError::InvalidTextReference)?;
    let text = request
        .get(start..end)
        .ok_or(ProposalError::InvalidTextReference)?;
    grammar::validate_literal(text).map_err(|_| ProposalError::InvalidTextReference)
}

fn image_target(rect: Rect, image: Option<ImageInfo>) -> Result<HighlightTarget, ProposalError> {
    let image = image.ok_or(ProposalError::NoImage)?;
    let values = [rect.x, rect.y, rect.width, rect.height];
    if values
        .iter()
        .any(|v| !v.is_finite() || *v < 0.0 || *v > 1.0)
        || rect.width <= 0.0
        || rect.height <= 0.0
        || rect.x + rect.width > 1.0
        || rect.y + rect.height > 1.0
    {
        return Err(ProposalError::InvalidRect);
    }
    let (w, h) = (f64::from(image.width), f64::from(image.height));
    // Conservative rounding: the pixel rectangle always covers the proposal.
    let x0 = (rect.x * w).floor();
    let y0 = (rect.y * h).floor();
    let x1 = ((rect.x + rect.width) * w).ceil().min(w);
    let y1 = ((rect.y + rect.height) * h).ceil().min(h);
    if x1 <= x0 || y1 <= y0 {
        return Err(ProposalError::InvalidRect);
    }
    Ok(HighlightTarget::ImagePixels {
        x: whole_pixels(x0),
        y: whole_pixels(y0),
        width: whole_pixels(x1 - x0),
        height: whole_pixels(y1 - y0),
    })
}

/// Converts a whole pixel count that is finite, non-negative and bounded by
/// an image dimension.
#[expect(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "callers pass whole numbers within a u32 image dimension"
)]
fn whole_pixels(value: f64) -> u32 {
    value as u32
}
