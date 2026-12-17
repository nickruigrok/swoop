//! Swoop's portable decision engine.
//!
//! The engine makes deterministic decisions from typed events and injected
//! monotonic timestamps (nanoseconds relative to session start). It performs
//! no I/O, holds no platform objects, never sleeps and never calls back into
//! the host. A platform adapter submits events, performs the effects the
//! engine requests and reports results.
//!
//! The observation engine covers scope identity, capture lifecycle with
//! release-on-idle, changed-region accumulation per consumer, motion
//! classification and geometry transforms. The C ABI in [`ffi`] exposes the
//! same API to the macOS app. [`commands`] owns intent resolution and action policy.
//!
//! An [`Engine`] is not thread-safe through the C ABI. Exactly one serialized
//! owner (on macOS, one Swift actor) may call into a given instance.

pub mod capabilities;
pub mod capture;
pub mod commands;
pub mod ffi;
pub mod geometry;
pub mod observation;
pub mod session;

use std::fmt;

pub use capabilities::{Capabilities, Capability, CapabilityStatus};
pub use capture::{CaptureCommand, CaptureUpdate};
pub use geometry::{GeometryError, ObservationTransform, PixelRect, PointRect};
pub use observation::{
    AckResult, ConsumeOutcome, Consumer, DamageKind, FrameDecision, FrameDisposition, FrameInfo,
    FrameStatus, FullReason, MotionState, Observation, ObservationConfig, ObservationKind,
    ObservationStats,
};
pub use session::{EndReason, ScopeSpec};

use capture::CaptureLease;
use observation::{MAX_DAMAGE_INPUT, Observer};

/// Converts a count or length bounded by validation for a `u32` field,
/// saturating instead of wrapping.
pub(crate) fn saturating_u32(value: usize) -> u32 {
    u32::try_from(value).unwrap_or(u32::MAX)
}

/// Version of the C ABI in `include/swoop.h`. Bump on any layout or semantic change.
pub const ABI_VERSION: u32 = 4;

/// Errors returned by [`Engine`] operations. Any error means "stop acting":
/// the adapter must not continue the affected work.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EngineError {
    InvalidArgument(&'static str),
    InvalidState(&'static str),
    /// The request refers to an old scope or geometry revision.
    Stale,
    /// A required capability is not available.
    Unavailable,
    Geometry(GeometryError),
}

impl fmt::Display for EngineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidArgument(what) => write!(f, "invalid argument: {what}"),
            Self::InvalidState(what) => write!(f, "invalid state: {what}"),
            Self::Stale => f.write_str("stale scope or geometry revision"),
            Self::Unavailable => f.write_str("capability unavailable"),
            Self::Geometry(error) => write!(f, "geometry: {error}"),
        }
    }
}

impl std::error::Error for EngineError {}

impl From<GeometryError> for EngineError {
    fn from(error: GeometryError) -> Self {
        Self::Geometry(error)
    }
}

/// Engine configuration.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct EngineConfig {
    pub release_grace_ns: u64,
    pub observation: ObservationConfig,
}

impl Default for EngineConfig {
    fn default() -> Self {
        Self {
            release_grace_ns: capture::DEFAULT_RELEASE_GRACE_NS,
            observation: ObservationConfig::default(),
        }
    }
}

/// The decision engine for one session owner.
#[derive(Debug)]
pub struct Engine {
    capabilities: Capabilities,
    scope: Option<ScopeSpec>,
    observer: Observer,
    lease: CaptureLease,
    last_now_ns: u64,
}

impl Default for Engine {
    fn default() -> Self {
        Self::new(EngineConfig::default())
    }
}

impl Engine {
    #[must_use]
    pub fn new(config: EngineConfig) -> Self {
        Self {
            capabilities: Capabilities::default(),
            scope: None,
            observer: Observer::new(config.observation),
            lease: CaptureLease::new(config.release_grace_ns),
            last_now_ns: 0,
        }
    }

    fn advance_clock(&mut self, now_ns: u64) -> Result<(), EngineError> {
        if now_ns < self.last_now_ns {
            return Err(EngineError::InvalidArgument(
                "monotonic time moved backwards",
            ));
        }
        self.last_now_ns = now_ns;
        Ok(())
    }

    #[must_use]
    pub fn capabilities(&self) -> Capabilities {
        self.capabilities
    }

    /// Replaces the capability snapshot. Losing target selection ends the
    /// scope whether or not the stream runs: the selected target can no longer
    /// be trusted. Losing capture while the stream runs breaks the scope
    /// guarantee, so the scope ends and the stream stops.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidArgument`] if `now_ns` precedes an earlier call.
    pub fn set_capabilities(
        &mut self,
        capabilities: Capabilities,
        now_ns: u64,
    ) -> Result<CaptureUpdate, EngineError> {
        self.advance_clock(now_ns)?;
        self.capabilities = capabilities;
        let target_lost =
            self.scope.is_some() && !capabilities.get(Capability::TargetSelection).is_available();
        if target_lost || (!capabilities.can_capture() && self.lease.is_running()) {
            return Ok(self.end_scope_inner());
        }
        // The platform replaces its timer with the deadline from every update.
        // Keep the existing lease deadline, or stop now if it has expired.
        self.poll(now_ns)
    }

    #[must_use]
    pub fn scope(&self) -> Option<&ScopeSpec> {
        self.scope.as_ref()
    }

    #[must_use]
    pub fn stats(&self) -> ObservationStats {
        self.observer.stats
    }

    #[must_use]
    pub fn motion_state(&self) -> MotionState {
        self.observer.motion_state()
    }

    /// Starts a new scope. An existing scope ends first; the returned update
    /// stops its stream if one was running.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidArgument`] for a zero session or target ID or a
    /// clock that moved backwards, and [`EngineError::Geometry`] for an invalid
    /// transform.
    pub fn begin_scope(
        &mut self,
        spec: ScopeSpec,
        now_ns: u64,
    ) -> Result<CaptureUpdate, EngineError> {
        if spec.session_id == 0 || spec.target_id == 0 {
            return Err(EngineError::InvalidArgument(
                "session and target IDs must be non-zero",
            ));
        }
        spec.transform.validate()?;
        self.advance_clock(now_ns)?;
        let update = self.end_scope_inner();
        self.scope = Some(spec);
        Ok(update)
    }

    /// Records a new geometry revision (move, resize, scale or display change).
    /// Baselines, outstanding observations and the previous transform are invalidated.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidState`] without a scope, [`EngineError::Geometry`]
    /// for an invalid transform, and [`EngineError::InvalidArgument`] if the
    /// revision does not increase or the clock moved backwards.
    pub fn update_geometry(
        &mut self,
        geometry_revision: u64,
        transform: ObservationTransform,
        now_ns: u64,
    ) -> Result<(), EngineError> {
        transform.validate()?;
        let current = self
            .scope
            .as_ref()
            .ok_or(EngineError::InvalidState("no active scope"))?
            .geometry_revision;
        if geometry_revision <= current {
            return Err(EngineError::InvalidArgument(
                "geometry revision must increase",
            ));
        }
        self.advance_clock(now_ns)?;
        if let Some(scope) = self.scope.as_mut() {
            scope.geometry_revision = geometry_revision;
            scope.transform = transform;
        }
        self.observer
            .reset_for_new_geometry(FullReason::GeometryChanged);
        Ok(())
    }

    /// Ends the scope immediately: stops capture and invalidates every ticket.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidArgument`] if `now_ns` precedes an earlier call.
    pub fn end_scope(
        &mut self,
        _reason: EndReason,
        now_ns: u64,
    ) -> Result<CaptureUpdate, EngineError> {
        self.advance_clock(now_ns)?;
        Ok(self.end_scope_inner())
    }

    fn end_scope_inner(&mut self) -> CaptureUpdate {
        let update = self.lease.stop_now();
        self.observer.reset_scope();
        self.scope = None;
        update
    }

    /// Attaches `consumer` and starts capture if needed. If the release grace
    /// period already expired, the old stream is restarted
    /// ([`CaptureCommand::Restart`]) and consumers need a fresh full observation.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidState`] without a scope,
    /// [`EngineError::Unavailable`] without capture capabilities, and
    /// [`EngineError::InvalidArgument`] if the clock moved backwards.
    pub fn acquire_capture(
        &mut self,
        consumer: Consumer,
        now_ns: u64,
    ) -> Result<CaptureUpdate, EngineError> {
        if self.scope.is_none() {
            return Err(EngineError::InvalidState("no active scope"));
        }
        if !self.capabilities.can_capture() {
            return Err(EngineError::Unavailable);
        }
        self.advance_clock(now_ns)?;
        let was_holding = self.lease.holds(consumer);
        let update = self.lease.acquire(consumer, now_ns);
        if update.command == CaptureCommand::Restart {
            self.observer.capture_stopped();
        }
        if !was_holding {
            self.observer.attach(consumer);
        }
        Ok(update)
    }

    /// Detaches `consumer`. When no consumer remains the stream stops after the grace period.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidArgument`] if `now_ns` precedes an earlier call.
    pub fn release_capture(
        &mut self,
        consumer: Consumer,
        now_ns: u64,
    ) -> Result<CaptureUpdate, EngineError> {
        self.advance_clock(now_ns)?;
        let update = if self.lease.holds(consumer) {
            self.observer.detach(consumer);
            self.lease.release(consumer, now_ns)
        } else {
            // Releasing twice is harmless; still honor any expired deadline.
            self.lease.poll(now_ns)
        };
        if update.command == CaptureCommand::Stop {
            self.observer.capture_stopped();
        }
        Ok(update)
    }

    /// Processes expired deadlines.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidArgument`] if `now_ns` precedes an earlier call.
    pub fn poll(&mut self, now_ns: u64) -> Result<CaptureUpdate, EngineError> {
        self.advance_clock(now_ns)?;
        let update = self.lease.poll(now_ns);
        if update.command == CaptureCommand::Stop {
            self.observer.capture_stopped();
        }
        Ok(update)
    }

    /// Records one captured sample's metadata.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidArgument`] for too many damage rectangles or a
    /// frame from a newer geometry revision than the scope, and
    /// [`EngineError::Geometry`] for an invalid rectangle or frame size.
    pub fn submit_frame(
        &mut self,
        frame: &FrameInfo,
        damage: &[PixelRect],
    ) -> Result<FrameDecision, EngineError> {
        if damage.len() > MAX_DAMAGE_INPUT {
            return Err(EngineError::InvalidArgument("too many damage rectangles"));
        }
        for rect in damage {
            rect.validate()?;
        }
        if frame.pixel_width > geometry::MAX_DIMENSION
            || frame.pixel_height > geometry::MAX_DIMENSION
        {
            return Err(EngineError::Geometry(GeometryError::InvalidDimension));
        }
        let stale = FrameDecision {
            disposition: FrameDisposition::Stale,
            motion: self.observer.motion_state(),
            changed_regions: 0,
            changed_area: 0,
            flags: 0,
        };
        let Some(scope) = self.scope else {
            self.observer.stats.frames_stale += 1;
            return Ok(stale);
        };
        if frame.session_id != scope.session_id
            || frame.target_id != scope.target_id
            || !self.lease.is_running()
        {
            self.observer.stats.frames_stale += 1;
            return Ok(stale);
        }
        if frame.geometry_revision < scope.geometry_revision {
            // A late frame from the previous geometry: never applied, but its
            // sequence number still counts so it is not mistaken for a lost frame.
            self.observer.note_skipped_sequence(frame.sequence);
            self.observer.stats.frames_stale += 1;
            return Ok(stale);
        }
        if frame.geometry_revision > scope.geometry_revision {
            return Err(EngineError::InvalidArgument(
                "frame geometry revision is newer than the scope; update geometry first",
            ));
        }
        Ok(self.observer.submit(frame, damage, &scope.transform))
    }

    /// Returns the next observation for `consumer`. A `Regions` or `Full`
    /// observation must be acknowledged before another is delivered.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidState`] without a scope, and
    /// [`EngineError::InvalidArgument`] if the clock moved backwards.
    pub fn take_observation(
        &mut self,
        consumer: Consumer,
        now_ns: u64,
    ) -> Result<Observation, EngineError> {
        self.advance_clock(now_ns)?;
        let Some(scope) = self.scope else {
            return Err(EngineError::InvalidState("no active scope"));
        };
        Ok(self
            .observer
            .take(consumer, now_ns, scope.transform.content))
    }

    /// Acknowledges an observation. Unknown, duplicate or expired tickets are ignored.
    pub fn acknowledge(
        &mut self,
        consumer: Consumer,
        ticket: u64,
        outcome: ConsumeOutcome,
    ) -> AckResult {
        self.observer.acknowledge(consumer, ticket, outcome)
    }

    /// Maps a pixel rectangle to window points using the transform of exactly
    /// `geometry_revision`. Any other revision is stale.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidState`] without a scope, [`EngineError::Stale`]
    /// for any other revision, and [`EngineError::Geometry`] if the rectangle
    /// is invalid or outside the content.
    pub fn map_pixel_rect(
        &self,
        geometry_revision: u64,
        rect: &PixelRect,
    ) -> Result<PointRect, EngineError> {
        let scope = self
            .scope
            .as_ref()
            .ok_or(EngineError::InvalidState("no active scope"))?;
        if scope.geometry_revision != geometry_revision {
            return Err(EngineError::Stale);
        }
        Ok(scope.transform.pixel_rect_to_window(rect)?)
    }

    #[must_use]
    pub fn is_capturing(&self) -> bool {
        self.lease.is_running()
    }

    #[must_use]
    pub fn is_attached(&self, consumer: Consumer) -> bool {
        self.observer.is_attached(consumer)
    }
}
