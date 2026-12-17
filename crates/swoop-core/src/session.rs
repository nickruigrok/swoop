//! Scope identity: which session, target and geometry revision work belongs to.

use crate::geometry::ObservationTransform;

/// A user-authorized observation scope: one selected window in one session.
///
/// `session_id` and `target_id` are opaque, session-scoped identifiers chosen
/// by the adapter. They must never be derived solely from a process ID, title
/// or recyclable OS handle.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ScopeSpec {
    pub session_id: u64,
    pub target_id: u64,
    pub geometry_revision: u64,
    pub transform: ObservationTransform,
}

/// Why a scope ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum EndReason {
    UserStop = 1,
    TargetLost = 2,
    CaptureLost = 3,
    PermissionRevoked = 4,
    /// The screen locked or the user's login session became inactive.
    ScreenLocked = 5,
    Quit = 6,
    TargetChanged = 7,
    /// The system or its displays went to sleep.
    SystemSleep = 8,
}

impl EndReason {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::UserStop,
            2 => Self::TargetLost,
            3 => Self::CaptureLost,
            4 => Self::PermissionRevoked,
            5 => Self::ScreenLocked,
            6 => Self::Quit,
            7 => Self::TargetChanged,
            8 => Self::SystemSleep,
            _ => return None,
        })
    }
}
