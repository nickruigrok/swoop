//! C ABI over [`Engine`]. Declarations live in `include/swoop.h`.
//!
//! Boundary rules:
//! * Every entry point validates pointers, tags, counts and ABI version and
//!   returns a typed status instead of trusting the caller.
//! * Panics are caught here and never unwind into the caller. A panic poisons
//!   the handle; afterwards every call except destroy returns `SWOOP_ERR_POISONED`.
//! * No Rust enum, Rust layout, native handle or pixel crosses the boundary.

// The C ABI: raw pointers from the caller. Every unsafe block states its
// invariant in a `// SAFETY:` comment.
#![allow(unsafe_code)]

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use crate::capabilities::{CAPABILITY_SLOTS, Capabilities};
use crate::capture::CaptureUpdate;
use crate::geometry::{ObservationTransform, PixelRect, PointRect, recommended_capture_size};
use crate::observation::{
    AckResult, ConsumeOutcome, Consumer, DamageKind, FrameDecision, FrameInfo, FrameStatus,
    MAX_DAMAGE_INPUT, MAX_REGIONS, Observation, ObservationConfig, ObservationStats,
};
use crate::session::{EndReason, ScopeSpec};
use crate::{ABI_VERSION, Engine, EngineConfig, EngineError, saturating_u32};

pub type SwoopStatus = i32;

pub const SWOOP_OK: SwoopStatus = 0;
pub const SWOOP_ERR_NULL_POINTER: SwoopStatus = -1;
pub const SWOOP_ERR_ABI_MISMATCH: SwoopStatus = -2;
pub const SWOOP_ERR_INVALID_ARGUMENT: SwoopStatus = -3;
pub const SWOOP_ERR_INVALID_STATE: SwoopStatus = -4;
pub const SWOOP_ERR_STALE: SwoopStatus = -5;
pub const SWOOP_ERR_CAPACITY: SwoopStatus = -6;
pub const SWOOP_ERR_UNAVAILABLE: SwoopStatus = -7;
pub const SWOOP_ERR_POISONED: SwoopStatus = -8;
pub const SWOOP_ERR_PANIC: SwoopStatus = -9;

pub const SWOOP_NO_DEADLINE: u64 = u64::MAX;

const ENGINE_MAGIC: u64 = 0x5357_4F4F_5045_4E47; // "SWOOPENG"

/// Opaque engine handle.
#[derive(Debug)]
pub struct SwoopEngine {
    magic: u64,
    poisoned: bool,
    engine: Engine,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopPixelRect {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopPointRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopTransform {
    pub image_width: u32,
    pub image_height: u32,
    pub content: SwoopPixelRect,
    pub window_width: f64,
    pub window_height: f64,
    pub window_origin_x: f64,
    pub window_origin_y: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopEngineConfig {
    pub abi_version: u32,
    pub struct_size: u32,
    pub release_grace_ns: u64,
    pub motion_settle_ns: u64,
    pub motion_reassess_ns: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopCapabilities {
    pub status: [u8; CAPABILITY_SLOTS],
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopScope {
    pub session_id: u64,
    pub target_id: u64,
    pub geometry_revision: u64,
    pub transform: SwoopTransform,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopFrame {
    pub sequence: u64,
    pub capture_time_ns: u64,
    pub session_id: u64,
    pub target_id: u64,
    pub geometry_revision: u64,
    pub pixel_width: u32,
    pub pixel_height: u32,
    pub status: u32,
    pub damage_kind: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopFrameDecision {
    pub disposition: u32,
    pub motion: u32,
    pub changed_regions: u32,
    pub flags: u32,
    pub changed_area_px: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopObservation {
    pub ticket: u64,
    pub frame_sequence: u64,
    pub frame_time_ns: u64,
    pub retry_at_ns: u64,
    pub kind: u32,
    pub full_reason: u32,
    pub region_count: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopCaptureUpdate {
    pub command: u32,
    pub reserved: u32,
    pub next_deadline_ns: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopObservationStats {
    pub frames_complete: u64,
    pub frames_idle: u64,
    pub frames_stale: u64,
    pub discontinuities: u64,
    pub observations_delivered: u64,
    pub observations_unchanged: u64,
    pub observations_deferred: u64,
    pub acknowledgements_ignored: u64,
}

/// Struct tags shared with the header.
pub mod struct_tag {
    pub const PIXEL_RECT: u32 = 1;
    pub const POINT_RECT: u32 = 2;
    pub const TRANSFORM: u32 = 3;
    pub const ENGINE_CONFIG: u32 = 4;
    pub const CAPABILITIES: u32 = 5;
    pub const SCOPE: u32 = 6;
    pub const FRAME: u32 = 7;
    pub const FRAME_DECISION: u32 = 8;
    pub const OBSERVATION: u32 = 9;
    pub const CAPTURE_UPDATE: u32 = 10;
    pub const STATS: u32 = 11;
}

fn layout(tag: u32) -> Option<(usize, usize)> {
    use std::mem::{align_of, size_of};
    Some(match tag {
        struct_tag::PIXEL_RECT => (size_of::<SwoopPixelRect>(), align_of::<SwoopPixelRect>()),
        struct_tag::POINT_RECT => (size_of::<SwoopPointRect>(), align_of::<SwoopPointRect>()),
        struct_tag::TRANSFORM => (size_of::<SwoopTransform>(), align_of::<SwoopTransform>()),
        struct_tag::ENGINE_CONFIG => (
            size_of::<SwoopEngineConfig>(),
            align_of::<SwoopEngineConfig>(),
        ),
        struct_tag::CAPABILITIES => (
            size_of::<SwoopCapabilities>(),
            align_of::<SwoopCapabilities>(),
        ),
        struct_tag::SCOPE => (size_of::<SwoopScope>(), align_of::<SwoopScope>()),
        struct_tag::FRAME => (size_of::<SwoopFrame>(), align_of::<SwoopFrame>()),
        struct_tag::FRAME_DECISION => (
            size_of::<SwoopFrameDecision>(),
            align_of::<SwoopFrameDecision>(),
        ),
        struct_tag::OBSERVATION => (
            size_of::<SwoopObservation>(),
            align_of::<SwoopObservation>(),
        ),
        struct_tag::CAPTURE_UPDATE => (
            size_of::<SwoopCaptureUpdate>(),
            align_of::<SwoopCaptureUpdate>(),
        ),
        struct_tag::STATS => (
            size_of::<SwoopObservationStats>(),
            align_of::<SwoopObservationStats>(),
        ),
        _ => return None,
    })
}

impl From<SwoopPixelRect> for PixelRect {
    fn from(r: SwoopPixelRect) -> Self {
        PixelRect::new(r.x, r.y, r.width, r.height)
    }
}

impl From<PixelRect> for SwoopPixelRect {
    fn from(r: PixelRect) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

impl From<SwoopTransform> for ObservationTransform {
    fn from(t: SwoopTransform) -> Self {
        ObservationTransform {
            image_width: t.image_width,
            image_height: t.image_height,
            content: t.content.into(),
            window_width: t.window_width,
            window_height: t.window_height,
            window_origin_x: t.window_origin_x,
            window_origin_y: t.window_origin_y,
        }
    }
}

impl From<PointRect> for SwoopPointRect {
    fn from(r: PointRect) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

impl From<CaptureUpdate> for SwoopCaptureUpdate {
    fn from(u: CaptureUpdate) -> Self {
        Self {
            command: u.command as u32,
            reserved: 0,
            next_deadline_ns: u.next_deadline_ns.unwrap_or(SWOOP_NO_DEADLINE),
        }
    }
}

impl From<FrameDecision> for SwoopFrameDecision {
    fn from(d: FrameDecision) -> Self {
        Self {
            disposition: d.disposition as u32,
            motion: d.motion as u32,
            changed_regions: d.changed_regions,
            flags: d.flags,
            changed_area_px: d.changed_area,
        }
    }
}

impl From<ObservationStats> for SwoopObservationStats {
    fn from(s: ObservationStats) -> Self {
        Self {
            frames_complete: s.frames_complete,
            frames_idle: s.frames_idle,
            frames_stale: s.frames_stale,
            discontinuities: s.discontinuities,
            observations_delivered: s.observations_delivered,
            observations_unchanged: s.observations_unchanged,
            observations_deferred: s.observations_deferred,
            acknowledgements_ignored: s.acknowledgements_ignored,
        }
    }
}

fn status_for(error: EngineError) -> SwoopStatus {
    match error {
        EngineError::InvalidArgument(_) | EngineError::Geometry(_) => SWOOP_ERR_INVALID_ARGUMENT,
        EngineError::InvalidState(_) => SWOOP_ERR_INVALID_STATE,
        EngineError::Stale => SWOOP_ERR_STALE,
        EngineError::Unavailable => SWOOP_ERR_UNAVAILABLE,
    }
}

fn guard(body: impl FnOnce() -> SwoopStatus) -> SwoopStatus {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(SWOOP_ERR_PANIC)
}

/// Runs `body` against a validated mutable engine, catching panics and
/// poisoning the handle if one occurs.
///
/// # Safety
/// `handle` must be null or a pointer returned by `swoop_engine_create` that
/// has not been destroyed, with no concurrent access.
unsafe fn with_engine_mut(
    handle: *mut SwoopEngine,
    body: impl FnOnce(&mut Engine) -> SwoopStatus,
) -> SwoopStatus {
    if handle.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: the caller guarantees a live, exclusively accessed handle.
    let handle = unsafe { &mut *handle };
    if handle.magic != ENGINE_MAGIC {
        return SWOOP_ERR_INVALID_ARGUMENT;
    }
    if handle.poisoned {
        return SWOOP_ERR_POISONED;
    }
    let engine = &mut handle.engine;
    catch_unwind(AssertUnwindSafe(|| body(engine))).unwrap_or_else(|_| {
        handle.poisoned = true;
        SWOOP_ERR_PANIC
    })
}

/// Shared-reference variant of [`with_engine_mut`].
///
/// # Safety
/// Same as [`with_engine_mut`].
unsafe fn with_engine(
    handle: *const SwoopEngine,
    body: impl FnOnce(&Engine) -> SwoopStatus,
) -> SwoopStatus {
    if handle.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: the caller guarantees a live handle without concurrent mutation.
    let handle = unsafe { &*handle };
    if handle.magic != ENGINE_MAGIC {
        return SWOOP_ERR_INVALID_ARGUMENT;
    }
    if handle.poisoned {
        return SWOOP_ERR_POISONED;
    }
    let engine = &handle.engine;
    catch_unwind(AssertUnwindSafe(|| body(engine))).unwrap_or(SWOOP_ERR_PANIC)
}

/// Writes `value` to `out` if it is non-null.
///
/// # Safety
/// `out` must be null or valid for a write of `T`.
unsafe fn write_out<T>(out: *mut T, value: T) {
    if !out.is_null() {
        // SAFETY: checked non-null; validity guaranteed by the caller.
        unsafe { out.write(value) };
    }
}

fn update_status(
    result: Result<CaptureUpdate, EngineError>,
    out: *mut SwoopCaptureUpdate,
) -> SwoopStatus {
    match result {
        Ok(update) => {
            // SAFETY: `out` was checked non-null by the caller of this helper.
            unsafe { write_out(out, update.into()) };
            SWOOP_OK
        }
        Err(error) => status_for(error),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn swoop_abi_version() -> u32 {
    ABI_VERSION
}

#[unsafe(no_mangle)]
pub extern "C" fn swoop_abi_struct_size(struct_tag: u32) -> usize {
    layout(struct_tag).map_or(0, |(size, _)| size)
}

#[unsafe(no_mangle)]
pub extern "C" fn swoop_abi_struct_align(struct_tag: u32) -> usize {
    layout(struct_tag).map_or(0, |(_, align)| align)
}

/// # Safety
/// `config` must be null or point to a readable `SwoopEngineConfig`.
/// `out_engine` must be valid for writing a pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_create(
    config: *const SwoopEngineConfig,
    out_engine: *mut *mut SwoopEngine,
) -> SwoopStatus {
    guard(|| {
        if out_engine.is_null() {
            return SWOOP_ERR_NULL_POINTER;
        }
        // SAFETY: checked non-null.
        unsafe { out_engine.write(ptr::null_mut()) };
        let mut engine_config = EngineConfig::default();
        if !config.is_null() {
            // SAFETY: non-null and readable per the contract.
            let raw = unsafe { config.read() };
            if raw.abi_version != ABI_VERSION
                || raw.struct_size as usize != size_of::<SwoopEngineConfig>()
            {
                return SWOOP_ERR_ABI_MISMATCH;
            }
            let defaults = ObservationConfig::default();
            if raw.release_grace_ns != 0 {
                engine_config.release_grace_ns = raw.release_grace_ns;
            }
            engine_config.observation.motion_settle_ns = if raw.motion_settle_ns == 0 {
                defaults.motion_settle_ns
            } else {
                raw.motion_settle_ns
            };
            engine_config.observation.motion_reassess_ns = if raw.motion_reassess_ns == 0 {
                defaults.motion_reassess_ns
            } else {
                raw.motion_reassess_ns
            };
        }
        let handle = Box::new(SwoopEngine {
            magic: ENGINE_MAGIC,
            poisoned: false,
            engine: Engine::new(engine_config),
        });
        // SAFETY: checked non-null above.
        unsafe { out_engine.write(Box::into_raw(handle)) };
        SWOOP_OK
    })
}

/// # Safety
/// `engine` must be null or a live handle from `swoop_engine_create`. It must
/// not be used after this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_destroy(engine: *mut SwoopEngine) {
    if engine.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the pointer came from Box::into_raw in swoop_engine_create.
        let mut handle = unsafe { Box::from_raw(engine) };
        if handle.magic != ENGINE_MAGIC {
            // Not ours: leak rather than free foreign memory.
            std::mem::forget(handle);
            return;
        }
        handle.magic = 0;
        drop(handle);
    }));
}

/// # Safety
/// `engine` must be a live handle. Pointers must be valid for their access.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_set_capabilities(
    engine: *mut SwoopEngine,
    capabilities: *const SwoopCapabilities,
    now_ns: u64,
    out_update: *mut SwoopCaptureUpdate,
) -> SwoopStatus {
    if capabilities.is_null() || out_update.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: non-null and readable per the contract.
    let raw = unsafe { capabilities.read() };
    let Some(parsed) = Capabilities::from_slots(&raw.status) else {
        return SWOOP_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| {
            update_status(e.set_capabilities(parsed, now_ns), out_update)
        })
    }
}

/// # Safety
/// `engine` must be a live handle. Pointers must be valid for their access.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_begin_scope(
    engine: *mut SwoopEngine,
    scope: *const SwoopScope,
    now_ns: u64,
    out_update: *mut SwoopCaptureUpdate,
) -> SwoopStatus {
    if scope.is_null() || out_update.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: non-null and readable per the contract.
    let raw = unsafe { scope.read() };
    let spec = ScopeSpec {
        session_id: raw.session_id,
        target_id: raw.target_id,
        geometry_revision: raw.geometry_revision,
        transform: raw.transform.into(),
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| {
            update_status(e.begin_scope(spec, now_ns), out_update)
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `transform` must be readable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_update_geometry(
    engine: *mut SwoopEngine,
    geometry_revision: u64,
    transform: *const SwoopTransform,
    now_ns: u64,
) -> SwoopStatus {
    if transform.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: non-null and readable per the contract.
    let transform: ObservationTransform = unsafe { transform.read() }.into();
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| {
            match e.update_geometry(geometry_revision, transform, now_ns) {
                Ok(()) => SWOOP_OK,
                Err(error) => status_for(error),
            }
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `out_update` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_end_scope(
    engine: *mut SwoopEngine,
    reason: u32,
    now_ns: u64,
    out_update: *mut SwoopCaptureUpdate,
) -> SwoopStatus {
    if out_update.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    let Some(reason) = EndReason::from_raw(reason) else {
        return SWOOP_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| {
            update_status(e.end_scope(reason, now_ns), out_update)
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `out_update` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_acquire_capture(
    engine: *mut SwoopEngine,
    consumer: u32,
    now_ns: u64,
    out_update: *mut SwoopCaptureUpdate,
) -> SwoopStatus {
    if out_update.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    let Some(consumer) = Consumer::from_raw(consumer) else {
        return SWOOP_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| {
            update_status(e.acquire_capture(consumer, now_ns), out_update)
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `out_update` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_release_capture(
    engine: *mut SwoopEngine,
    consumer: u32,
    now_ns: u64,
    out_update: *mut SwoopCaptureUpdate,
) -> SwoopStatus {
    if out_update.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    let Some(consumer) = Consumer::from_raw(consumer) else {
        return SWOOP_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| {
            update_status(e.release_capture(consumer, now_ns), out_update)
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `out_update` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_poll(
    engine: *mut SwoopEngine,
    now_ns: u64,
    out_update: *mut SwoopCaptureUpdate,
) -> SwoopStatus {
    if out_update.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: forwarded caller contract.
    unsafe { with_engine_mut(engine, |e| update_status(e.poll(now_ns), out_update)) }
}

/// # Safety
/// `engine` must be a live handle. `frame` and `out_decision` must be valid.
/// `damage` must point to `damage_count` readable rectangles (or be null when
/// the count is zero).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_submit_frame(
    engine: *mut SwoopEngine,
    frame: *const SwoopFrame,
    damage: *const SwoopPixelRect,
    damage_count: usize,
    out_decision: *mut SwoopFrameDecision,
) -> SwoopStatus {
    if frame.is_null() || out_decision.is_null() || (damage.is_null() && damage_count != 0) {
        return SWOOP_ERR_NULL_POINTER;
    }
    if damage_count > MAX_DAMAGE_INPUT {
        return SWOOP_ERR_INVALID_ARGUMENT;
    }
    // SAFETY: non-null and readable per the contract.
    let raw = unsafe { frame.read() };
    let (Some(status), Some(damage_kind)) = (
        FrameStatus::from_raw(raw.status),
        DamageKind::from_raw(raw.damage_kind),
    ) else {
        return SWOOP_ERR_INVALID_ARGUMENT;
    };
    let rects: Vec<PixelRect> = if damage_count == 0 {
        Vec::new()
    } else {
        // SAFETY: `damage` points to `damage_count` rectangles, borrowed for this call.
        let slice = unsafe { std::slice::from_raw_parts(damage, damage_count) };
        slice.iter().map(|r| PixelRect::from(*r)).collect()
    };
    let info = FrameInfo {
        sequence: raw.sequence,
        capture_time_ns: raw.capture_time_ns,
        session_id: raw.session_id,
        target_id: raw.target_id,
        geometry_revision: raw.geometry_revision,
        pixel_width: raw.pixel_width,
        pixel_height: raw.pixel_height,
        status,
        damage: damage_kind,
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| match e.submit_frame(&info, &rects) {
            Ok(decision) => {
                write_out(out_decision, decision.into());
                SWOOP_OK
            }
            Err(error) => status_for(error),
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `out_observation` must be writable and
/// `regions` must be writable for `region_capacity` rectangles.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_take_observation(
    engine: *mut SwoopEngine,
    consumer: u32,
    now_ns: u64,
    out_observation: *mut SwoopObservation,
    regions: *mut SwoopPixelRect,
    region_capacity: usize,
) -> SwoopStatus {
    if out_observation.is_null() || regions.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    if region_capacity < MAX_REGIONS {
        return SWOOP_ERR_CAPACITY;
    }
    let Some(consumer) = Consumer::from_raw(consumer) else {
        return SWOOP_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| match e.take_observation(consumer, now_ns) {
            Ok(observation) => {
                write_observation(&observation, out_observation, regions);
                SWOOP_OK
            }
            Err(error) => status_for(error),
        })
    }
}

/// # Safety
/// `out` must be writable; `regions` must hold at least `MAX_REGIONS` entries.
unsafe fn write_observation(
    observation: &Observation,
    out: *mut SwoopObservation,
    regions: *mut SwoopPixelRect,
) {
    let count = observation.regions.len().min(MAX_REGIONS);
    for (index, rect) in observation.regions.iter().take(count).enumerate() {
        // SAFETY: index < MAX_REGIONS <= capacity.
        unsafe { regions.add(index).write((*rect).into()) };
    }
    let value = SwoopObservation {
        ticket: observation.ticket,
        frame_sequence: observation.frame_sequence,
        frame_time_ns: observation.frame_time_ns,
        retry_at_ns: observation.retry_at_ns.unwrap_or(SWOOP_NO_DEADLINE),
        kind: observation.kind as u32,
        full_reason: observation.full_reason as u32,
        region_count: saturating_u32(count),
        reserved: 0,
    };
    // SAFETY: checked non-null by the caller.
    unsafe { out.write(value) };
}

/// # Safety
/// `engine` must be a live handle. `out_result` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_acknowledge(
    engine: *mut SwoopEngine,
    consumer: u32,
    ticket: u64,
    outcome: u32,
    out_result: *mut u32,
) -> SwoopStatus {
    if out_result.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    let (Some(consumer), Some(outcome)) = (
        Consumer::from_raw(consumer),
        ConsumeOutcome::from_raw(outcome),
    ) else {
        return SWOOP_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine_mut(engine, |e| {
            let result: AckResult = e.acknowledge(consumer, ticket, outcome);
            write_out(out_result, result as u32);
            SWOOP_OK
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `out_stats` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_stats(
    engine: *const SwoopEngine,
    out_stats: *mut SwoopObservationStats,
) -> SwoopStatus {
    if out_stats.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine(engine, |e| {
            write_out(out_stats, e.stats().into());
            SWOOP_OK
        })
    }
}

/// # Safety
/// `engine` must be a live handle. `rect` must be readable and
/// `out_window_rect` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_engine_map_pixel_rect(
    engine: *const SwoopEngine,
    geometry_revision: u64,
    rect: *const SwoopPixelRect,
    out_window_rect: *mut SwoopPointRect,
) -> SwoopStatus {
    if rect.is_null() || out_window_rect.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    // SAFETY: non-null and readable per the contract.
    let rect: PixelRect = unsafe { rect.read() }.into();
    // SAFETY: forwarded caller contract.
    unsafe {
        with_engine(engine, |e| {
            match e.map_pixel_rect(geometry_revision, &rect) {
                Ok(mapped) => {
                    write_out(out_window_rect, mapped.into());
                    SWOOP_OK
                }
                Err(error) => status_for(error),
            }
        })
    }
}

/// # Safety
/// `out_width` and `out_height` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_recommended_capture_size(
    window_width: f64,
    window_height: f64,
    scale: f64,
    max_long_edge: u32,
    out_width: *mut u32,
    out_height: *mut u32,
) -> SwoopStatus {
    if out_width.is_null() || out_height.is_null() {
        return SWOOP_ERR_NULL_POINTER;
    }
    guard(
        || match recommended_capture_size(window_width, window_height, scale, max_long_edge) {
            Ok((width, height)) => {
                // SAFETY: both checked non-null above.
                unsafe {
                    out_width.write(width);
                    out_height.write(height);
                }
                SWOOP_OK
            }
            Err(_) => SWOOP_ERR_INVALID_ARGUMENT,
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{align_of, size_of};

    /// Layout contract shared with include/swoop.h and the C and Swift tests.
    #[test]
    fn abi_layouts_are_fixed() {
        assert_eq!(
            (size_of::<SwoopPixelRect>(), align_of::<SwoopPixelRect>()),
            (16, 4)
        );
        assert_eq!(
            (size_of::<SwoopPointRect>(), align_of::<SwoopPointRect>()),
            (32, 8)
        );
        assert_eq!(
            (size_of::<SwoopTransform>(), align_of::<SwoopTransform>()),
            (56, 8)
        );
        assert_eq!(
            (
                size_of::<SwoopEngineConfig>(),
                align_of::<SwoopEngineConfig>()
            ),
            (32, 8)
        );
        assert_eq!(
            (
                size_of::<SwoopCapabilities>(),
                align_of::<SwoopCapabilities>()
            ),
            (16, 1)
        );
        assert_eq!((size_of::<SwoopScope>(), align_of::<SwoopScope>()), (80, 8));
        assert_eq!((size_of::<SwoopFrame>(), align_of::<SwoopFrame>()), (56, 8));
        assert_eq!(
            (
                size_of::<SwoopFrameDecision>(),
                align_of::<SwoopFrameDecision>()
            ),
            (24, 8)
        );
        assert_eq!(
            (
                size_of::<SwoopObservation>(),
                align_of::<SwoopObservation>()
            ),
            (48, 8)
        );
        assert_eq!(
            (
                size_of::<SwoopCaptureUpdate>(),
                align_of::<SwoopCaptureUpdate>()
            ),
            (16, 8)
        );
        assert_eq!(
            (
                size_of::<SwoopObservationStats>(),
                align_of::<SwoopObservationStats>()
            ),
            (64, 8)
        );
        assert_eq!(swoop_abi_struct_size(0), 0);
        assert_eq!(swoop_abi_struct_size(999), 0);
        assert_eq!(swoop_abi_struct_size(struct_tag::FRAME), 56);
    }
}
