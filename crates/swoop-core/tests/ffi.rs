//! C ABI boundary: lifecycle, validation and one scenario end to end.
//!
//! Every unsafe call here passes valid handles and buffers (or deliberately
//! null pointers to test rejection), so blocks are not annotated individually.
#![allow(clippy::undocumented_unsafe_blocks)]

use std::ptr;

use swoop_core::ffi::*;

const MS: u64 = 1_000_000;

fn engine() -> *mut SwoopEngine {
    let mut handle = ptr::null_mut();
    // SAFETY: valid out pointer, null config selects defaults.
    assert_eq!(
        unsafe { swoop_engine_create(ptr::null(), &mut handle) },
        SWOOP_OK
    );
    assert!(!handle.is_null());
    handle
}

fn capabilities(capture: u8) -> SwoopCapabilities {
    let mut caps = SwoopCapabilities { status: [3; 16] };
    caps.status[0] = 0; // target selection
    caps.status[2] = capture; // visual capture
    caps
}

fn scope(session_id: u64) -> SwoopScope {
    SwoopScope {
        session_id,
        target_id: 42,
        geometry_revision: 1,
        transform: SwoopTransform {
            image_width: 1600,
            image_height: 1000,
            content: SwoopPixelRect {
                x: 0,
                y: 0,
                width: 1600,
                height: 1000,
            },
            window_width: 800.0,
            window_height: 500.0,
            window_origin_x: -1440.0,
            window_origin_y: -200.0,
        },
    }
}

fn frame(sequence: u64, time: u64, damage_kind: u32) -> SwoopFrame {
    SwoopFrame {
        sequence,
        capture_time_ns: time,
        session_id: 1,
        target_id: 42,
        geometry_revision: 1,
        pixel_width: 1600,
        pixel_height: 1000,
        status: 1,
        damage_kind,
    }
}

#[test]
fn repeated_create_and_destroy() {
    for _ in 0..10_000 {
        let handle = engine();
        // SAFETY: handle from create, destroyed exactly once.
        unsafe { swoop_engine_destroy(handle) };
    }
    // SAFETY: null is accepted.
    unsafe { swoop_engine_destroy(ptr::null_mut()) };
}

#[test]
fn version_and_config_validation() {
    assert_eq!(swoop_abi_version(), 4);
    let mut handle = ptr::null_mut();
    let mut config = SwoopEngineConfig {
        abi_version: 3,
        struct_size: std::mem::size_of::<SwoopEngineConfig>() as u32,
        ..Default::default()
    };
    // SAFETY: valid pointers.
    assert_eq!(
        unsafe { swoop_engine_create(&config, &mut handle) },
        SWOOP_ERR_ABI_MISMATCH
    );
    assert!(handle.is_null());
    config.abi_version = 4;
    config.struct_size = 8;
    // SAFETY: valid pointers.
    assert_eq!(
        unsafe { swoop_engine_create(&config, &mut handle) },
        SWOOP_ERR_ABI_MISMATCH
    );
    config.struct_size = std::mem::size_of::<SwoopEngineConfig>() as u32;
    config.release_grace_ns = 10 * MS;
    // SAFETY: valid pointers.
    assert_eq!(
        unsafe { swoop_engine_create(&config, &mut handle) },
        SWOOP_OK
    );
    // SAFETY: handle from create.
    unsafe { swoop_engine_destroy(handle) };
    // SAFETY: null out pointer is rejected before any write.
    assert_eq!(
        unsafe { swoop_engine_create(ptr::null(), ptr::null_mut()) },
        SWOOP_ERR_NULL_POINTER
    );
}

#[test]
fn null_and_invalid_inputs_are_rejected() {
    let handle = engine();
    let mut update = SwoopCaptureUpdate::default();
    let mut observation = SwoopObservation::default();
    let mut regions = [SwoopPixelRect::default(); 16];
    let mut decision = SwoopFrameDecision::default();
    let mut result = 0u32;
    // SAFETY: every pointer is either valid or deliberately null.
    unsafe {
        assert_eq!(
            swoop_engine_poll(ptr::null_mut(), 0, &mut update),
            SWOOP_ERR_NULL_POINTER
        );
        assert_eq!(
            swoop_engine_poll(handle, 0, ptr::null_mut()),
            SWOOP_ERR_NULL_POINTER
        );
        assert_eq!(
            swoop_engine_begin_scope(handle, ptr::null(), 0, &mut update),
            SWOOP_ERR_NULL_POINTER
        );
        let mut bad = scope(1);
        bad.transform.content.width = 5000;
        assert_eq!(
            swoop_engine_begin_scope(handle, &bad, 0, &mut update),
            SWOOP_ERR_INVALID_ARGUMENT
        );
        assert_eq!(
            swoop_engine_end_scope(handle, 99, 0, &mut update),
            SWOOP_ERR_INVALID_ARGUMENT
        );
        assert_eq!(
            swoop_engine_acquire_capture(handle, 7, 0, &mut update),
            SWOOP_ERR_INVALID_ARGUMENT
        );
        assert_eq!(
            swoop_engine_acquire_capture(handle, 0, 0, &mut update),
            SWOOP_ERR_INVALID_STATE
        );
        assert_eq!(
            swoop_engine_take_observation(handle, 0, 0, &mut observation, regions.as_mut_ptr(), 4),
            SWOOP_ERR_CAPACITY
        );
        assert_eq!(
            swoop_engine_acknowledge(handle, 0, 1, 9, &mut result),
            SWOOP_ERR_INVALID_ARGUMENT
        );

        let mut caps = capabilities(0);
        caps.status[5] = 200;
        assert_eq!(
            swoop_engine_set_capabilities(handle, &caps, 0, &mut update),
            SWOOP_ERR_INVALID_ARGUMENT
        );

        let mut f = frame(1, 0, 1);
        assert_eq!(
            swoop_engine_submit_frame(handle, &f, ptr::null(), 1, &mut decision),
            SWOOP_ERR_NULL_POINTER
        );
        assert_eq!(
            swoop_engine_submit_frame(handle, &f, regions.as_ptr(), 5000, &mut decision),
            SWOOP_ERR_INVALID_ARGUMENT
        );
        f.status = 0;
        assert_eq!(
            swoop_engine_submit_frame(handle, &f, ptr::null(), 0, &mut decision),
            SWOOP_ERR_INVALID_ARGUMENT
        );
        f.status = 1;
        f.damage_kind = 77;
        assert_eq!(
            swoop_engine_submit_frame(handle, &f, ptr::null(), 0, &mut decision),
            SWOOP_ERR_INVALID_ARGUMENT
        );

        let mut width = 0;
        let mut height = 0;
        assert_eq!(
            swoop_recommended_capture_size(f64::NAN, 1.0, 2.0, 1600, &mut width, &mut height),
            SWOOP_ERR_INVALID_ARGUMENT
        );
        assert_eq!(
            swoop_recommended_capture_size(1440.0, 900.0, 2.0, 1600, &mut width, &mut height),
            SWOOP_OK
        );
        assert_eq!((width, height), (1600, 1000));
        swoop_engine_destroy(handle);
    }
}

#[test]
fn slow_consumer_scenario_through_the_abi() {
    let handle = engine();
    let mut update = SwoopCaptureUpdate::default();
    let mut decision = SwoopFrameDecision::default();
    let mut observation = SwoopObservation::default();
    let mut regions = [SwoopPixelRect::default(); 16];
    let mut result = 0u32;
    let search = SwoopPixelRect {
        x: 100,
        y: 80,
        width: 400,
        height: 60,
    };
    let menu = SwoopPixelRect {
        x: 900,
        y: 140,
        width: 300,
        height: 400,
    };
    // SAFETY: valid handle and pointers throughout.
    unsafe {
        assert_eq!(
            swoop_engine_set_capabilities(handle, &capabilities(0), 0, &mut update),
            SWOOP_OK
        );
        assert_eq!(
            swoop_engine_begin_scope(handle, &scope(1), 0, &mut update),
            SWOOP_OK
        );
        assert_eq!(
            swoop_engine_acquire_capture(handle, 0, 0, &mut update),
            SWOOP_OK
        );
        assert_eq!(update.command, 1, "start");
        assert_eq!(
            swoop_engine_submit_frame(handle, &frame(1, 0, 3), ptr::null(), 0, &mut decision),
            SWOOP_OK
        );
        assert_eq!(
            swoop_engine_take_observation(
                handle,
                0,
                MS,
                &mut observation,
                regions.as_mut_ptr(),
                16
            ),
            SWOOP_OK
        );
        assert_eq!((observation.kind, observation.full_reason), (3, 1));
        assert_eq!(
            swoop_engine_acknowledge(handle, 0, observation.ticket, 1, &mut result),
            SWOOP_OK
        );
        assert_eq!(result, 1);

        swoop_engine_submit_frame(handle, &frame(2, 10 * MS, 1), &search, 1, &mut decision);
        assert_eq!(decision.disposition, 1);
        swoop_engine_submit_frame(handle, &frame(3, 20 * MS, 1), &menu, 1, &mut decision);
        swoop_engine_take_observation(
            handle,
            0,
            30 * MS,
            &mut observation,
            regions.as_mut_ptr(),
            16,
        );
        assert_eq!(observation.kind, 2);
        assert_eq!(observation.frame_sequence, 3);
        assert_eq!(observation.retry_at_ns, SWOOP_NO_DEADLINE);
        let delivered = &regions[..observation.region_count as usize];
        assert!(delivered.contains(&search) && delivered.contains(&menu));

        // Duplicate acknowledgement is ignored.
        swoop_engine_acknowledge(handle, 0, observation.ticket, 1, &mut result);
        assert_eq!(result, 1);
        swoop_engine_acknowledge(handle, 0, observation.ticket, 1, &mut result);
        assert_eq!(result, 3);

        let mut mapped = SwoopPointRect::default();
        assert_eq!(
            swoop_engine_map_pixel_rect(handle, 1, &search, &mut mapped),
            SWOOP_OK
        );
        assert_eq!(
            mapped,
            SwoopPointRect {
                x: 50.0,
                y: 40.0,
                width: 200.0,
                height: 30.0
            }
        );
        assert_eq!(
            swoop_engine_map_pixel_rect(handle, 2, &search, &mut mapped),
            SWOOP_ERR_STALE
        );

        let mut stats = SwoopObservationStats::default();
        assert_eq!(swoop_engine_stats(handle, &mut stats), SWOOP_OK);
        assert_eq!(stats.observations_delivered, 2);
        assert_eq!(stats.acknowledgements_ignored, 1);

        assert_eq!(
            swoop_engine_release_capture(handle, 0, 40 * MS, &mut update),
            SWOOP_OK
        );
        assert_eq!(update.next_deadline_ns, 540 * MS);
        assert_eq!(swoop_engine_poll(handle, 540 * MS, &mut update), SWOOP_OK);
        assert_eq!(update.command, 2, "stop after grace");
        assert_eq!(
            swoop_engine_poll(handle, 539 * MS, &mut update),
            SWOOP_ERR_INVALID_ARGUMENT,
            "time went backwards"
        );
        assert_eq!(
            swoop_engine_end_scope(handle, 1, 600 * MS, &mut update),
            SWOOP_OK
        );
        swoop_engine_destroy(handle);
    }
}
