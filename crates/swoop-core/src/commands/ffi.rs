//! C ABI over [`CommandSession`]. Declarations live in
//! `include/swoop_commands.h`, which is independent of `swoop.h`.
//!
//! Boundary rules match the observation ABI: every input is validated, a
//! typed status is returned, panics never unwind into the caller and poison
//! the handle, and no Rust enum or layout crosses the boundary. Strings are
//! borrowed UTF-8 byte ranges with explicit lengths, never NUL-terminated.

// The C ABI: raw pointers from the caller. Every unsafe block states its
// invariant in a `// SAFETY:` comment.
#![allow(unsafe_code)]

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use crate::capabilities::{CAPABILITY_SLOTS, Capabilities};

use super::elements::{
    Actions, Element, MAX_ELEMENT_LABEL_BYTES, MAX_ELEMENTS, Rect, Role, Snapshot,
};
use super::policy::{Consent, Mode, RemoteSelection};
use super::proposal::{ImageInfo, ProposalInput};
use super::verify::{Facts, MAX_VALUE_BYTES, ScrollFacts, TextRange};
use super::{
    COMMANDS_ABI_VERSION, CommandConfig, CommandError, CommandSession, Decision, DispatchOutcome,
    InputDestination, InputEvent, InputKind, Provenance, ProviderFailure, RequestSource, flags,
};

pub type SwoopCommandStatus = i32;

pub const SWOOP_CMD_OK: SwoopCommandStatus = 0;
pub const SWOOP_CMD_ERR_NULL_POINTER: SwoopCommandStatus = -1;
pub const SWOOP_CMD_ERR_ABI_MISMATCH: SwoopCommandStatus = -2;
pub const SWOOP_CMD_ERR_INVALID_ARGUMENT: SwoopCommandStatus = -3;
pub const SWOOP_CMD_ERR_INVALID_STATE: SwoopCommandStatus = -4;
/// `copy_text`/`copy_candidates`: the ID is no longer current.
pub const SWOOP_CMD_ERR_STALE: SwoopCommandStatus = -5;
pub const SWOOP_CMD_ERR_CAPACITY: SwoopCommandStatus = -6;
pub const SWOOP_CMD_ERR_POISONED: SwoopCommandStatus = -8;
pub const SWOOP_CMD_ERR_PANIC: SwoopCommandStatus = -9;

pub const SWOOP_CMD_NO_DEADLINE: u64 = u64::MAX;
pub const SWOOP_CMD_NO_CAPABILITY: u32 = u32::MAX;
/// Largest byte buffer accepted for a request or explanation. Longer input
/// is rejected at the boundary; the engine applies tighter limits itself.
pub const SWOOP_CMD_MAX_INPUT_BYTES: usize = 1 << 20;

/// Element and fact flag bits.
pub mod element_flag {
    pub const ENABLED: u32 = 1;
    pub const VISIBLE: u32 = 2;
    pub const SECURE: u32 = 4;
    pub(super) const ALL: u32 = 7;
}

/// Additional fact flag bits.
pub mod fact_flag {
    pub const BLOCKED: u32 = 8;
    pub const VALUE_READABLE: u32 = 16;
    pub const SELECTION_READABLE: u32 = 32;
    pub const SCROLL_READABLE: u32 = 64;
    pub const AT_SCROLL_START: u32 = 128;
    pub const AT_SCROLL_END: u32 = 256;
    pub const MENU_STATE_READABLE: u32 = 512;
    pub const MENU_OPEN: u32 = 1024;
    /// The approved label differs from the planned snapshot's (since ABI 9).
    pub const LABEL_CHANGED: u32 = 2048;
    pub(super) const ALL: u32 = 4095;
}

pub const SWOOP_CMD_SNAPSHOT_COMPLETE: u32 = 1;
pub const SWOOP_CMD_REMOTE_AVAILABLE: u32 = 1;
pub const SWOOP_CMD_REMOTE_IMAGES: u32 = 2;
pub const SWOOP_CMD_CONSENT_TEXT: u32 = 1;
pub const SWOOP_CMD_CONSENT_IMAGES: u32 = 2;

const HANDLE_MAGIC: u64 = 0x5357_4F4F_5043_4D44; // "SWOOPCMD"

/// Opaque command session handle.
#[derive(Debug)]
pub struct SwoopCommands {
    magic: u64,
    poisoned: bool,
    session: CommandSession,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopCommandsConfig {
    pub abi_version: u32,
    pub struct_size: u32,
    pub idle_timeout_ns: u64,
    pub approval_timeout_ns: u64,
    pub verification_timeout_ns: u64,
    pub verification_requery_ns: u64,
    pub provider_timeout_ns: u64,
    pub task_budget_ns: u64,
    pub max_recording_ns: u64,
    pub max_primitives: u32,
    pub max_model_requests: u32,
    pub max_resolutions: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopCommandRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopCommandDecision {
    pub session_id: u64,
    pub generation: u64,
    pub request_id: u64,
    pub action_id: u64,
    pub approval_id: u64,
    pub element_id: u64,
    pub geometry_revision: u64,
    pub deadline_ns: u64,
    pub bounds: SwoopCommandRect,
    pub effect: u32,
    pub reason: u32,
    pub state: u32,
    pub mode: u32,
    pub intent: u32,
    pub action: u32,
    pub direction: u32,
    pub cleanup: u32,
    pub flags: u32,
    pub candidate_count: u32,
    pub text_length: u32,
    pub capability: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopCommandElement {
    pub id: u64,
    pub parent_id: u64,
    pub bounds: SwoopCommandRect,
    pub role: u32,
    pub actions: u32,
    pub flags: u32,
    pub label_offset: u32,
    pub label_length: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopCommandSnapshot {
    pub request_id: u64,
    pub generation: u64,
    pub observation_sequence: u64,
    pub geometry_revision: u64,
    pub focused_element_id: u64,
    pub flags: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopCommandFacts {
    pub element_id: u64,
    pub observation_sequence: u64,
    pub geometry_revision: u64,
    pub focused_element_id: u64,
    pub bounds: SwoopCommandRect,
    pub scroll_position: f64,
    pub selection_start: u32,
    pub selection_length: u32,
    pub role: u32,
    pub actions: u32,
    pub flags: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SwoopCommandProposal {
    pub request_id: u64,
    pub generation: u64,
    pub rect: SwoopCommandRect,
    pub kind: u32,
    pub fields: u32,
    pub element_ref: u32,
    pub direction: u32,
    pub text_offset: u32,
    pub text_length: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopRemoteSelection {
    pub connection_id: u64,
    pub model_id: u64,
    pub flags: u32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SwoopCommandImage {
    pub geometry_revision: u64,
    pub width: u32,
    pub height: u32,
}

/// Struct tags shared with the header.
pub mod struct_tag {
    pub const CONFIG: u32 = 1;
    pub const RECT: u32 = 2;
    pub const DECISION: u32 = 3;
    pub const ELEMENT: u32 = 4;
    pub const SNAPSHOT: u32 = 5;
    pub const FACTS: u32 = 6;
    pub const PROPOSAL: u32 = 7;
    pub const REMOTE_SELECTION: u32 = 8;
    pub const IMAGE: u32 = 9;
}

fn layout(tag: u32) -> Option<(usize, usize)> {
    use std::mem::{align_of, size_of};
    fn of<T>() -> (usize, usize) {
        (size_of::<T>(), align_of::<T>())
    }
    Some(match tag {
        struct_tag::CONFIG => of::<SwoopCommandsConfig>(),
        struct_tag::RECT => of::<SwoopCommandRect>(),
        struct_tag::DECISION => of::<SwoopCommandDecision>(),
        struct_tag::ELEMENT => of::<SwoopCommandElement>(),
        struct_tag::SNAPSHOT => of::<SwoopCommandSnapshot>(),
        struct_tag::FACTS => of::<SwoopCommandFacts>(),
        struct_tag::PROPOSAL => of::<SwoopCommandProposal>(),
        struct_tag::REMOTE_SELECTION => of::<SwoopRemoteSelection>(),
        struct_tag::IMAGE => of::<SwoopCommandImage>(),
        _ => return None,
    })
}

impl From<SwoopCommandRect> for Rect {
    fn from(r: SwoopCommandRect) -> Self {
        Rect::new(r.x, r.y, r.width, r.height)
    }
}

impl From<Rect> for SwoopCommandRect {
    fn from(r: Rect) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

impl From<Decision> for SwoopCommandDecision {
    fn from(d: Decision) -> Self {
        Self {
            session_id: d.session_id,
            generation: d.generation,
            request_id: d.request_id,
            action_id: d.action_id,
            approval_id: d.approval_id,
            element_id: d.element_id,
            geometry_revision: d.geometry_revision,
            deadline_ns: d.deadline_ns.unwrap_or(SWOOP_CMD_NO_DEADLINE),
            bounds: d.bounds.map(Into::into).unwrap_or_default(),
            effect: d.effect as u32,
            reason: d.reason as u32,
            state: d.state as u32,
            mode: d.mode as u32,
            intent: d.intent as u32,
            action: d.action.map_or(0, |a| a as u32),
            direction: d.direction.map_or(0, |a| a as u32),
            cleanup: d.cleanup,
            flags: d.flags
                | if d.bounds.is_some() {
                    flags::HAS_BOUNDS
                } else {
                    0
                },
            candidate_count: d.candidate_count,
            text_length: d.text_length,
            capability: d.capability.map_or(SWOOP_CMD_NO_CAPABILITY, |c| c as u32),
        }
    }
}

fn status_for(error: CommandError) -> SwoopCommandStatus {
    match error {
        CommandError::InvalidArgument(_) => SWOOP_CMD_ERR_INVALID_ARGUMENT,
        CommandError::InvalidState(_) => SWOOP_CMD_ERR_INVALID_STATE,
    }
}

fn guard(body: impl FnOnce() -> SwoopCommandStatus) -> SwoopCommandStatus {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(SWOOP_CMD_ERR_PANIC)
}

/// Runs `body` against a validated handle, catching panics and poisoning the
/// handle if one occurs.
///
/// # Safety
/// `handle` must be null or a live pointer from `swoop_commands_create`
/// without concurrent access.
unsafe fn with_session(
    handle: *mut SwoopCommands,
    body: impl FnOnce(&mut CommandSession) -> SwoopCommandStatus,
) -> SwoopCommandStatus {
    if handle.is_null() {
        return SWOOP_CMD_ERR_NULL_POINTER;
    }
    // SAFETY: the caller guarantees a live, exclusively accessed handle.
    let handle = unsafe { &mut *handle };
    if handle.magic != HANDLE_MAGIC {
        return SWOOP_CMD_ERR_INVALID_ARGUMENT;
    }
    if handle.poisoned {
        return SWOOP_CMD_ERR_POISONED;
    }
    let session = &mut handle.session;
    catch_unwind(AssertUnwindSafe(|| body(session))).unwrap_or_else(|_| {
        handle.poisoned = true;
        SWOOP_CMD_ERR_PANIC
    })
}

/// Runs a session call that yields a decision and writes it to `out`.
///
/// # Safety
/// As [`with_session`]; `out` must be valid for a write (checked non-null).
unsafe fn decide(
    handle: *mut SwoopCommands,
    out: *mut SwoopCommandDecision,
    body: impl FnOnce(&mut CommandSession) -> Result<Decision, CommandError>,
) -> SwoopCommandStatus {
    if out.is_null() {
        return SWOOP_CMD_ERR_NULL_POINTER;
    }
    // SAFETY: forwarded caller contract.
    unsafe {
        with_session(handle, |session| match body(session) {
            Ok(decision) => {
                // `out` is non-null and writable per the caller contract.
                out.write(decision.into());
                SWOOP_CMD_OK
            }
            Err(error) => status_for(error),
        })
    }
}

/// Borrows `len` bytes at `ptr`. Null is accepted only for an empty range.
///
/// # Safety
/// A non-null `ptr` must be readable for `len` bytes for the call's duration.
unsafe fn borrow_bytes<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], SwoopCommandStatus> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(SWOOP_CMD_ERR_NULL_POINTER);
    }
    if len > SWOOP_CMD_MAX_INPUT_BYTES {
        return Err(SWOOP_CMD_ERR_INVALID_ARGUMENT);
    }
    // SAFETY: non-null and readable for `len` bytes per the contract.
    Ok(unsafe { std::slice::from_raw_parts(ptr, len) })
}

/// Borrows a UTF-8 string.
///
/// # Safety
/// As [`borrow_bytes`].
unsafe fn borrow_str<'a>(ptr: *const u8, len: usize) -> Result<&'a str, SwoopCommandStatus> {
    // SAFETY: forwarded caller contract.
    let bytes = unsafe { borrow_bytes(ptr, len) }?;
    std::str::from_utf8(bytes).map_err(|_| SWOOP_CMD_ERR_INVALID_ARGUMENT)
}

/// Reads a struct pointer.
///
/// # Safety
/// A non-null `ptr` must be readable for one `T`.
unsafe fn read<T: Copy>(ptr: *const T) -> Result<T, SwoopCommandStatus> {
    if ptr.is_null() {
        return Err(SWOOP_CMD_ERR_NULL_POINTER);
    }
    // SAFETY: non-null and readable per the contract.
    Ok(unsafe { ptr.read() })
}

fn convert_facts(raw: &SwoopCommandFacts, value: &[u8]) -> Result<Facts, SwoopCommandStatus> {
    let invalid = SWOOP_CMD_ERR_INVALID_ARGUMENT;
    let has = |bit: u32| raw.flags & bit != 0;
    if raw.flags & !(element_flag::ALL | fact_flag::ALL) != 0 || raw.reserved != 0 {
        return Err(invalid);
    }
    let role = Role::from_raw(raw.role).ok_or(invalid)?;
    let actions = Actions::from_bits(raw.actions).ok_or(invalid)?;
    let value = if has(fact_flag::VALUE_READABLE) {
        if value.len() > MAX_VALUE_BYTES {
            return Err(invalid);
        }
        Some(std::str::from_utf8(value).map_err(|_| invalid)?.to_owned())
    } else if value.is_empty() {
        None
    } else {
        return Err(invalid);
    };
    if !has(fact_flag::SCROLL_READABLE)
        && (raw.scroll_position != 0.0
            || has(fact_flag::AT_SCROLL_START)
            || has(fact_flag::AT_SCROLL_END))
    {
        return Err(invalid);
    }
    if !has(fact_flag::MENU_STATE_READABLE) && has(fact_flag::MENU_OPEN) {
        return Err(invalid);
    }
    if !has(fact_flag::SELECTION_READABLE)
        && (raw.selection_start != 0 || raw.selection_length != 0)
    {
        return Err(invalid);
    }
    Ok(Facts {
        element_id: raw.element_id,
        observation_sequence: raw.observation_sequence,
        geometry_revision: raw.geometry_revision,
        focused_element_id: (raw.focused_element_id != 0).then_some(raw.focused_element_id),
        role,
        actions,
        enabled: has(element_flag::ENABLED),
        visible: has(element_flag::VISIBLE),
        secure: has(element_flag::SECURE),
        blocked: has(fact_flag::BLOCKED),
        bounds: raw.bounds.into(),
        value,
        selection: has(fact_flag::SELECTION_READABLE).then_some(TextRange {
            start: raw.selection_start,
            length: raw.selection_length,
        }),
        scroll: has(fact_flag::SCROLL_READABLE).then_some(ScrollFacts {
            position: raw.scroll_position,
            at_start: has(fact_flag::AT_SCROLL_START),
            at_end: has(fact_flag::AT_SCROLL_END),
        }),
        menu_open: has(fact_flag::MENU_STATE_READABLE).then_some(has(fact_flag::MENU_OPEN)),
        label_changed: has(fact_flag::LABEL_CHANGED),
    })
}

fn convert_snapshot(
    raw: &SwoopCommandSnapshot,
    elements: &[SwoopCommandElement],
    labels: &[u8],
) -> Result<Snapshot, SwoopCommandStatus> {
    let invalid = SWOOP_CMD_ERR_INVALID_ARGUMENT;
    if raw.flags & !SWOOP_CMD_SNAPSHOT_COMPLETE != 0 || raw.reserved != 0 {
        return Err(invalid);
    }
    let mut out = Vec::with_capacity(elements.len());
    for e in elements {
        if e.flags & !element_flag::ALL != 0 || e.reserved != 0 {
            return Err(invalid);
        }
        let label = if e.label_length == 0 {
            None
        } else {
            let start = e.label_offset as usize;
            let end = start.checked_add(e.label_length as usize).ok_or(invalid)?;
            if e.label_length as usize > MAX_ELEMENT_LABEL_BYTES {
                return Err(invalid);
            }
            let bytes = labels.get(start..end).ok_or(invalid)?;
            Some(std::str::from_utf8(bytes).map_err(|_| invalid)?.to_owned())
        };
        out.push(Element {
            id: e.id,
            parent_id: e.parent_id,
            role: Role::from_raw(e.role).ok_or(invalid)?,
            actions: Actions::from_bits(e.actions).ok_or(invalid)?,
            enabled: e.flags & element_flag::ENABLED != 0,
            visible: e.flags & element_flag::VISIBLE != 0,
            secure: e.flags & element_flag::SECURE != 0,
            bounds: e.bounds.into(),
            label,
        });
    }
    // Content rules (`Snapshot::validate`) are checked by the engine after
    // the stale check, so a malformed current snapshot cancels its task
    // instead of leaving it waiting for an answer.
    Ok(Snapshot {
        request_id: raw.request_id,
        generation: raw.generation,
        observation_sequence: raw.observation_sequence,
        geometry_revision: raw.geometry_revision,
        focused_element_id: (raw.focused_element_id != 0).then_some(raw.focused_element_id),
        complete: raw.flags & SWOOP_CMD_SNAPSHOT_COMPLETE != 0,
        elements: out,
    })
}

fn config_value(raw: u64, default: u64) -> u64 {
    if raw == 0 { default } else { raw }
}

fn config_count(raw: u32, default: u32) -> u32 {
    if raw == 0 { default } else { raw }
}

// ----- Introspection and lifecycle ---------------------------------------------

#[unsafe(no_mangle)]
pub extern "C" fn swoop_commands_abi_version() -> u32 {
    COMMANDS_ABI_VERSION
}

#[unsafe(no_mangle)]
pub extern "C" fn swoop_commands_struct_size(struct_tag: u32) -> usize {
    layout(struct_tag).map_or(0, |(size, _)| size)
}

#[unsafe(no_mangle)]
pub extern "C" fn swoop_commands_struct_align(struct_tag: u32) -> usize {
    layout(struct_tag).map_or(0, |(_, align)| align)
}

/// # Safety
/// `config` must be null or readable. `out_handle` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_create(
    config: *const SwoopCommandsConfig,
    out_handle: *mut *mut SwoopCommands,
) -> SwoopCommandStatus {
    guard(|| {
        if out_handle.is_null() {
            return SWOOP_CMD_ERR_NULL_POINTER;
        }
        // SAFETY: checked non-null.
        unsafe { out_handle.write(ptr::null_mut()) };
        let mut cfg = CommandConfig::default();
        if !config.is_null() {
            // SAFETY: non-null and readable per the contract.
            let raw = unsafe { config.read() };
            if raw.abi_version != COMMANDS_ABI_VERSION
                || raw.struct_size as usize != size_of::<SwoopCommandsConfig>()
            {
                return SWOOP_CMD_ERR_ABI_MISMATCH;
            }
            if raw.reserved != 0 {
                return SWOOP_CMD_ERR_INVALID_ARGUMENT;
            }
            let d = CommandConfig::default();
            cfg = CommandConfig {
                idle_timeout_ns: config_value(raw.idle_timeout_ns, d.idle_timeout_ns),
                approval_timeout_ns: config_value(raw.approval_timeout_ns, d.approval_timeout_ns),
                verification_timeout_ns: config_value(
                    raw.verification_timeout_ns,
                    d.verification_timeout_ns,
                ),
                verification_requery_ns: config_value(
                    raw.verification_requery_ns,
                    d.verification_requery_ns,
                ),
                provider_timeout_ns: config_value(raw.provider_timeout_ns, d.provider_timeout_ns),
                task_budget_ns: config_value(raw.task_budget_ns, d.task_budget_ns),
                max_recording_ns: config_value(raw.max_recording_ns, d.max_recording_ns),
                voice_finalization_ns: d.voice_finalization_ns,
                max_primitives: config_count(raw.max_primitives, d.max_primitives),
                max_model_requests: config_count(raw.max_model_requests, d.max_model_requests),
                max_resolutions: config_count(raw.max_resolutions, d.max_resolutions),
            };
        }
        let session = match CommandSession::new(cfg) {
            Ok(session) => session,
            Err(error) => return status_for(error),
        };
        let handle = Box::new(SwoopCommands {
            magic: HANDLE_MAGIC,
            poisoned: false,
            session,
        });
        // SAFETY: checked non-null above.
        unsafe { out_handle.write(Box::into_raw(handle)) };
        SWOOP_CMD_OK
    })
}

/// # Safety
/// `handle` must be null or a live handle. It must not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_destroy(handle: *mut SwoopCommands) {
    if handle.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the pointer came from Box::into_raw in swoop_commands_create.
        let mut boxed = unsafe { Box::from_raw(handle) };
        if boxed.magic != HANDLE_MAGIC {
            // Not ours: leak rather than free foreign memory.
            std::mem::forget(boxed);
            return;
        }
        boxed.magic = 0;
        drop(boxed);
    }));
}

/// # Safety
/// `handle` must be a live handle. Out pointers may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_state(
    handle: *mut SwoopCommands,
    out_state: *mut u32,
    out_mode: *mut u32,
    out_generation: *mut u64,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract; each out pointer is checked before writing.
    unsafe {
        with_session(handle, |s| {
            if !out_state.is_null() {
                out_state.write(s.state() as u32);
            }
            if !out_mode.is_null() {
                out_mode.write(s.mode() as u32);
            }
            if !out_generation.is_null() {
                out_generation.write(s.generation());
            }
            SWOOP_CMD_OK
        })
    }
}

// ----- Session ------------------------------------------------------------------

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_start(
    handle: *mut SwoopCommands,
    session_id: u64,
    target_id: u64,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.start(session_id, target_id, now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_stop(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| Ok(s.stop(now_ns))) }
}

/// # Safety
/// `status` must point to `count` readable bytes; `count` must equal the
/// capability slot count. `handle` must be live and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_set_capabilities(
    handle: *mut SwoopCommands,
    status: *const u8,
    count: usize,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    guard(|| {
        if status.is_null() {
            return SWOOP_CMD_ERR_NULL_POINTER;
        }
        if count != CAPABILITY_SLOTS {
            return SWOOP_CMD_ERR_INVALID_ARGUMENT;
        }
        let mut slots = [0u8; CAPABILITY_SLOTS];
        // SAFETY: `status` is readable for `count` == CAPABILITY_SLOTS bytes.
        slots.copy_from_slice(unsafe { std::slice::from_raw_parts(status, count) });
        let Some(capabilities) = Capabilities::from_slots(&slots) else {
            return SWOOP_CMD_ERR_INVALID_ARGUMENT;
        };
        // SAFETY: forwarded caller contract.
        unsafe { decide(handle, out, |s| s.set_capabilities(capabilities, now_ns)) }
    })
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_set_mode(
    handle: *mut SwoopCommands,
    mode: u32,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    let Some(mode) = Mode::from_raw(mode) else {
        return SWOOP_CMD_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.set_mode(mode, now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_update_geometry(
    handle: *mut SwoopCommands,
    geometry_revision: u64,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe {
        decide(handle, out, |s| {
            s.update_geometry(geometry_revision, now_ns)
        })
    }
}

/// # Safety
/// `selection` must be readable, `handle` live and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_set_remote(
    handle: *mut SwoopCommands,
    selection: *const SwoopRemoteSelection,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    let raw = match unsafe { read(selection) } {
        Ok(raw) => raw,
        Err(status) => return status,
    };
    if raw.flags & !(SWOOP_CMD_REMOTE_AVAILABLE | SWOOP_CMD_REMOTE_IMAGES) != 0 || raw.reserved != 0
    {
        return SWOOP_CMD_ERR_INVALID_ARGUMENT;
    }
    let selection = RemoteSelection {
        connection_id: raw.connection_id,
        model_id: raw.model_id,
        available: raw.flags & SWOOP_CMD_REMOTE_AVAILABLE != 0,
        supports_images: raw.flags & SWOOP_CMD_REMOTE_IMAGES != 0,
    };
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.set_remote(selection, now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_set_consent(
    handle: *mut SwoopCommands,
    connection_id: u64,
    model_id: u64,
    consent_flags: u32,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    if consent_flags & !(SWOOP_CMD_CONSENT_TEXT | SWOOP_CMD_CONSENT_IMAGES) != 0 {
        return SWOOP_CMD_ERR_INVALID_ARGUMENT;
    }
    let consent = Consent {
        text: consent_flags & SWOOP_CMD_CONSENT_TEXT != 0,
        images: consent_flags & SWOOP_CMD_CONSENT_IMAGES != 0,
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        decide(handle, out, |s| {
            s.set_consent(connection_id, model_id, consent, now_ns)
        })
    }
}

// ----- Voice and requests -----------------------------------------------------------

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_begin_listening(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.begin_listening(now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_begin_listening_keeping_task(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.begin_listening_keeping_task(now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_cancel_listening(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.cancel_listening(now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_release_listening(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.release_listening(now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_listening_failed(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.listening_failed(now_ns)) }
}

/// # Safety
/// `text` must be readable for `length` bytes (null only when 0). `handle`
/// must be live and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_submit_request(
    handle: *mut SwoopCommands,
    text: *const u8,
    length: usize,
    source: u32,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe {
        submit_text(handle, text, length, source, out, |s, text, source| {
            s.submit_request(text, source, now_ns)
        })
    }
}

/// The same contract as [`swoop_commands_submit_request`]; the text is a
/// free-form goal that always takes the open path (see
/// [`CommandSession::submit_goal`]).
///
/// # Safety
/// `text` must be readable for `length` bytes (null only when 0). `handle`
/// must be live and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_submit_goal(
    handle: *mut SwoopCommands,
    text: *const u8,
    length: usize,
    source: u32,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe {
        submit_text(handle, text, length, source, out, |s, text, source| {
            s.submit_goal(text, source, now_ns)
        })
    }
}

/// Boundary checks shared by the text submissions: the source tag, then the
/// borrowed UTF-8 range, then the engine call.
///
/// # Safety
/// As for [`swoop_commands_submit_request`].
unsafe fn submit_text(
    handle: *mut SwoopCommands,
    text: *const u8,
    length: usize,
    source: u32,
    out: *mut SwoopCommandDecision,
    f: impl FnOnce(&mut CommandSession, &str, RequestSource) -> Result<Decision, CommandError>,
) -> SwoopCommandStatus {
    guard(|| {
        let Some(source) = RequestSource::from_raw(source) else {
            return SWOOP_CMD_ERR_INVALID_ARGUMENT;
        };
        // SAFETY: forwarded caller contract.
        let text = match unsafe { borrow_str(text, length) } {
            Ok(text) => text,
            Err(status) => return status,
        };
        // SAFETY: forwarded caller contract.
        unsafe { decide(handle, out, |s| f(s, text, source)) }
    })
}

/// # Safety
/// `snapshot` must be readable, `elements` readable for `element_count`
/// entries and `labels` for `labels_length` bytes (each null only when its
/// count is 0). `handle` must be live and `out` writable.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn swoop_commands_submit_elements(
    handle: *mut SwoopCommands,
    snapshot: *const SwoopCommandSnapshot,
    elements: *const SwoopCommandElement,
    element_count: usize,
    labels: *const u8,
    labels_length: usize,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    guard(|| {
        // SAFETY: forwarded caller contract.
        let raw = match unsafe { read(snapshot) } {
            Ok(raw) => raw,
            Err(status) => return status,
        };
        if element_count > MAX_ELEMENTS {
            return SWOOP_CMD_ERR_INVALID_ARGUMENT;
        }
        if elements.is_null() && element_count != 0 {
            return SWOOP_CMD_ERR_NULL_POINTER;
        }
        let elements: &[SwoopCommandElement] = if element_count == 0 {
            &[]
        } else {
            // SAFETY: non-null and readable for `element_count` entries.
            unsafe { std::slice::from_raw_parts(elements, element_count) }
        };
        // SAFETY: forwarded caller contract.
        let labels = match unsafe { borrow_bytes(labels, labels_length) } {
            Ok(labels) => labels,
            Err(status) => return status,
        };
        let snapshot = match convert_snapshot(&raw, elements, labels) {
            Ok(snapshot) => snapshot,
            Err(status) => return status,
        };
        // SAFETY: forwarded caller contract.
        unsafe { decide(handle, out, |s| s.submit_elements(snapshot, now_ns)) }
    })
}

// ----- Facts, approval, dispatch and evidence ------------------------------------------

/// Shared conversion for the three facts entry points.
///
/// # Safety
/// `facts` must be readable and `value` readable for `value_length` bytes.
unsafe fn with_facts(
    facts: *const SwoopCommandFacts,
    value: *const u8,
    value_length: usize,
    body: impl FnOnce(Facts) -> SwoopCommandStatus,
) -> SwoopCommandStatus {
    guard(|| {
        // SAFETY: forwarded caller contract.
        let raw = match unsafe { read(facts) } {
            Ok(raw) => raw,
            Err(status) => return status,
        };
        // SAFETY: forwarded caller contract.
        let value = match unsafe { borrow_bytes(value, value_length) } {
            Ok(value) => value,
            Err(status) => return status,
        };
        match convert_facts(&raw, value) {
            Ok(facts) => body(facts),
            Err(status) => status,
        }
    })
}

/// # Safety
/// See [`with_facts`]. `handle` must be live and `out` writable.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn swoop_commands_submit_facts(
    handle: *mut SwoopCommands,
    request_id: u64,
    generation: u64,
    facts: *const SwoopCommandFacts,
    value: *const u8,
    value_length: usize,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe {
        with_facts(facts, value, value_length, |f| {
            decide(handle, out, |s| {
                s.submit_facts(request_id, generation, f, now_ns)
            })
        })
    }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_approve(
    handle: *mut SwoopCommands,
    approval_id: u64,
    payload_digest: u64,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe {
        decide(handle, out, |s| {
            s.approve(approval_id, payload_digest, now_ns)
        })
    }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_reject(
    handle: *mut SwoopCommands,
    approval_id: u64,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.reject(approval_id, now_ns)) }
}

/// # Safety
/// See [`with_facts`]. `handle` must be live and `out` writable.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn swoop_commands_authorize_dispatch(
    handle: *mut SwoopCommands,
    action_id: u64,
    generation: u64,
    facts: *const SwoopCommandFacts,
    value: *const u8,
    value_length: usize,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe {
        with_facts(facts, value, value_length, |f| {
            decide(handle, out, |s| {
                s.authorize_dispatch(action_id, generation, f, now_ns)
            })
        })
    }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_report_dispatch(
    handle: *mut SwoopCommands,
    action_id: u64,
    outcome: u32,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    let Some(outcome) = DispatchOutcome::from_raw(outcome) else {
        return SWOOP_CMD_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        decide(handle, out, |s| {
            s.report_dispatch(action_id, outcome, now_ns)
        })
    }
}

/// # Safety
/// See [`with_facts`]. `handle` must be live and `out` writable.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn swoop_commands_submit_evidence(
    handle: *mut SwoopCommands,
    action_id: u64,
    generation: u64,
    facts: *const SwoopCommandFacts,
    value: *const u8,
    value_length: usize,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe {
        with_facts(facts, value, value_length, |f| {
            decide(handle, out, |s| {
                s.submit_evidence(action_id, generation, &f, now_ns)
            })
        })
    }
}

// ----- Remote assistance -------------------------------------------------------------

/// # Safety
/// `image` must be null or readable. `handle` must be live and `out` writable.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn swoop_commands_payload_ready(
    handle: *mut SwoopCommands,
    request_id: u64,
    generation: u64,
    digest: u64,
    image: *const SwoopCommandImage,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    let image = if image.is_null() {
        None
    } else {
        // SAFETY: non-null and readable per the contract.
        let raw = unsafe { image.read() };
        Some(ImageInfo {
            width: raw.width,
            height: raw.height,
            geometry_revision: raw.geometry_revision,
        })
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        decide(handle, out, |s| {
            s.payload_ready(request_id, generation, digest, image, now_ns)
        })
    }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_provider_failed(
    handle: *mut SwoopCommands,
    request_id: u64,
    generation: u64,
    failure: u32,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    let Some(failure) = ProviderFailure::from_raw(failure) else {
        return SWOOP_CMD_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: forwarded caller contract.
    unsafe {
        decide(handle, out, |s| {
            s.provider_failed(request_id, generation, failure, now_ns)
        })
    }
}

/// # Safety
/// `proposal` must be readable and `explanation` readable for
/// `explanation_length` bytes (null only when 0). `handle` must be live and
/// `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_submit_proposal(
    handle: *mut SwoopCommands,
    proposal: *const SwoopCommandProposal,
    explanation: *const u8,
    explanation_length: usize,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    guard(|| {
        // SAFETY: forwarded caller contract.
        let raw = match unsafe { read(proposal) } {
            Ok(raw) => raw,
            Err(status) => return status,
        };
        // SAFETY: forwarded caller contract.
        let explanation = match unsafe { borrow_str(explanation, explanation_length) } {
            Ok(text) => text,
            Err(status) => return status,
        };
        let input = ProposalInput {
            request_id: raw.request_id,
            generation: raw.generation,
            kind: raw.kind,
            fields: raw.fields,
            element_ref: raw.element_ref,
            direction: raw.direction,
            text_offset: raw.text_offset,
            text_length: raw.text_length,
            rect: raw.rect.into(),
        };
        // SAFETY: forwarded caller contract.
        unsafe {
            decide(handle, out, |s| {
                s.submit_proposal(&input, explanation, now_ns)
            })
        }
    })
}

// ----- Interruption and time ---------------------------------------------------------

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_input(
    handle: *mut SwoopCommands,
    kind: u32,
    destination: u32,
    provenance: u32,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    let (Some(kind), Some(destination), Some(provenance)) = (
        InputKind::from_raw(kind),
        InputDestination::from_raw(destination),
        Provenance::from_raw(provenance),
    ) else {
        return SWOOP_CMD_ERR_INVALID_ARGUMENT;
    };
    let event = InputEvent {
        kind,
        destination,
        provenance,
    };
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.input(event, now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_escape(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.escape(now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_resume(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.resume(now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_draft_edited(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.draft_edited(now_ns)) }
}

/// # Safety
/// `handle` must be a live handle and `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_poll(
    handle: *mut SwoopCommands,
    now_ns: u64,
    out: *mut SwoopCommandDecision,
) -> SwoopCommandStatus {
    // SAFETY: forwarded caller contract.
    unsafe { decide(handle, out, |s| s.poll(now_ns)) }
}

// ----- Copy-out helpers ------------------------------------------------------------------

/// Copies the user text bound to `id` (see `CommandSession::text_for`).
/// Always reports the full length in `out_length`. Returns
/// `SWOOP_CMD_ERR_CAPACITY` when `buffer` is null or too small.
///
/// # Safety
/// `buffer` must be null or writable for `capacity` bytes; `out_length`
/// writable. `handle` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_copy_text(
    handle: *mut SwoopCommands,
    id: u64,
    buffer: *mut u8,
    capacity: usize,
    out_length: *mut usize,
) -> SwoopCommandStatus {
    if out_length.is_null() {
        return SWOOP_CMD_ERR_NULL_POINTER;
    }
    // SAFETY: forwarded caller contract; buffers are checked before writing.
    unsafe {
        with_session(handle, |s| {
            let Some(text) = s.text_for(id) else {
                out_length.write(0);
                return SWOOP_CMD_ERR_STALE;
            };
            out_length.write(text.len());
            if buffer.is_null() || capacity < text.len() {
                return SWOOP_CMD_ERR_CAPACITY;
            }
            ptr::copy_nonoverlapping(text.as_ptr(), buffer, text.len());
            SWOOP_CMD_OK
        })
    }
}

/// Copies the element IDs of the latest clarification or payload request.
/// Always reports the full count in `out_count`.
///
/// # Safety
/// `ids` must be null or writable for `capacity` entries; `out_count`
/// writable. `handle` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swoop_commands_copy_candidates(
    handle: *mut SwoopCommands,
    ids: *mut u64,
    capacity: usize,
    out_count: *mut usize,
) -> SwoopCommandStatus {
    if out_count.is_null() {
        return SWOOP_CMD_ERR_NULL_POINTER;
    }
    // SAFETY: forwarded caller contract; buffers are checked before writing.
    unsafe {
        with_session(handle, |s| {
            let candidates = s.candidates();
            out_count.write(candidates.len());
            if candidates.is_empty() {
                return SWOOP_CMD_OK;
            }
            if ids.is_null() || capacity < candidates.len() {
                return SWOOP_CMD_ERR_CAPACITY;
            }
            ptr::copy_nonoverlapping(candidates.as_ptr(), ids, candidates.len());
            SWOOP_CMD_OK
        })
    }
}

#[cfg(test)]
mod tests {
    use super::super::grammar::Direction;
    use super::*;

    #[test]
    fn status_codes_match_the_observation_abi() {
        use crate::ffi;
        assert_eq!(SWOOP_CMD_OK, ffi::SWOOP_OK);
        assert_eq!(SWOOP_CMD_ERR_NULL_POINTER, ffi::SWOOP_ERR_NULL_POINTER);
        assert_eq!(SWOOP_CMD_ERR_ABI_MISMATCH, ffi::SWOOP_ERR_ABI_MISMATCH);
        assert_eq!(
            SWOOP_CMD_ERR_INVALID_ARGUMENT,
            ffi::SWOOP_ERR_INVALID_ARGUMENT
        );
        assert_eq!(SWOOP_CMD_ERR_INVALID_STATE, ffi::SWOOP_ERR_INVALID_STATE);
        assert_eq!(SWOOP_CMD_ERR_STALE, ffi::SWOOP_ERR_STALE);
        assert_eq!(SWOOP_CMD_ERR_CAPACITY, ffi::SWOOP_ERR_CAPACITY);
        assert_eq!(SWOOP_CMD_ERR_POISONED, ffi::SWOOP_ERR_POISONED);
        assert_eq!(SWOOP_CMD_ERR_PANIC, ffi::SWOOP_ERR_PANIC);
    }

    #[test]
    fn layouts_are_stable() {
        assert_eq!(layout(struct_tag::CONFIG), Some((80, 8)));
        assert_eq!(layout(struct_tag::RECT), Some((32, 8)));
        assert_eq!(layout(struct_tag::DECISION), Some((144, 8)));
        assert_eq!(layout(struct_tag::ELEMENT), Some((72, 8)));
        assert_eq!(layout(struct_tag::SNAPSHOT), Some((48, 8)));
        assert_eq!(layout(struct_tag::FACTS), Some((96, 8)));
        assert_eq!(layout(struct_tag::PROPOSAL), Some((72, 8)));
        assert_eq!(layout(struct_tag::REMOTE_SELECTION), Some((24, 8)));
        assert_eq!(layout(struct_tag::IMAGE), Some((16, 8)));
        assert_eq!(layout(0), None);
    }

    #[test]
    fn direction_tags_are_stable() {
        assert_eq!(Direction::Up as u32, 1);
        assert_eq!(Direction::Down as u32, 2);
    }
}
