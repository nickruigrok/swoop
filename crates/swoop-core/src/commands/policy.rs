//! Guide/Act policy gates shared by local intents and model proposals.
//!
//! The same functions decide eligibility whatever proposed an action. A model
//! proposal gains no authority from its source: it is held to the same role,
//! action, mode and capability rules and always needs approval to mutate.

use crate::capabilities::{Capabilities, Capability};

use super::elements::{Actions, Element, Role};

/// Session mode, independent of state. Values are ABI tags.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Mode {
    /// Default for every new session. Points and explains, never dispatches.
    Guide = 1,
    /// Permits validated low-risk actions.
    Act = 2,
}

impl Mode {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::Guide),
            2 => Some(Self::Act),
            _ => None,
        }
    }
}

/// The only native primitives v1 can dispatch. Values are ABI tags.
/// There is deliberately no click, key, shortcut or coordinate primitive:
/// `Press` is the control's own semantic press operation, never a pointer event.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u32)]
pub enum ActionKind {
    Focus = 1,
    /// One small native increment. Never repeated to reach a distance.
    Scroll = 2,
    /// Opens a known non-destructive menu through its exposed operation.
    OpenMenu = 3,
    /// Inserts text the user supplied, once, at the verified selection.
    InsertText = 4,
    /// Presses one labeled, actionable plain button through its exposed
    /// press operation (since ABI 9). Only a model may propose it, and every
    /// press needs single-use approval. Its effect is application-defined and
    /// cannot be observed, so it is never verified: the task stops with
    /// `Unverified` and an uncertain effect after the dispatch is submitted.
    Press = 5,
    /// Submits the focused, non-secure single-line field through the
    /// confirm operation the field itself exposes (`AXConfirm`), once. Never
    /// a key event and never a fallback. Always needs approval, is refused
    /// unless the field's value is readable, and ends its task when done.
    ConfirmField = 6,
}

impl ActionKind {
    /// The element operation this primitive uses.
    #[must_use]
    pub fn required_action(self) -> Actions {
        match self {
            Self::Focus => Actions::FOCUS,
            Self::Scroll => Actions::SCROLL,
            Self::OpenMenu => Actions::OPEN_MENU,
            Self::InsertText => Actions::INSERT_TEXT,
            Self::Press => Actions::PRESS,
            Self::ConfirmField => Actions::CONFIRM,
        }
    }

    /// Whether an element with `role` and `actions` can receive this primitive.
    /// A highlight-only role supports none, whatever operations it claims.
    #[must_use]
    pub fn supported_by(self, role: Role, actions: Actions) -> bool {
        if role.is_highlight_only() {
            return false;
        }
        let role_ok = match self {
            Self::Focus => true,
            Self::Scroll => role == Role::ScrollArea,
            Self::OpenMenu => role == Role::MenuButton,
            Self::InsertText => role.is_editable(),
            Self::Press => role == Role::Button,
            Self::ConfirmField => role.is_single_line_field(),
        };
        role_ok && actions.contains(self.required_action())
    }

    /// Eligible element (visible, enabled, non-secure) with a matching role
    /// and operation. A press target must also carry an approved label, so
    /// the approval can name exactly what is pressed.
    #[must_use]
    pub fn eligible_target(self, element: &Element) -> bool {
        element.is_eligible()
            && self.supported_by(element.role, element.actions)
            && (self != Self::Press
                || element
                    .label
                    .as_deref()
                    .is_some_and(|l| !l.trim().is_empty()))
    }

    /// Whether the primitive has a postcondition fresh facts can confirm.
    /// A press has none: after a submitted press the task stops, uncertain,
    /// and is never replayed.
    #[must_use]
    pub fn has_observable_effect(self) -> bool {
        self != Self::Press
    }
}

/// Who proposed an action.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    /// A direct request matched by the local grammar.
    Local,
    /// A validated proposal from the scripted or remote provider.
    Model,
}

/// Inserting text, pressing a button, submitting a field and all model actions need
/// single-use approval. A direct local request authorizes only focus, one
/// scroll increment and opening a known non-destructive menu.
#[must_use]
pub fn requires_approval(kind: ActionKind, source: Source) -> bool {
    matches!(
        kind,
        ActionKind::InsertText | ActionKind::Press | ActionKind::ConfirmField
    ) || source == Source::Model
}

/// Capabilities that must all be available before Act can be enabled.
pub const ACT_CAPABILITIES: [Capability; 6] = [
    Capability::TargetSelection,
    Capability::SemanticAccess,
    Capability::FocusTracking,
    Capability::TargetVerification,
    Capability::TakeoverDetection,
    Capability::NativeEffects,
];

/// The first missing capability that keeps the session in Guide.
#[must_use]
pub fn missing_act_capability(capabilities: &Capabilities) -> Option<Capability> {
    ACT_CAPABILITIES
        .into_iter()
        .find(|c| !capabilities.get(*c).is_available())
}

/// The provider connection and model the user selected, as opaque IDs.
/// Credentials and endpoints stay in the adapter.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RemoteSelection {
    /// Non-zero when a connection is selected.
    pub connection_id: u64,
    /// Non-zero when a model is selected for that connection.
    pub model_id: u64,
    /// Signed in and verified for structured proposals.
    pub available: bool,
    /// The model is verified to accept images.
    pub supports_images: bool,
}

impl RemoteSelection {
    #[must_use]
    pub fn is_selected(&self) -> bool {
        self.connection_id != 0 && self.model_id != 0
    }

    #[must_use]
    pub fn same_binding(&self, other: &RemoteSelection) -> bool {
        self.connection_id == other.connection_id && self.model_id == other.model_id
    }
}

/// Per-session consent for remote assistance. Expires at session end and on
/// any change of connection or model.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Consent {
    pub text: bool,
    /// Requires `text`. Each outgoing image still needs its own approval.
    pub images: bool,
}

/// Whether a text request may be sent at all.
#[must_use]
pub fn remote_ready(
    capabilities: &Capabilities,
    selection: &RemoteSelection,
    consent: Consent,
) -> bool {
    selection.is_selected()
        && selection.available
        && consent.text
        && capabilities
            .get(Capability::CredentialStorage)
            .is_available()
}

/// Whether one approved image may accompany a request.
#[must_use]
pub fn images_allowed(
    capabilities: &Capabilities,
    selection: &RemoteSelection,
    consent: Consent,
) -> bool {
    remote_ready(capabilities, selection, consent)
        && consent.images
        && selection.supports_images
        && capabilities.can_capture()
}
