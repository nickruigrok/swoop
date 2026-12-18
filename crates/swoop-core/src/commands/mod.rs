//! Portable command decisions for Guide, local Act, voice and model proposals.
//!
//! [`CommandSession`] turns typed events into one [`Decision`] at a time. Each
//! decision names at most one [`Effect`] for the adapter to perform, plus
//! [`cleanup`] bits for work to cancel or release. The adapter performs the
//! effect and reports its result with the IDs the decision carried. Results
//! with an old session, generation or ID are ignored, so a delayed response
//! can never act.
//!
//! The module performs no I/O and holds no platform objects. Grammar,
//! matching, policy, verification and proposal validation are deterministic
//! and depend only on their inputs and the injected monotonic clock.
//!
//! See `include/swoop_commands.h` for the C ABI.

pub mod elements;
pub mod ffi;
pub mod grammar;
pub mod policy;
pub mod proposal;
mod session;
pub mod verify;

use std::fmt;

use crate::capabilities::Capability;

pub use elements::{Actions, Element, Rect, Resolution, Role, Snapshot, SnapshotError};
pub use grammar::{Direction, Intent, IntentKind, LiteralError, ParseError};
pub use policy::{ActionKind, Consent, Mode, RemoteSelection, Source};
pub use proposal::{ImageInfo, Proposal, ProposalError, ProposalInput, Purpose};
pub use session::CommandSession;
pub use verify::{Facts, ScrollFacts, TextRange};

/// Version of `include/swoop_commands.h`. Bump on any layout or semantic change.
pub const COMMANDS_ABI_VERSION: u32 = 10;

/// Session state. Values are ABI tags.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum State {
    Inactive = 0,
    Ready = 1,
    Listening = 2,
    Resolving = 3,
    AwaitingApproval = 4,
    Executing = 5,
    Verifying = 6,
    Interrupted = 7,
}

/// The single effect a decision asks the adapter to perform. Values are ABI tags.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Effect {
    /// Nothing to do. `reason` may still explain the outcome.
    None = 0,
    /// Query the selected window's semantics. Answer with `submit_elements`.
    QueryElements = 1,
    /// Highlight `element_id` at `bounds` (or give text guidance when
    /// [`flags::NO_OVERLAY`] is set). Never dispatch input.
    Highlight = 2,
    /// Ask the user a focused question. `candidates()` lists matches, if any.
    Clarify = 3,
    /// Explain a limitation or outcome. Nothing was transmitted or dispatched.
    Explain = 4,
    /// Re-read facts for `element_id`. Answer with `submit_facts`.
    ReadFacts = 5,
    /// Show the exact target, effect and user content, then `approve` or `reject`.
    RequestApproval = 6,
    /// Re-read the target's facts now. Answer with `authorize_dispatch`.
    PrepareDispatch = 7,
    /// Authorized. Check the native cancellation flag against `generation`,
    /// then perform exactly this primitive once and `report_dispatch`.
    Perform = 8,
    /// Gather fresh evidence for `action_id` and `submit_evidence`.
    Verify = 9,
    /// Build the outbound payload for `request_id` (see flags) and `payload_ready`.
    PreparePayload = 10,
    /// Send exactly the prepared payload for `request_id`, with `deadline_ns`.
    Transmit = 11,
    /// The task finished. `reason` says how (verified, unverified, boundary...).
    Complete = 12,
    /// Work was interrupted. See [`flags::RESUMABLE`].
    Interrupted = 13,
    /// The session ended. Release everything.
    Ended = 14,
}

/// Why a decision was made. Values are ABI tags.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Reason {
    None = 0,
    Located = 1,
    /// The session is in Guide: highlighting instead of acting.
    GuideOnly = 2,
    /// The target cannot take the requested primitive (for example a local
    /// "click" on a plain button, which only a model-proposed press can act on).
    ActionUnsupported = 3,
    Ambiguous = 4,
    NotFound = 5,
    IncompleteEnumeration = 6,
    /// Matches exist but are hidden, disabled or secure.
    TargetUnavailable = 7,
    SecureField = 8,
    NoFocusedField = 9,
    EmptyRequest = 10,
    /// Outside the local grammar and remote assistance is not enabled.
    Unrecognized = 11,
    LiteralEmpty = 12,
    LiteralControlCharacter = 13,
    LiteralLineBreak = 14,
    LiteralTooLong = 15,
    RequestTooLong = 16,
    InvalidLabel = 17,
    ControlCharacter = 18,
    /// A required capability is missing. See `Decision::capability`.
    MissingCapability = 19,
    /// Act could not be enabled. See `Decision::capability`.
    ActUnavailable = 20,
    ApprovalRequired = 21,
    ApprovalRejected = 22,
    ApprovalExpired = 23,
    Verified = 24,
    /// "Couldn't verify": no conclusive evidence before the deadline, or a
    /// submitted press, whose effect cannot be observed.
    Unverified = 25,
    Boundary = 26,
    VerificationFailed = 27,
    TargetChanged = 28,
    FocusChanged = 29,
    BlockedByDialog = 30,
    BudgetExhausted = 31,
    ExecutionTimeout = 32,
    Interrupted = 33,
    ResumeNotAllowed = 34,
    IdleExpired = 35,
    Stopped = 36,
    TargetLost = 37,
    CaptureRevoked = 38,
    CapabilityLost = 39,
    StaleResultIgnored = 40,
    NativeFailed = 41,
    ProposalRejected = 42,
    ProposalRepeated = 43,
    RemoteUnavailable = 44,
    ModelClarify = 45,
    ModelDone = 46,
    ModelUnsupported = 47,
    PayloadChanged = 48,
    ProviderChanged = 49,
    ModeChanged = 50,
    ListeningCancelled = 51,
    VoiceFailed = 52,
    /// An intermediate step verified; the next step follows.
    StepVerified = 53,
    /// Visual guidance from an approved image.
    VisualGuidance = 54,
    Resumed = 55,
    SessionStarted = 56,
    ConsentChanged = 57,
    ListeningStarted = 58,
    /// Insertion refused: the field's value or selection cannot be read, so
    /// the result could never be verified. Nothing was dispatched.
    ValueUnreadable = 59,
    ProviderCancelled = 60,
    ProviderAuthorizationExpired = 61,
    ProviderPermissionDenied = 62,
    ProviderQuota = 63,
    ProviderUnsupportedCapability = 64,
    ProviderInvalidResponse = 65,
    ProviderRefusal = 66,
    ProviderTimeout = 67,
    ProviderNetwork = 68,
    ProviderRateLimited = 69,
    ProviderOffline = 70,
    ProviderMissingCredentials = 71,
}

/// Typed provider failures reported by the adapter. Values are ABI tags.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ProviderFailure {
    Cancelled = 0,
    AuthorizationExpired = 1,
    PermissionDenied = 2,
    Quota = 3,
    UnsupportedCapability = 4,
    InvalidResponse = 5,
    Refusal = 6,
    Timeout = 7,
    Network = 8,
    RateLimited = 9,
    Offline = 10,
    MissingCredentials = 11,
}

impl ProviderFailure {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            0 => Self::Cancelled,
            1 => Self::AuthorizationExpired,
            2 => Self::PermissionDenied,
            3 => Self::Quota,
            4 => Self::UnsupportedCapability,
            5 => Self::InvalidResponse,
            6 => Self::Refusal,
            7 => Self::Timeout,
            8 => Self::Network,
            9 => Self::RateLimited,
            10 => Self::Offline,
            11 => Self::MissingCredentials,
            _ => return None,
        })
    }

    #[must_use]
    pub fn reason(self) -> Reason {
        match self {
            Self::Cancelled => Reason::ProviderCancelled,
            Self::AuthorizationExpired => Reason::ProviderAuthorizationExpired,
            Self::PermissionDenied => Reason::ProviderPermissionDenied,
            Self::Quota => Reason::ProviderQuota,
            Self::UnsupportedCapability => Reason::ProviderUnsupportedCapability,
            Self::InvalidResponse => Reason::ProviderInvalidResponse,
            Self::Refusal => Reason::ProviderRefusal,
            Self::Timeout => Reason::ProviderTimeout,
            Self::Network => Reason::ProviderNetwork,
            Self::RateLimited => Reason::ProviderRateLimited,
            Self::Offline => Reason::ProviderOffline,
            Self::MissingCredentials => Reason::ProviderMissingCredentials,
        }
    }
}

/// Work the adapter must cancel or release, as bits in `Decision::cleanup`.
pub mod cleanup {
    pub const HIDE_HIGHLIGHT: u32 = 1;
    /// Cancel any network request in flight.
    pub const CANCEL_PROVIDER: u32 = 2;
    /// Stop audio capture and discard the draft transcript.
    pub const CANCEL_AUDIO: u32 = 4;
    /// Release capture leases taken for this session's commands.
    pub const RELEASE_CAPTURE: u32 = 8;
    /// Discard any prepared outbound payload and its preview.
    pub const DISCARD_PAYLOAD: u32 = 16;
    /// Dismiss any approval prompt.
    pub const DISCARD_APPROVAL: u32 = 32;
    pub const ALL: u32 = 63;
    /// Cleanup when a task stops before completing.
    pub const TASK: u32 = HIDE_HIGHLIGHT | CANCEL_PROVIDER | DISCARD_PAYLOAD | DISCARD_APPROVAL;
}

/// Bits in `Decision::flags`.
pub mod flags {
    /// The payload must include the one approved image.
    pub const INCLUDE_IMAGE: u32 = 1;
    /// Highlight `bounds` are image pixels of the request's image; map them
    /// with the observation engine for `geometry_revision`.
    pub const IMAGE_PIXELS: u32 = 2;
    /// A highlight cannot be positioned. Give text guidance instead.
    pub const NO_OVERLAY: u32 = 4;
    /// The approval is for an outgoing payload, not a native action.
    pub const APPROVAL_PAYLOAD: u32 = 8;
    /// The action or highlight came from a model proposal.
    pub const MODEL_PROPOSED: u32 = 16;
    /// The interrupted task may be resumed with fresh observation.
    pub const RESUMABLE: u32 = 32;
    /// A dispatched effect may have completed without verification.
    pub const UNCERTAIN_EFFECT: u32 = 64;
    /// Set by the C ABI when `bounds` is meaningful.
    pub const HAS_BOUNDS: u32 = 128;
    /// A native step was verified, independent of how the task continues.
    pub const STEP_VERIFIED: u32 = 256;
    /// The available controls were truncated or the window scan was incomplete.
    pub const PARTIAL_ELEMENTS: u32 = 512;
}

/// One decision returned by every [`CommandSession`] call.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Decision {
    pub effect: Effect,
    pub reason: Reason,
    /// State after the decision.
    pub state: State,
    pub mode: Mode,
    pub session_id: u64,
    /// Current execution generation. Native work must re-check it at dispatch.
    pub generation: u64,
    /// `QueryElements`, `ReadFacts`, `PreparePayload`, `Transmit`.
    pub request_id: u64,
    /// `PrepareDispatch`, `Perform`, `Verify`, and action approvals.
    pub action_id: u64,
    /// `RequestApproval`.
    pub approval_id: u64,
    pub element_id: u64,
    /// Geometry revision `bounds` belong to.
    pub geometry_revision: u64,
    /// Call `poll` no later than this time, if set.
    pub deadline_ns: Option<u64>,
    pub bounds: Option<Rect>,
    pub intent: IntentKind,
    pub action: Option<ActionKind>,
    pub direction: Option<Direction>,
    /// [`cleanup`] bits.
    pub cleanup: u32,
    /// [`flags`] bits.
    pub flags: u32,
    pub candidate_count: u32,
    /// UTF-8 length of the text `copy_text` returns for this decision's ID.
    pub text_length: u32,
    pub capability: Option<Capability>,
}

/// How a native dispatch went, reported after `Perform`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum DispatchOutcome {
    /// The primitive was handed to the OS (successfully or with an error that
    /// may still have had an effect). Verification follows; never replay.
    Submitted = 1,
    /// Definitely not performed: the cancellation check failed or the API
    /// refused before any effect.
    NotPerformed = 2,
}

impl DispatchOutcome {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::Submitted),
            2 => Some(Self::NotPerformed),
            _ => None,
        }
    }
}

/// Where a request came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum RequestSource {
    Typed = 1,
    /// A final transcript. Partial speech never reaches the engine.
    Voice = 2,
}

impl RequestSource {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::Typed),
            2 => Some(Self::Voice),
            _ => None,
        }
    }
}

/// Physical or synthetic input observed while a session is active.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct InputEvent {
    pub kind: InputKind,
    pub destination: InputDestination,
    pub provenance: Provenance,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum InputKind {
    PointerMove = 1,
    PointerButton = 2,
    Scroll = 3,
    Key = 4,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum InputDestination {
    /// Swoop's own panel controls (Stop, Approve, Reject, text field).
    SwoopPanel = 1,
    Target = 2,
    OtherApplication = 3,
    Unknown = 4,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Provenance {
    Physical = 1,
    /// Positively identified as Swoop's own dispatched event.
    SelfGenerated = 2,
    /// Treated as physical: when in doubt, yield to the user.
    Unknown = 3,
}

impl InputKind {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::PointerMove,
            2 => Self::PointerButton,
            3 => Self::Scroll,
            4 => Self::Key,
            _ => return None,
        })
    }
}

impl InputDestination {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::SwoopPanel,
            2 => Self::Target,
            3 => Self::OtherApplication,
            4 => Self::Unknown,
            _ => return None,
        })
    }
}

impl Provenance {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::Physical,
            2 => Self::SelfGenerated,
            3 => Self::Unknown,
            _ => return None,
        })
    }
}

/// Timeouts and budgets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CommandConfig {
    pub idle_timeout_ns: u64,
    pub approval_timeout_ns: u64,
    pub verification_timeout_ns: u64,
    /// Bounded wait before re-querying evidence when no notification arrives.
    pub verification_requery_ns: u64,
    pub provider_timeout_ns: u64,
    /// Active execution per task, excluding time awaiting approval.
    pub task_budget_ns: u64,
    /// Longest push-to-talk hold. Not released by then: the draft is discarded.
    pub max_recording_ns: u64,
    /// After an explicit release, how long the final transcript may take.
    /// Not configurable through the C ABI (always the default there).
    pub voice_finalization_ns: u64,
    pub max_primitives: u32,
    pub max_model_requests: u32,
    /// Semantic queries per task, including re-resolution after changes.
    pub max_resolutions: u32,
}

const SECOND: u64 = 1_000_000_000;

impl Default for CommandConfig {
    fn default() -> Self {
        Self {
            idle_timeout_ns: 60 * SECOND,
            approval_timeout_ns: 30 * SECOND,
            verification_timeout_ns: 2 * SECOND,
            verification_requery_ns: SECOND / 4,
            provider_timeout_ns: 10 * SECOND,
            task_budget_ns: 30 * SECOND,
            max_recording_ns: 30 * SECOND,
            voice_finalization_ns: 5 * SECOND,
            max_primitives: 8,
            max_model_requests: 3,
            max_resolutions: 4,
        }
    }
}

impl CommandConfig {
    /// Checks every timeout and budget is in range.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] for a zero or over-hour timeout, a
    /// re-query interval longer than verification, or a budget out of range.
    pub fn validate(&self) -> Result<(), CommandError> {
        let times = [
            self.idle_timeout_ns,
            self.approval_timeout_ns,
            self.verification_timeout_ns,
            self.verification_requery_ns,
            self.provider_timeout_ns,
            self.task_budget_ns,
            self.max_recording_ns,
            self.voice_finalization_ns,
        ];
        if times.iter().any(|t| *t == 0 || *t > 3_600 * SECOND)
            || self.verification_requery_ns > self.verification_timeout_ns
            || self.max_primitives == 0
            || self.max_primitives > 64
            || self.max_model_requests > 16
            || self.max_resolutions == 0
            || self.max_resolutions > 16
        {
            return Err(CommandError::InvalidArgument(
                "invalid command configuration",
            ));
        }
        Ok(())
    }
}

/// Errors from [`CommandSession`]. Any error means the adapter called out of
/// order or supplied malformed data: stop the affected work. Data errors
/// cancel the task they belong to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CommandError {
    InvalidArgument(&'static str),
    InvalidState(&'static str),
}

impl fmt::Display for CommandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidArgument(what) => write!(f, "invalid argument: {what}"),
            Self::InvalidState(what) => write!(f, "invalid state: {what}"),
        }
    }
}

impl std::error::Error for CommandError {}
