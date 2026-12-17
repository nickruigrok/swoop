//! Platform capability snapshots.
//!
//! Adapters report what the current platform and permissions allow. The core
//! uses only these facts, never an operating-system label, so equivalent
//! capabilities produce identical decisions on every platform.

/// Availability of one capability. Only `Available` enables use.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u8)]
pub enum CapabilityStatus {
    Available = 0,
    PermissionRequired = 1,
    Denied = 2,
    #[default]
    Unsupported = 3,
    TemporarilyUnavailable = 4,
}

impl CapabilityStatus {
    #[must_use]
    pub fn from_raw(raw: u8) -> Option<Self> {
        Some(match raw {
            0 => Self::Available,
            1 => Self::PermissionRequired,
            2 => Self::Denied,
            3 => Self::Unsupported,
            4 => Self::TemporarilyUnavailable,
            _ => return None,
        })
    }

    #[must_use]
    pub fn is_available(self) -> bool {
        self == Self::Available
    }
}

/// Capability slots. The numeric values are ABI slot indices.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(usize)]
pub enum Capability {
    TargetSelection = 0,
    SemanticAccess = 1,
    VisualCapture = 2,
    OverlayPositioning = 3,
    FocusTracking = 4,
    TargetVerification = 5,
    TakeoverDetection = 6,
    NativeEffects = 7,
    LocalTranscription = 8,
    TalkShortcut = 9,
    CredentialStorage = 10,
}

/// Number of capability slots in the ABI. Unused slots must be `Unsupported`.
pub const CAPABILITY_SLOTS: usize = 16;
/// Number of slots currently assigned.
pub const CAPABILITY_COUNT: usize = 11;

/// One snapshot of every capability. Everything starts `Unsupported` until
/// the adapter reports otherwise.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Capabilities {
    statuses: [CapabilityStatus; CAPABILITY_COUNT],
}

impl Capabilities {
    #[must_use]
    pub fn all(status: CapabilityStatus) -> Self {
        Self {
            statuses: [status; CAPABILITY_COUNT],
        }
    }

    #[must_use]
    pub fn get(&self, capability: Capability) -> CapabilityStatus {
        self.statuses[capability as usize]
    }

    pub fn set(&mut self, capability: Capability, status: CapabilityStatus) {
        self.statuses[capability as usize] = status;
    }

    #[must_use]
    pub fn with(mut self, capability: Capability, status: CapabilityStatus) -> Self {
        self.set(capability, status);
        self
    }

    /// Parses ABI slots. Unknown status values or a non-`Unsupported` value in
    /// an unassigned slot are rejected.
    #[must_use]
    pub fn from_slots(slots: &[u8; CAPABILITY_SLOTS]) -> Option<Self> {
        let mut caps = Self::default();
        for (index, raw) in slots.iter().enumerate() {
            let status = CapabilityStatus::from_raw(*raw)?;
            if index < CAPABILITY_COUNT {
                caps.statuses[index] = status;
            } else if status != CapabilityStatus::Unsupported {
                return None;
            }
        }
        Some(caps)
    }

    /// Scoped visual capture can run.
    #[must_use]
    pub fn can_capture(&self) -> bool {
        self.get(Capability::TargetSelection).is_available()
            && self.get(Capability::VisualCapture).is_available()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_is_conservative() {
        let caps = Capabilities::default();
        assert!(!caps.can_capture());
        assert_eq!(
            caps.get(Capability::VisualCapture),
            CapabilityStatus::Unsupported
        );
    }

    #[test]
    fn slots_round_trip_and_reject_unknown_values() {
        let mut slots = [CapabilityStatus::Unsupported as u8; CAPABILITY_SLOTS];
        slots[Capability::TargetSelection as usize] = 0;
        slots[Capability::VisualCapture as usize] = 0;
        let caps = Capabilities::from_slots(&slots).unwrap();
        assert!(caps.can_capture());
        slots[3] = 9;
        assert!(Capabilities::from_slots(&slots).is_none());
        slots[3] = 3;
        slots[CAPABILITY_SLOTS - 1] = 0;
        assert!(
            Capabilities::from_slots(&slots).is_none(),
            "reserved slot must stay unsupported"
        );
    }
}
