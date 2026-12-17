//! Changed-region accumulation and observation scheduling.
//!
//! The adapter reports every captured sample's metadata. The engine keeps, per
//! attached consumer, an acknowledged baseline and the damage that consumer has
//! not seen yet. Frames can be skipped freely: damage keeps accumulating while
//! only the newest pixels are retained by the adapter. When a consumer takes an
//! observation it receives a snapshot of its accumulated damage bound to the
//! newest complete frame; changes that arrive while it is processing are kept
//! separately, so acknowledging the snapshot never erases them.

use std::collections::VecDeque;

use crate::geometry::{ObservationTransform, PixelRect, union_area};
use crate::saturating_u32;

/// Maximum regions retained per consumer after merging.
pub const MAX_REGIONS: usize = 16;
/// Above this many input rectangles in one frame the whole content is used as
/// a conservative candidate instead of merging individually.
pub const MAX_PRECISE_DAMAGE_RECTS: usize = 64;
/// Hard limit on damage rectangles accepted in one call.
pub const MAX_DAMAGE_INPUT: usize = 4096;

/// Status of one captured sample, mirroring the states capture APIs report.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum FrameStatus {
    /// New, fully rendered pixels.
    Complete = 1,
    /// Nothing changed since the previous sample; no new pixels.
    Idle = 2,
    /// The sample contains no usable content.
    Blank = 3,
    /// Capture is paused (for example the window is hidden).
    Suspended = 4,
    /// First sample after the stream started.
    Started = 5,
    /// The stream stopped producing samples.
    Stopped = 6,
}

impl FrameStatus {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::Complete,
            2 => Self::Idle,
            3 => Self::Blank,
            4 => Self::Suspended,
            5 => Self::Started,
            6 => Self::Stopped,
            _ => return None,
        })
    }
}

/// How much the adapter knows about what changed in a sample.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum DamageKind {
    /// The supplied rectangles are the complete set of changes (possibly none).
    Known = 1,
    /// Change metadata is missing or untrustworthy.
    Unknown = 2,
    /// Everything changed.
    Full = 3,
}

impl DamageKind {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        Some(match raw {
            1 => Self::Known,
            2 => Self::Unknown,
            3 => Self::Full,
            _ => return None,
        })
    }
}

/// Metadata for one captured sample. Pixels never cross into the engine.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameInfo {
    pub sequence: u64,
    pub capture_time_ns: u64,
    pub session_id: u64,
    pub target_id: u64,
    pub geometry_revision: u64,
    pub pixel_width: u32,
    pub pixel_height: u32,
    pub status: FrameStatus,
    pub damage: DamageKind,
}

/// What happened to a submitted frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum FrameDisposition {
    /// Changes were accumulated for attached consumers.
    Accepted = 1,
    /// A complete frame with no changes.
    Unchanged = 2,
    /// An idle sample. Pending work is untouched.
    Idle = 3,
    /// Continuity was lost. Consumers need a fresh full observation.
    Discontinuity = 4,
    /// The frame belongs to an old scope, revision or sequence and was ignored.
    Stale = 5,
}

/// Bit flags attached to a [`FrameDecision`].
pub mod frame_flags {
    pub const FULL_REFRESH_REQUIRED: u32 = 1 << 0;
    pub const UNKNOWN_DAMAGE: u32 = 1 << 1;
    pub const SEQUENCE_GAP: u32 = 1 << 2;
    pub const CONSERVATIVE_FULL: u32 = 1 << 3;
    pub const GEOMETRY_MISMATCH: u32 = 1 << 4;
}

/// Whether content is moving (scrolling, animation) or still.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum MotionState {
    Still = 0,
    Moving = 1,
}

/// The engine's decision for one submitted frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameDecision {
    pub disposition: FrameDisposition,
    pub motion: MotionState,
    /// Rectangles this frame contributed after clipping (1 for a full frame).
    pub changed_regions: u32,
    /// Changed area in image pixels, counting overlaps once.
    pub changed_area: u64,
    /// See [`frame_flags`].
    pub flags: u32,
}

impl FrameDecision {
    fn simple(disposition: FrameDisposition, motion: MotionState, flags: u32) -> Self {
        Self {
            disposition,
            motion,
            changed_regions: 0,
            changed_area: 0,
            flags,
        }
    }
}

/// Consumers that maintain their own baseline. Only these two exist in v1.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Consumer {
    /// Local verification. Never deferred by motion: the exact action target
    /// stays high priority even while content moves.
    Verifier = 0,
    /// Model-style consumer. Intermediate updates are suppressed during motion.
    Model = 1,
}

pub const CONSUMER_COUNT: usize = 2;

impl Consumer {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            0 => Some(Self::Verifier),
            1 => Some(Self::Model),
            _ => None,
        }
    }

    pub(crate) fn index(self) -> usize {
        self as usize
    }
}

/// What a consumer receives from [`crate::Engine::take_observation`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ObservationKind {
    /// No complete frame is available yet.
    NothingAvailable = 0,
    /// Nothing changed since the acknowledged baseline: reuse it.
    Unchanged = 1,
    /// Process the listed changed regions of the newest frame.
    Regions = 2,
    /// Process the whole content of the newest frame.
    Full = 3,
    /// The previous observation has not been acknowledged yet.
    Busy = 4,
    /// Suppressed while content moves. Retry at `retry_at_ns`.
    Deferred = 5,
    /// The consumer is not attached (it does not hold the capture).
    Detached = 6,
}

/// Why a full observation is required.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum FullReason {
    None = 0,
    /// No acknowledged baseline exists for this scope.
    Baseline = 1,
    /// Too many changes to track individually.
    ManyChanges = 2,
    /// Change metadata was missing; compare locally against the baseline.
    UnknownDamage = 3,
    /// Frames were lost, or capture paused or restarted.
    Discontinuity = 4,
    /// The window moved, resized or changed scale.
    GeometryChanged = 5,
}

/// One delivered (or withheld) observation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Observation {
    pub kind: ObservationKind,
    pub full_reason: FullReason,
    /// Non-zero only for `Regions` and `Full`. Pass it back to acknowledge.
    pub ticket: u64,
    pub frame_sequence: u64,
    pub frame_time_ns: u64,
    pub retry_at_ns: Option<u64>,
    /// Changed regions for `Regions`, the content rectangle for `Full`.
    pub regions: Vec<PixelRect>,
}

impl Observation {
    fn withheld(kind: ObservationKind) -> Self {
        Self {
            kind,
            full_reason: FullReason::None,
            ticket: 0,
            frame_sequence: 0,
            frame_time_ns: 0,
            retry_at_ns: None,
            regions: Vec::new(),
        }
    }
}

/// Outcome a consumer reports for an observation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ConsumeOutcome {
    Processed = 1,
    Failed = 2,
}

impl ConsumeOutcome {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::Processed),
            2 => Some(Self::Failed),
            _ => None,
        }
    }
}

/// Result of acknowledging an observation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum AckResult {
    /// The snapshot is consumed; only it was cleared.
    Accepted = 1,
    /// Processing failed; the snapshot's changes were merged back.
    Requeued = 2,
    /// Unknown, duplicate or expired ticket. Nothing changed.
    Ignored = 3,
}

/// Counters for diagnostics. Never contain content.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ObservationStats {
    pub frames_complete: u64,
    pub frames_idle: u64,
    pub frames_stale: u64,
    pub discontinuities: u64,
    pub observations_delivered: u64,
    pub observations_unchanged: u64,
    pub observations_deferred: u64,
    pub acknowledgements_ignored: u64,
}

/// Bounded set of changed regions, merged so it never exceeds [`MAX_REGIONS`].
///
/// Invariant: the union of `regions` covers every rectangle ever added, and
/// regions never overlap each other.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DamageSet {
    regions: Vec<PixelRect>,
    full: bool,
}

impl DamageSet {
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        !self.full && self.regions.is_empty()
    }

    #[must_use]
    pub fn is_full(&self) -> bool {
        self.full
    }

    #[must_use]
    pub fn regions(&self) -> &[PixelRect] {
        &self.regions
    }

    pub fn mark_full(&mut self) {
        self.full = true;
        self.regions.clear();
    }

    pub fn clear(&mut self) {
        self.full = false;
        self.regions.clear();
    }

    /// Adds one rectangle, merging overlaps and keeping the region count bounded.
    pub fn add(&mut self, rect: PixelRect) {
        if self.full || rect.is_empty() {
            return;
        }
        self.insert_absorbing(rect);
        while self.regions.len() > MAX_REGIONS {
            self.merge_cheapest_pair();
        }
        self.regions
            .sort_unstable_by_key(|r| (r.y, r.x, r.width, r.height));
    }

    /// Adds every region of `other` (or marks full if `other` is full).
    pub fn merge(&mut self, other: &DamageSet) {
        if other.full {
            self.mark_full();
            return;
        }
        for rect in &other.regions {
            self.add(*rect);
        }
    }

    /// True if every pixel of `rect` is covered.
    #[must_use]
    pub fn covers(&self, rect: &PixelRect) -> bool {
        if self.full || rect.is_empty() {
            return true;
        }
        let parts: Vec<PixelRect> = self
            .regions
            .iter()
            .filter_map(|r| r.intersection(rect))
            .collect();
        union_area(&parts) == rect.area()
    }

    fn insert_absorbing(&mut self, rect: PixelRect) {
        let mut merged = rect;
        loop {
            let before = self.regions.len();
            let mut index = 0;
            while index < self.regions.len() {
                if self.regions[index].overlaps(&merged) {
                    let other = self.regions.swap_remove(index);
                    merged = merged.bounding_union(&other);
                } else {
                    index += 1;
                }
            }
            if self.regions.len() == before {
                break;
            }
        }
        self.regions.push(merged);
    }

    /// Merges the pair whose bounding box adds the least uncovered area.
    fn merge_cheapest_pair(&mut self) {
        let mut best: Option<(u64, usize, usize)> = None;
        for i in 0..self.regions.len() {
            for j in (i + 1)..self.regions.len() {
                let a = self.regions[i];
                let b = self.regions[j];
                let added = a
                    .bounding_union(&b)
                    .area()
                    .saturating_sub(a.area() + b.area());
                if best.is_none_or(|(cost, _, _)| added < cost) {
                    best = Some((added, i, j));
                }
            }
        }
        if let Some((_, i, j)) = best {
            let b = self.regions.swap_remove(j);
            let a = self.regions.swap_remove(i);
            self.insert_absorbing(a.bounding_union(&b));
        }
    }
}

/// Tunable thresholds for observation decisions.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ObservationConfig {
    /// Quiet period after which motion counts as settled.
    pub motion_settle_ns: u64,
    /// During continuous motion, a deferred consumer is reassessed this often.
    pub motion_reassess_ns: u64,
    /// Window in which sizeable updates are counted.
    pub motion_window_ns: u64,
    /// Number of sizeable updates within the window that indicates motion.
    pub motion_sizeable_updates: usize,
    /// A sizeable update covers at least this many logical square points...
    pub sizeable_points_squared: f64,
    /// ...or this fraction (in basis points) of the window, whichever is smaller.
    pub sizeable_window_basis_points: u64,
    /// Changed fraction of one frame (in basis points) that indicates motion.
    pub large_change_basis_points: u64,
}

impl Default for ObservationConfig {
    fn default() -> Self {
        Self {
            motion_settle_ns: 100_000_000,
            motion_reassess_ns: 500_000_000,
            motion_window_ns: 500_000_000,
            motion_sizeable_updates: 4,
            sizeable_points_squared: 10_000.0,
            sizeable_window_basis_points: 100,
            large_change_basis_points: 2_500,
        }
    }
}

#[derive(Debug, Default)]
struct MotionTracker {
    sizeable_times: VecDeque<u64>,
    last_change_ns: Option<u64>,
    moving_since_ns: Option<u64>,
}

impl MotionTracker {
    fn record(
        &mut self,
        time: u64,
        changed: u64,
        content_area: u64,
        sizeable: u64,
        config: &ObservationConfig,
    ) {
        if changed == 0 {
            return;
        }
        let large = changed.saturating_mul(10_000)
            >= content_area.saturating_mul(config.large_change_basis_points);
        // Tiny animations still contribute damage but cannot prolong a scroll.
        if !large && changed < sizeable {
            return;
        }
        self.last_change_ns = Some(time);
        if changed >= sizeable {
            self.sizeable_times.push_back(time);
            while self
                .sizeable_times
                .front()
                .is_some_and(|t| time.saturating_sub(*t) >= config.motion_window_ns)
            {
                self.sizeable_times.pop_front();
            }
            while self.sizeable_times.len() > config.motion_sizeable_updates {
                self.sizeable_times.pop_front();
            }
        }
        let busy = self.sizeable_times.len() >= config.motion_sizeable_updates;
        if (large || busy) && self.moving_since_ns.is_none() {
            self.moving_since_ns = Some(time);
        }
    }

    /// Clears motion once the settle period passed. A deadline reached exactly
    /// at its timestamp counts as expired.
    fn settle(&mut self, now: u64, config: &ObservationConfig) {
        if let (Some(_), Some(last)) = (self.moving_since_ns, self.last_change_ns)
            && now >= last.saturating_add(config.motion_settle_ns)
        {
            self.moving_since_ns = None;
            self.sizeable_times.clear();
        }
    }

    fn state(&self) -> MotionState {
        if self.moving_since_ns.is_some() {
            MotionState::Moving
        } else {
            MotionState::Still
        }
    }

    fn settle_at(&self, config: &ObservationConfig) -> Option<u64> {
        self.moving_since_ns?;
        self.last_change_ns
            .map(|t| t.saturating_add(config.motion_settle_ns))
    }
}

#[derive(Clone, Debug)]
struct InFlight {
    ticket: u64,
    damage: DamageSet,
    full_reason: FullReason,
}

#[derive(Clone, Debug)]
struct ConsumerState {
    attached: bool,
    baseline_valid: bool,
    full_reason: FullReason,
    pending: DamageSet,
    pending_unknown: bool,
    in_flight: Option<InFlight>,
    motion_window_start: Option<u64>,
}

impl ConsumerState {
    const fn detached() -> Self {
        Self {
            attached: false,
            baseline_valid: false,
            full_reason: FullReason::None,
            pending: DamageSet {
                regions: Vec::new(),
                full: false,
            },
            pending_unknown: false,
            in_flight: None,
            motion_window_start: None,
        }
    }

    fn require_full(&mut self, reason: FullReason) {
        if self.full_reason == FullReason::None {
            self.full_reason = reason;
        }
    }
}

#[derive(Clone, Copy, Debug)]
struct FrameRef {
    sequence: u64,
    time_ns: u64,
}

/// One complete frame's damage, clipped to the content rectangle.
#[derive(Debug)]
struct ClippedDamage {
    /// `None` when the whole content counts as changed.
    rects: Option<Vec<PixelRect>>,
    /// The damage was unknown: a conservative full candidate, not motion.
    unknown: bool,
    /// [`frame_flags`] describing how the damage was treated.
    flags: u32,
}

impl ClippedDamage {
    fn new(kind: DamageKind, damage: &[PixelRect], content: &PixelRect) -> Self {
        let (rects, unknown, flags) = match kind {
            DamageKind::Known if damage.len() > MAX_PRECISE_DAMAGE_RECTS => {
                (None, false, frame_flags::CONSERVATIVE_FULL)
            }
            DamageKind::Known => (
                Some(
                    damage
                        .iter()
                        .filter_map(|r| r.intersection(content))
                        .collect(),
                ),
                false,
                0,
            ),
            DamageKind::Unknown => (None, true, frame_flags::UNKNOWN_DAMAGE),
            DamageKind::Full => (None, false, 0),
        };
        Self {
            rects,
            unknown,
            flags,
        }
    }
}

/// Observation state for one scope (target and geometry revision).
#[derive(Debug)]
pub(crate) struct Observer {
    config: ObservationConfig,
    consumers: [ConsumerState; CONSUMER_COUNT],
    newest: Option<FrameRef>,
    last_sequence: Option<u64>,
    last_capture_time: Option<u64>,
    motion: MotionTracker,
    next_ticket: u64,
    pub(crate) stats: ObservationStats,
}

impl Observer {
    pub(crate) fn new(config: ObservationConfig) -> Self {
        Self {
            config,
            consumers: [ConsumerState::detached(), ConsumerState::detached()],
            newest: None,
            last_sequence: None,
            last_capture_time: None,
            motion: MotionTracker::default(),
            next_ticket: 1,
            stats: ObservationStats::default(),
        }
    }

    /// Forgets everything tied to the previous scope or geometry revision.
    /// Outstanding tickets become invalid, so late acknowledgements are ignored.
    pub(crate) fn reset_for_new_geometry(&mut self, reason: FullReason) {
        for consumer in &mut self.consumers {
            if consumer.attached {
                consumer.baseline_valid = false;
                consumer.pending.clear();
                consumer.pending_unknown = false;
                consumer.in_flight = None;
                consumer.motion_window_start = None;
                consumer.full_reason = FullReason::None;
                consumer.require_full(reason);
            }
        }
        self.newest = None;
        self.motion = MotionTracker::default();
    }

    /// Detaches every consumer and forgets scope state. Sequence tracking is
    /// kept so frames from before the reset stay stale.
    pub(crate) fn detach_all(&mut self) {
        for consumer in &mut self.consumers {
            *consumer = ConsumerState::detached();
        }
        self.newest = None;
        self.motion = MotionTracker::default();
    }

    /// Starts a new scope: no frame history at all.
    pub(crate) fn reset_scope(&mut self) {
        self.detach_all();
        self.last_sequence = None;
        self.last_capture_time = None;
    }

    pub(crate) fn attach(&mut self, consumer: Consumer) {
        let state = &mut self.consumers[consumer.index()];
        *state = ConsumerState::detached();
        state.attached = true;
        state.require_full(FullReason::Baseline);
    }

    pub(crate) fn detach(&mut self, consumer: Consumer) {
        self.consumers[consumer.index()] = ConsumerState::detached();
    }

    pub(crate) fn is_attached(&self, consumer: Consumer) -> bool {
        self.consumers[consumer.index()].attached
    }

    /// The capture stream stopped: no current pixels remain.
    pub(crate) fn capture_stopped(&mut self) {
        self.newest = None;
        for consumer in &mut self.consumers {
            if consumer.attached {
                consumer.require_full(FullReason::Discontinuity);
            }
        }
    }

    fn require_full_all(&mut self, reason: FullReason) {
        for consumer in &mut self.consumers {
            if consumer.attached {
                consumer.require_full(reason);
            }
        }
    }

    pub(crate) fn motion_state(&self) -> MotionState {
        self.motion.state()
    }

    /// Validates and records one frame. `revision` and `transform` describe the
    /// current scope; the caller has already matched session and target.
    pub(crate) fn submit(
        &mut self,
        frame: &FrameInfo,
        damage: &[PixelRect],
        transform: &ObservationTransform,
    ) -> FrameDecision {
        if self.is_out_of_order(frame) {
            self.stats.frames_stale += 1;
            return FrameDecision::simple(FrameDisposition::Stale, self.motion.state(), 0);
        }
        let gap = self
            .last_sequence
            .is_some_and(|last| frame.sequence > last.saturating_add(1));
        self.last_sequence = Some(frame.sequence);
        self.last_capture_time = Some(frame.capture_time_ns);
        self.motion.settle(frame.capture_time_ns, &self.config);

        let mut flags = 0;
        if gap {
            flags |= frame_flags::SEQUENCE_GAP | frame_flags::FULL_REFRESH_REQUIRED;
        }
        if let Some(decision) = self.submit_without_content(frame.status, gap, flags) {
            return decision;
        }

        self.stats.frames_complete += 1;
        if frame.pixel_width != transform.image_width
            || frame.pixel_height != transform.image_height
        {
            // Pixels do not match the scope's transform: never apply them.
            self.discontinuity();
            return FrameDecision::simple(
                FrameDisposition::Discontinuity,
                self.motion.state(),
                flags | frame_flags::FULL_REFRESH_REQUIRED | frame_flags::GEOMETRY_MISMATCH,
            );
        }

        // Motion needs a continuous predecessor: the first frame of a run or
        // a frame after lost samples is a full candidate, not movement.
        let continuous = self.newest.is_some() && !gap;
        self.newest = Some(FrameRef {
            sequence: frame.sequence,
            time_ns: frame.capture_time_ns,
        });
        if gap {
            self.stats.discontinuities += 1;
            self.require_full_all(FullReason::Discontinuity);
        }

        let content = transform.content;
        let clipped = ClippedDamage::new(frame.damage, damage, &content);
        flags |= clipped.flags;
        let (changed_regions, changed_area) = match &clipped.rects {
            Some(rects) => (saturating_u32(rects.len()), union_area(rects)),
            None => (1, content.area()),
        };
        self.accumulate(&clipped);

        // Unknown damage is a conservative full candidate, not evidence of motion.
        if continuous && !clipped.unknown {
            let sizeable = transform
                .points_squared_to_pixels(self.config.sizeable_points_squared)
                .min(content.area() * self.config.sizeable_window_basis_points / 10_000)
                .max(1);
            self.motion.record(
                frame.capture_time_ns,
                changed_area,
                content.area(),
                sizeable,
                &self.config,
            );
        }

        let disposition = if gap {
            FrameDisposition::Discontinuity
        } else if changed_area == 0 {
            FrameDisposition::Unchanged
        } else {
            FrameDisposition::Accepted
        };
        FrameDecision {
            disposition,
            motion: self.motion.state(),
            changed_regions,
            changed_area,
            flags,
        }
    }

    /// A frame that repeats or precedes the last accepted sequence or time.
    fn is_out_of_order(&self, frame: &FrameInfo) -> bool {
        self.last_sequence
            .is_some_and(|last| frame.sequence <= last)
            || self
                .last_capture_time
                .is_some_and(|last| frame.capture_time_ns < last)
    }

    /// Decides a frame that carries no new content, or returns `None` for a
    /// complete frame.
    fn submit_without_content(
        &mut self,
        status: FrameStatus,
        gap: bool,
        flags: u32,
    ) -> Option<FrameDecision> {
        match status {
            FrameStatus::Idle => {
                self.stats.frames_idle += 1;
                if gap {
                    // Lost samples may have carried changes; the retained pixels
                    // can no longer be trusted as current.
                    self.discontinuity();
                    return Some(FrameDecision::simple(
                        FrameDisposition::Discontinuity,
                        self.motion.state(),
                        flags,
                    ));
                }
                Some(FrameDecision::simple(
                    FrameDisposition::Idle,
                    self.motion.state(),
                    0,
                ))
            }
            FrameStatus::Blank
            | FrameStatus::Suspended
            | FrameStatus::Started
            | FrameStatus::Stopped => {
                self.discontinuity();
                Some(FrameDecision::simple(
                    FrameDisposition::Discontinuity,
                    self.motion.state(),
                    flags | frame_flags::FULL_REFRESH_REQUIRED,
                ))
            }
            FrameStatus::Complete => None,
        }
    }

    /// Adds one frame's damage to every attached consumer's pending set.
    fn accumulate(&mut self, clipped: &ClippedDamage) {
        for consumer in self.consumers.iter_mut().filter(|c| c.attached) {
            match &clipped.rects {
                Some(rects) => rects.iter().for_each(|r| consumer.pending.add(*r)),
                None => consumer.pending.mark_full(),
            }
            consumer.pending_unknown |= clipped.unknown;
        }
    }

    /// Records a sequence number that was rejected for a reason other than
    /// ordering, so the next frame is not treated as following lost samples.
    /// Samples lost before this one still break continuity: they may have
    /// carried current changes, so every consumer needs a full observation.
    pub(crate) fn note_skipped_sequence(&mut self, sequence: u64) {
        let Some(last) = self.last_sequence else {
            self.last_sequence = Some(sequence);
            return;
        };
        if sequence <= last {
            return;
        }
        self.last_sequence = Some(sequence);
        if sequence > last.saturating_add(1) {
            self.discontinuity();
        }
    }

    fn discontinuity(&mut self) {
        self.stats.discontinuities += 1;
        self.newest = None;
        self.require_full_all(FullReason::Discontinuity);
    }

    pub(crate) fn take(&mut self, consumer: Consumer, now: u64, content: PixelRect) -> Observation {
        self.motion.settle(now, &self.config);
        let index = consumer.index();
        {
            let state = &self.consumers[index];
            if !state.attached {
                return Observation::withheld(ObservationKind::Detached);
            }
            if state.in_flight.is_some() {
                return Observation::withheld(ObservationKind::Busy);
            }
        }
        let Some(newest) = self.newest else {
            return Observation::withheld(ObservationKind::NothingAvailable);
        };

        let state = &self.consumers[index];
        let needs_full = !state.baseline_valid || state.full_reason != FullReason::None;
        if !needs_full && state.pending.is_empty() {
            self.stats.observations_unchanged += 1;
            let mut observation = Observation::withheld(ObservationKind::Unchanged);
            observation.frame_sequence = newest.sequence;
            observation.frame_time_ns = newest.time_ns;
            return observation;
        }

        if consumer == Consumer::Model
            && let Some(retry_at) = self.motion_gate(index, now)
        {
            self.stats.observations_deferred += 1;
            let mut observation = Observation::withheld(ObservationKind::Deferred);
            observation.retry_at_ns = Some(retry_at);
            return observation;
        }

        let ticket = self.next_ticket;
        self.next_ticket += 1;
        let state = &mut self.consumers[index];
        let full_reason = if needs_full {
            if state.full_reason == FullReason::None {
                FullReason::Baseline
            } else {
                state.full_reason
            }
        } else if state.pending.is_full() {
            if state.pending_unknown {
                FullReason::UnknownDamage
            } else {
                FullReason::ManyChanges
            }
        } else {
            FullReason::None
        };
        let (kind, regions) = if full_reason == FullReason::None {
            (ObservationKind::Regions, state.pending.regions().to_vec())
        } else {
            (ObservationKind::Full, vec![content])
        };
        state.in_flight = Some(InFlight {
            ticket,
            damage: std::mem::take(&mut state.pending),
            full_reason,
        });
        state.full_reason = FullReason::None;
        state.pending_unknown = false;
        self.stats.observations_delivered += 1;
        Observation {
            kind,
            full_reason,
            ticket,
            frame_sequence: newest.sequence,
            frame_time_ns: newest.time_ns,
            retry_at_ns: None,
            regions,
        }
    }

    /// Returns a retry time if a motion-deferring consumer should wait.
    fn motion_gate(&mut self, index: usize, now: u64) -> Option<u64> {
        let Some(since) = self.motion.moving_since_ns else {
            self.consumers[index].motion_window_start = None;
            return None;
        };
        let settle_at = self.motion.settle_at(&self.config).unwrap_or(now);
        let window_start = self.consumers[index]
            .motion_window_start
            .unwrap_or(since)
            .max(since);
        let reassess_at = window_start.saturating_add(self.config.motion_reassess_ns);
        if now >= reassess_at {
            // Continuous motion: allow one fresh observation, then start a new window.
            self.consumers[index].motion_window_start = Some(now);
            None
        } else {
            Some(settle_at.min(reassess_at))
        }
    }

    pub(crate) fn acknowledge(
        &mut self,
        consumer: Consumer,
        ticket: u64,
        outcome: ConsumeOutcome,
    ) -> AckResult {
        let state = &mut self.consumers[consumer.index()];
        let matches = state
            .in_flight
            .as_ref()
            .is_some_and(|flight| ticket != 0 && flight.ticket == ticket);
        if !matches {
            self.stats.acknowledgements_ignored += 1;
            return AckResult::Ignored;
        }
        let Some(flight) = state.in_flight.take() else {
            return AckResult::Ignored;
        };
        match outcome {
            ConsumeOutcome::Processed => {
                if flight.full_reason != FullReason::None {
                    state.baseline_valid = true;
                }
                AckResult::Accepted
            }
            ConsumeOutcome::Failed => {
                if flight.full_reason != FullReason::None {
                    state.require_full(flight.full_reason);
                }
                state.pending.merge(&flight.damage);
                AckResult::Requeued
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Lcg(u64);

    impl Lcg {
        fn next(&mut self) -> u64 {
            self.0 = self
                .0
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            self.0 >> 33
        }

        fn below(&mut self, bound: u32) -> u32 {
            u32::try_from(self.next() % u64::from(bound)).unwrap()
        }
    }

    #[test]
    fn overlapping_regions_merge() {
        let mut set = DamageSet::new();
        set.add(PixelRect::new(0, 0, 10, 10));
        set.add(PixelRect::new(5, 5, 10, 10));
        assert_eq!(set.regions(), &[PixelRect::new(0, 0, 15, 15)]);
    }

    #[test]
    fn region_count_is_bounded_and_coverage_is_kept() {
        let mut set = DamageSet::new();
        let mut added = Vec::new();
        for i in 0..40 {
            let rect = PixelRect::new(i * 30, (i % 5) * 30, 10, 10);
            set.add(rect);
            added.push(rect);
        }
        assert!(set.regions().len() <= MAX_REGIONS);
        for rect in &added {
            assert!(set.covers(rect), "{rect:?} lost");
        }
    }

    #[test]
    fn randomized_merge_covers_every_changed_pixel() {
        let mut rng = Lcg(0x5EED);
        for _ in 0..300 {
            let mut set = DamageSet::new();
            let mut added = Vec::new();
            for _ in 0..=rng.below(60) {
                let rect = PixelRect::new(
                    rng.below(1500).cast_signed(),
                    rng.below(900).cast_signed(),
                    rng.below(120),
                    rng.below(120),
                );
                set.add(rect);
                added.push(rect);
                assert!(set.regions().len() <= MAX_REGIONS);
            }
            for rect in &added {
                assert!(set.covers(rect));
            }
            let regions = set.regions();
            for (i, a) in regions.iter().enumerate() {
                for b in &regions[i + 1..] {
                    assert!(!a.overlaps(b), "regions must not overlap");
                }
            }
        }
    }

    #[test]
    fn full_absorbs_everything() {
        let mut set = DamageSet::new();
        set.add(PixelRect::new(0, 0, 1, 1));
        set.mark_full();
        set.add(PixelRect::new(5, 5, 1, 1));
        assert!(set.is_full());
        assert_eq!(set.regions(), []);
        let mut other = DamageSet::new();
        other.merge(&set);
        assert!(other.is_full());
    }
}
