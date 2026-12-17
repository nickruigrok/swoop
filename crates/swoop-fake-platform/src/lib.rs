//! A synthetic platform adapter for `swoop-core`.
//!
//! [`FakePlatform`] plays the role a native adapter (macOS today, possibly
//! Windows or Linux later) plays in production: it owns a fake capture stream,
//! assigns frame sequences, obeys the engine's capture commands and reports
//! capabilities. It has no native dependencies, so the same traces run on
//! every CI operating system and must produce identical outcomes.
//!
//! [`trace`] defines a small line-based format for synthetic events and the
//! decisions expected from the engine. Trace files live in `fixtures/`.

pub mod trace;

use swoop_core::{
    AckResult, Capabilities, Capability, CapabilityStatus, CaptureCommand, CaptureUpdate,
    ConsumeOutcome, Consumer, DamageKind, EndReason, Engine, EngineError, FrameDecision, FrameInfo,
    FrameStatus, Observation, ObservationTransform, PixelRect, PointRect, ScopeSpec,
};

/// Synthetic capability environments from the portability contract.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SyntheticEnvironment {
    /// Everything available.
    AllCapabilities,
    /// A window picker exists but no global coordinates or input observation.
    WindowPickerOnly,
    /// Accessibility-style semantics without any capture.
    SemanticOnly,
    /// Capture without semantics; damage metadata may be unknown.
    VisualOnly,
    /// Nothing desktop-related is available.
    NoDesktop,
}

impl SyntheticEnvironment {
    #[must_use]
    pub fn parse(name: &str) -> Option<Self> {
        Some(match name {
            "all" => Self::AllCapabilities,
            "window-picker-only" => Self::WindowPickerOnly,
            "semantic-only" => Self::SemanticOnly,
            "visual-only" => Self::VisualOnly,
            "none" => Self::NoDesktop,
            _ => return None,
        })
    }

    #[must_use]
    pub fn capabilities(self) -> Capabilities {
        use CapabilityStatus::{Available, Unsupported};
        let all = Capabilities::all(Available);
        match self {
            Self::AllCapabilities => all,
            Self::WindowPickerOnly => Capabilities::all(Unsupported)
                .with(Capability::TargetSelection, Available)
                .with(Capability::VisualCapture, Available),
            Self::SemanticOnly => Capabilities::all(Unsupported)
                .with(Capability::TargetSelection, Available)
                .with(Capability::SemanticAccess, Available)
                .with(Capability::OverlayPositioning, Available)
                .with(Capability::FocusTracking, Available)
                .with(Capability::TargetVerification, Available)
                .with(Capability::TakeoverDetection, Available)
                .with(Capability::NativeEffects, Available),
            Self::VisualOnly => Capabilities::all(Unsupported)
                .with(Capability::TargetSelection, Available)
                .with(Capability::VisualCapture, Available)
                .with(Capability::OverlayPositioning, Available),
            Self::NoDesktop => Capabilities::all(Unsupported),
        }
    }
}

/// Observable side effects of the fake adapter.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AdapterCounters {
    pub capture_starts: u64,
    pub capture_stops: u64,
    pub frames_delivered: u64,
    pub frames_not_captured: u64,
}

/// One frame as the fake capture source would produce it.
#[derive(Clone, Debug, PartialEq)]
pub struct SyntheticFrame {
    pub time_ns: u64,
    pub status: FrameStatus,
    pub damage: DamageKind,
    pub rects: Vec<PixelRect>,
    /// Samples lost before this one (sequence numbers skipped).
    pub lost_before: u64,
    /// Overrides the delivered pixel size (to simulate inconsistent metadata).
    pub pixel_size: Option<(u32, u32)>,
    /// Tag the frame with the previous geometry revision (a late frame).
    pub old_revision: bool,
}

impl SyntheticFrame {
    #[must_use]
    pub fn complete(time_ns: u64, rects: &[PixelRect]) -> Self {
        Self {
            time_ns,
            status: FrameStatus::Complete,
            damage: DamageKind::Known,
            rects: rects.to_vec(),
            lost_before: 0,
            pixel_size: None,
            old_revision: false,
        }
    }
}

/// The result of delivering a synthetic frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Delivery {
    /// The stream was not running, so the sample never existed.
    NotCaptured,
    Decided(FrameDecision),
}

/// A platform adapter with a fake capture stream and an injected clock.
#[derive(Debug)]
pub struct FakePlatform {
    engine: Engine,
    stream_running: bool,
    session_id: u64,
    target_id: u64,
    geometry_revision: u64,
    transform: Option<ObservationTransform>,
    next_sequence: u64,
    pub counters: AdapterCounters,
}

impl FakePlatform {
    /// A platform in `environment` with no target selected and time at zero.
    ///
    /// # Errors
    ///
    /// The engine's error if it rejects the environment's capabilities.
    pub fn new(environment: SyntheticEnvironment) -> Result<Self, EngineError> {
        let mut engine = Engine::default();
        engine.set_capabilities(environment.capabilities(), 0)?;
        Ok(Self {
            engine,
            stream_running: false,
            session_id: 0,
            target_id: 0,
            geometry_revision: 0,
            transform: None,
            next_sequence: 1,
            counters: AdapterCounters::default(),
        })
    }

    #[must_use]
    pub fn engine(&self) -> &Engine {
        &self.engine
    }

    #[must_use]
    pub fn is_streaming(&self) -> bool {
        self.stream_running
    }

    #[must_use]
    pub fn geometry_revision(&self) -> u64 {
        self.geometry_revision
    }

    fn apply(&mut self, update: CaptureUpdate) -> CaptureUpdate {
        match update.command {
            CaptureCommand::Start => {
                self.stream_running = true;
                self.counters.capture_starts += 1;
            }
            CaptureCommand::Stop => {
                self.stream_running = false;
                self.counters.capture_stops += 1;
            }
            CaptureCommand::Restart => {
                self.stream_running = true;
                self.counters.capture_stops += 1;
                self.counters.capture_starts += 1;
            }
            CaptureCommand::None => {}
        }
        update
    }

    /// Replaces the capabilities with the environment's.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn set_environment(
        &mut self,
        environment: SyntheticEnvironment,
        now: u64,
    ) -> Result<CaptureUpdate, EngineError> {
        let update = self
            .engine
            .set_capabilities(environment.capabilities(), now)?;
        Ok(self.apply(update))
    }

    /// The user selects a window. Each selection is a new session with a
    /// fresh, session-scoped target ID.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn select_target(
        &mut self,
        target_id: u64,
        transform: ObservationTransform,
        now: u64,
    ) -> Result<CaptureUpdate, EngineError> {
        let session_id = self.session_id + 1;
        let update = self.engine.begin_scope(
            ScopeSpec {
                session_id,
                target_id,
                geometry_revision: 1,
                transform,
            },
            now,
        )?;
        self.session_id = session_id;
        self.target_id = target_id;
        self.geometry_revision = 1;
        self.transform = Some(transform);
        Ok(self.apply(update))
    }

    /// Moves, resizes or rescales the selected window: a new geometry revision.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn change_geometry(
        &mut self,
        transform: ObservationTransform,
        now: u64,
    ) -> Result<(), EngineError> {
        let revision = self.geometry_revision + 1;
        self.engine.update_geometry(revision, transform, now)?;
        self.geometry_revision = revision;
        self.transform = Some(transform);
        Ok(())
    }

    /// Ends the scope, stopping the stream.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn end(&mut self, reason: EndReason, now: u64) -> Result<CaptureUpdate, EngineError> {
        let update = self.engine.end_scope(reason, now)?;
        Ok(self.apply(update))
    }

    /// Attaches `consumer`, starting the stream if needed.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn acquire(&mut self, consumer: Consumer, now: u64) -> Result<CaptureUpdate, EngineError> {
        let update = self.engine.acquire_capture(consumer, now)?;
        Ok(self.apply(update))
    }

    /// Detaches `consumer`; the stream stops after the grace period.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn release(&mut self, consumer: Consumer, now: u64) -> Result<CaptureUpdate, EngineError> {
        let update = self.engine.release_capture(consumer, now)?;
        Ok(self.apply(update))
    }

    /// Processes expired deadlines.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn poll(&mut self, now: u64) -> Result<CaptureUpdate, EngineError> {
        let update = self.engine.poll(now)?;
        Ok(self.apply(update))
    }

    /// Produces a sample from the fake stream. Nothing is produced while the
    /// stream is stopped.
    ///
    /// # Errors
    ///
    /// [`EngineError::InvalidState`] without a target, or the engine's error
    /// for a frame it rejects.
    pub fn deliver(&mut self, frame: &SyntheticFrame) -> Result<Delivery, EngineError> {
        if !self.stream_running {
            self.counters.frames_not_captured += 1;
            return Ok(Delivery::NotCaptured);
        }
        let transform = self
            .transform
            .ok_or(EngineError::InvalidState("no target"))?;
        self.next_sequence += frame.lost_before;
        let sequence = self.next_sequence;
        self.next_sequence += 1;
        let (pixel_width, pixel_height) = frame
            .pixel_size
            .unwrap_or((transform.image_width, transform.image_height));
        let revision = if frame.old_revision {
            self.geometry_revision.saturating_sub(1)
        } else {
            self.geometry_revision
        };
        let info = FrameInfo {
            sequence,
            capture_time_ns: frame.time_ns,
            session_id: self.session_id,
            target_id: self.target_id,
            geometry_revision: revision,
            pixel_width,
            pixel_height,
            status: frame.status,
            damage: frame.damage,
        };
        self.counters.frames_delivered += 1;
        Ok(Delivery::Decided(
            self.engine.submit_frame(&info, &frame.rects)?,
        ))
    }

    /// Takes the next observation for `consumer`.
    ///
    /// # Errors
    ///
    /// The engine's error for an invalid argument or state, or a clock that
    /// moved backwards.
    pub fn take(&mut self, consumer: Consumer, now: u64) -> Result<Observation, EngineError> {
        self.engine.take_observation(consumer, now)
    }

    pub fn acknowledge(
        &mut self,
        consumer: Consumer,
        ticket: u64,
        outcome: ConsumeOutcome,
    ) -> AckResult {
        self.engine.acknowledge(consumer, ticket, outcome)
    }

    /// Maps a pixel rectangle at `revision` to window points.
    ///
    /// # Errors
    ///
    /// [`EngineError::Stale`] for another revision, or the engine's error for
    /// an invalid rectangle or state.
    pub fn map(&self, revision: u64, rect: &PixelRect) -> Result<PointRect, EngineError> {
        self.engine.map_pixel_rect(revision, rect)
    }
}
