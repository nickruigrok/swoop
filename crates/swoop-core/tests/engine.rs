//! Engine behavior through the public Rust API with injected time.
#![cfg(test)]

use swoop_core::*;

const MS: u64 = 1_000_000;

fn transform() -> ObservationTransform {
    ObservationTransform {
        image_width: 1600,
        image_height: 1000,
        content: PixelRect::new(0, 0, 1600, 1000),
        window_width: 800.0,
        window_height: 500.0,
        window_origin_x: -1440.0,
        window_origin_y: 120.0,
    }
}

fn capture_caps() -> Capabilities {
    Capabilities::default()
        .with(Capability::TargetSelection, CapabilityStatus::Available)
        .with(Capability::VisualCapture, CapabilityStatus::Available)
}

struct Harness {
    engine: Engine,
    sequence: u64,
    revision: u64,
}

impl Harness {
    fn new() -> Self {
        let mut engine = Engine::default();
        engine.set_capabilities(capture_caps(), 0).unwrap();
        let update = engine
            .begin_scope(
                ScopeSpec {
                    session_id: 1,
                    target_id: 7,
                    geometry_revision: 1,
                    transform: transform(),
                },
                0,
            )
            .unwrap();
        assert_eq!(update.command, CaptureCommand::None);
        Self {
            engine,
            sequence: 0,
            revision: 1,
        }
    }

    fn frame(
        &mut self,
        time: u64,
        status: FrameStatus,
        damage: DamageKind,
        rects: &[PixelRect],
    ) -> FrameDecision {
        self.sequence += 1;
        self.submit(self.sequence, time, status, damage, rects)
    }

    fn submit(
        &mut self,
        sequence: u64,
        time: u64,
        status: FrameStatus,
        damage: DamageKind,
        rects: &[PixelRect],
    ) -> FrameDecision {
        let info = FrameInfo {
            sequence,
            capture_time_ns: time,
            session_id: 1,
            target_id: 7,
            geometry_revision: self.revision,
            pixel_width: 1600,
            pixel_height: 1000,
            status,
            damage,
        };
        self.engine.submit_frame(&info, rects).unwrap()
    }

    fn changed(&mut self, time: u64, rects: &[PixelRect]) -> FrameDecision {
        self.frame(time, FrameStatus::Complete, DamageKind::Known, rects)
    }

    fn take(&mut self, consumer: Consumer, time: u64) -> Observation {
        self.engine.take_observation(consumer, time).unwrap()
    }

    fn consume_baseline(&mut self, consumer: Consumer, time: u64) {
        let observation = self.take(consumer, time);
        assert_eq!(observation.kind, ObservationKind::Full);
        assert_eq!(
            self.engine
                .acknowledge(consumer, observation.ticket, ConsumeOutcome::Processed),
            AckResult::Accepted
        );
    }
}

const SEARCH: PixelRect = PixelRect::new(100, 80, 400, 60);
const MENU: PixelRect = PixelRect::new(900, 140, 300, 400);
const ITEM: PixelRect = PixelRect::new(900, 260, 300, 40);
const LATER: PixelRect = PixelRect::new(40, 900, 200, 40);

#[test]
fn slow_consumer_receives_every_change_with_newest_pixels() {
    let mut h = Harness::new();
    assert_eq!(
        h.engine
            .acquire_capture(Consumer::Verifier, 0)
            .unwrap()
            .command,
        CaptureCommand::Start
    );
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Verifier, MS);

    // A: search field changes, B: menu opens, C: item highlights. Consumer stalls.
    h.changed(16 * MS, &[SEARCH]);
    h.changed(33 * MS, &[MENU]);
    h.frame(40 * MS, FrameStatus::Idle, DamageKind::Known, &[]);
    h.changed(50 * MS, &[ITEM]);

    let observation = h.take(Consumer::Verifier, 60 * MS);
    assert_eq!(observation.kind, ObservationKind::Regions);
    assert_eq!(observation.frame_sequence, 5, "bound to C's pixels");
    let delivered = observation.regions.clone();
    for rect in [SEARCH, MENU, ITEM] {
        let mut set = observation::DamageSet::new();
        for r in &delivered {
            set.add(*r);
        }
        assert!(set.covers(&rect), "{rect:?} missing from {delivered:?}");
    }

    // D arrives while C is processed; acknowledging C must preserve D.
    h.changed(70 * MS, &[LATER]);
    assert_eq!(
        h.take(Consumer::Verifier, 71 * MS).kind,
        ObservationKind::Busy
    );
    assert_eq!(
        h.engine.acknowledge(
            Consumer::Verifier,
            observation.ticket,
            ConsumeOutcome::Processed
        ),
        AckResult::Accepted
    );
    let next = h.take(Consumer::Verifier, 80 * MS);
    assert_eq!(next.kind, ObservationKind::Regions);
    assert_eq!(next.regions, vec![LATER]);
}

#[test]
fn failed_consumption_requeues_changes() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Verifier, MS);
    h.changed(10 * MS, &[SEARCH]);
    let first = h.take(Consumer::Verifier, 11 * MS);
    h.changed(12 * MS, &[LATER]);
    assert_eq!(
        h.engine
            .acknowledge(Consumer::Verifier, first.ticket, ConsumeOutcome::Failed),
        AckResult::Requeued
    );
    let retry = h.take(Consumer::Verifier, 13 * MS);
    assert_eq!(retry.kind, ObservationKind::Regions);
    assert!(retry.regions.contains(&SEARCH) && retry.regions.contains(&LATER));
}

#[test]
fn static_content_produces_no_new_observations() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Model, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Model, MS);
    // Sixty seconds of idle samples and change-free complete frames.
    for second in 1..=60u64 {
        let decision = h.frame(
            second * 1_000 * MS,
            FrameStatus::Idle,
            DamageKind::Known,
            &[],
        );
        assert_eq!(decision.disposition, FrameDisposition::Idle);
        let decision = h.changed(second * 1_000 * MS + 1, &[]);
        assert_eq!(decision.disposition, FrameDisposition::Unchanged);
        assert_eq!(
            h.take(Consumer::Model, second * 1_000 * MS + 2).kind,
            ObservationKind::Unchanged
        );
    }
    let stats = h.engine.stats();
    assert_eq!(stats.observations_delivered, 1, "only the initial overview");
    assert_eq!(stats.observations_unchanged, 60);
}

#[test]
fn scrolling_defers_model_but_not_verifier_until_settled() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.engine.acquire_capture(Consumer::Model, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Verifier, MS);
    h.consume_baseline(Consumer::Model, MS);

    // Scrolling list: 40% of the content changes every 16 ms.
    let list = PixelRect::new(0, 200, 1600, 400);
    let mut time = 100 * MS;
    let first = h.changed(time, &[list]);
    assert_eq!(first.motion, MotionState::Moving);
    for _ in 0..10 {
        time += 16 * MS;
        assert_eq!(h.changed(time, &[list]).motion, MotionState::Moving);
        let deferred = h.take(Consumer::Model, time + 1);
        assert_eq!(deferred.kind, ObservationKind::Deferred);
        assert_eq!(
            deferred.retry_at_ns,
            Some(time + 100 * MS),
            "settle deadline"
        );
    }
    // Verifier is never deferred: the exact action target stays high priority.
    let verifier = h.take(Consumer::Verifier, time + 2);
    assert_eq!(verifier.kind, ObservationKind::Regions);
    h.engine.acknowledge(
        Consumer::Verifier,
        verifier.ticket,
        ConsumeOutcome::Processed,
    );

    // Exactly at the settle deadline the model receives one fresh observation.
    let settled = h.take(Consumer::Model, time + 100 * MS);
    assert_eq!(settled.kind, ObservationKind::Regions);
    assert_eq!(settled.regions, vec![list]);
    assert_eq!(h.engine.motion_state(), MotionState::Still);
}

#[test]
fn continuous_motion_reassesses_every_500ms() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Model, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Model, MS);
    let video = PixelRect::new(0, 0, 1600, 600);
    let mut delivered = Vec::new();
    let mut time = 10 * MS;
    while time < 2_000 * MS {
        h.changed(time, &[video]);
        let observation = h.take(Consumer::Model, time + 1);
        if observation.kind == ObservationKind::Regions {
            delivered.push(time);
            h.engine.acknowledge(
                Consumer::Model,
                observation.ticket,
                ConsumeOutcome::Processed,
            );
        }
        time += 33 * MS;
    }
    assert!(
        (3..=4).contains(&delivered.len()),
        "expected one observation per 500 ms of continuous motion, got {delivered:?}"
    );
    for pair in delivered.windows(2) {
        assert!(pair[1] - pair[0] >= 500 * MS);
    }
}

#[test]
fn four_sizeable_updates_within_window_indicate_motion() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Model, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    // 10,000 square points = 40,000 px at 2x; 1% of the window = 16,000 px.
    let sizeable = PixelRect::new(0, 0, 200, 80);
    let small = PixelRect::new(0, 0, 100, 100);
    assert_eq!(h.changed(100 * MS, &[small]).motion, MotionState::Still);
    for (index, time) in [200u64, 300, 400].iter().enumerate() {
        assert_eq!(
            h.changed(time * MS, &[sizeable]).motion,
            MotionState::Still,
            "update {index}"
        );
    }
    assert_eq!(h.changed(450 * MS, &[sizeable]).motion, MotionState::Moving);
}

#[test]
fn resize_invalidates_baseline_transform_and_outstanding_tickets() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Verifier, MS);
    h.changed(10 * MS, &[SEARCH]);
    let in_flight = h.take(Consumer::Verifier, 11 * MS);
    assert!(h.engine.map_pixel_rect(1, &SEARCH).is_ok());

    let mut resized = transform();
    resized.image_width = 1200;
    resized.content = PixelRect::new(0, 0, 1200, 1000);
    resized.window_width = 600.0;
    h.engine.update_geometry(2, resized, 20 * MS).unwrap();
    assert_eq!(h.engine.map_pixel_rect(1, &SEARCH), Err(EngineError::Stale));
    assert_eq!(
        h.engine.acknowledge(
            Consumer::Verifier,
            in_flight.ticket,
            ConsumeOutcome::Processed
        ),
        AckResult::Ignored,
        "late acknowledgement for the old geometry"
    );
    // Frames still tagged with the old revision are stale.
    assert_eq!(
        h.changed(21 * MS, &[SEARCH]).disposition,
        FrameDisposition::Stale
    );
    assert_eq!(
        h.take(Consumer::Verifier, 22 * MS).kind,
        ObservationKind::NothingAvailable
    );

    h.revision = 2;
    let info = FrameInfo {
        sequence: 100,
        capture_time_ns: 30 * MS,
        session_id: 1,
        target_id: 7,
        geometry_revision: 2,
        pixel_width: 1200,
        pixel_height: 1000,
        status: FrameStatus::Complete,
        damage: DamageKind::Known,
    };
    h.engine.submit_frame(&info, &[SEARCH]).unwrap();
    let fresh = h.take(Consumer::Verifier, 31 * MS);
    assert_eq!(fresh.kind, ObservationKind::Full);
    assert_eq!(fresh.full_reason, FullReason::GeometryChanged);
    assert_eq!(fresh.regions, vec![PixelRect::new(0, 0, 1200, 1000)]);
}

#[test]
fn geometry_revision_must_increase_and_frames_cannot_skip_ahead() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    assert!(h.engine.update_geometry(1, transform(), MS).is_err());
    h.revision = 2;
    let info = FrameInfo {
        sequence: 1,
        capture_time_ns: MS,
        session_id: 1,
        target_id: 7,
        geometry_revision: 2,
        pixel_width: 1600,
        pixel_height: 1000,
        status: FrameStatus::Complete,
        damage: DamageKind::Known,
    };
    assert!(matches!(
        h.engine.submit_frame(&info, &[]),
        Err(EngineError::InvalidArgument(_))
    ));
}

#[test]
fn lost_frames_and_metadata_force_a_conservative_refresh() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Verifier, MS);

    // Sequence gap: frames 2 and 3 were lost.
    let decision = h.submit(
        4,
        10 * MS,
        FrameStatus::Complete,
        DamageKind::Known,
        &[SEARCH],
    );
    h.sequence = 4;
    assert_eq!(decision.disposition, FrameDisposition::Discontinuity);
    assert_ne!(decision.flags & observation::frame_flags::SEQUENCE_GAP, 0);
    let observation = h.take(Consumer::Verifier, 11 * MS);
    assert_eq!(
        (observation.kind, observation.full_reason),
        (ObservationKind::Full, FullReason::Discontinuity)
    );
    h.engine.acknowledge(
        Consumer::Verifier,
        observation.ticket,
        ConsumeOutcome::Processed,
    );

    // Missing damage metadata: full candidate, flagged for local comparison.
    let decision = h.frame(20 * MS, FrameStatus::Complete, DamageKind::Unknown, &[]);
    assert_ne!(decision.flags & observation::frame_flags::UNKNOWN_DAMAGE, 0);
    let observation = h.take(Consumer::Verifier, 21 * MS);
    assert_eq!(
        (observation.kind, observation.full_reason),
        (ObservationKind::Full, FullReason::UnknownDamage)
    );
    h.engine.acknowledge(
        Consumer::Verifier,
        observation.ticket,
        ConsumeOutcome::Processed,
    );

    // More than 64 rectangles: conservative whole frame.
    let many: Vec<PixelRect> = (0..65).map(|i| PixelRect::new(i * 20, 0, 10, 10)).collect();
    let decision = h.changed(30 * MS, &many);
    assert_ne!(
        decision.flags & observation::frame_flags::CONSERVATIVE_FULL,
        0
    );
    let observation = h.take(Consumer::Verifier, 31 * MS);
    assert_eq!(
        (observation.kind, observation.full_reason),
        (ObservationKind::Full, FullReason::ManyChanges)
    );
    h.engine.acknowledge(
        Consumer::Verifier,
        observation.ticket,
        ConsumeOutcome::Processed,
    );

    // Capture suspended (window hidden or display disconnected): no stale pixels remain.
    let decision = h.frame(40 * MS, FrameStatus::Suspended, DamageKind::Known, &[]);
    assert_eq!(decision.disposition, FrameDisposition::Discontinuity);
    assert_eq!(
        h.take(Consumer::Verifier, 41 * MS).kind,
        ObservationKind::NothingAvailable
    );
    h.changed(50 * MS, &[]);
    let observation = h.take(Consumer::Verifier, 51 * MS);
    assert_eq!(
        (observation.kind, observation.full_reason),
        (ObservationKind::Full, FullReason::Discontinuity)
    );
}

#[test]
fn mismatched_pixel_dimensions_are_never_applied() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Verifier, MS);
    h.sequence += 1;
    let info = FrameInfo {
        sequence: h.sequence,
        capture_time_ns: 10 * MS,
        session_id: 1,
        target_id: 7,
        geometry_revision: 1,
        pixel_width: 1599,
        pixel_height: 1000,
        status: FrameStatus::Complete,
        damage: DamageKind::Known,
    };
    let decision = h.engine.submit_frame(&info, &[SEARCH]).unwrap();
    assert_ne!(
        decision.flags & observation::frame_flags::GEOMETRY_MISMATCH,
        0
    );
    assert_eq!(
        h.take(Consumer::Verifier, 11 * MS).kind,
        ObservationKind::NothingAvailable
    );
}

#[test]
fn release_on_idle_and_immediate_stop() {
    let mut h = Harness::new();
    assert_eq!(
        h.engine
            .acquire_capture(Consumer::Verifier, 0)
            .unwrap()
            .command,
        CaptureCommand::Start
    );
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    let update = h
        .engine
        .release_capture(Consumer::Verifier, 100 * MS)
        .unwrap();
    assert_eq!(update.next_deadline_ns, Some(600 * MS));
    assert_eq!(
        h.engine.poll(599 * MS).unwrap().command,
        CaptureCommand::None
    );
    assert_eq!(
        h.engine.poll(600 * MS).unwrap().command,
        CaptureCommand::Stop
    );
    // Late frames after the stream stopped are ignored.
    assert_eq!(
        h.changed(601 * MS, &[SEARCH]).disposition,
        FrameDisposition::Stale
    );

    // Re-acquire restarts and requires a fresh overview.
    assert_eq!(
        h.engine
            .acquire_capture(Consumer::Verifier, 700 * MS)
            .unwrap()
            .command,
        CaptureCommand::Start
    );
    assert_eq!(
        h.take(Consumer::Verifier, 701 * MS).kind,
        ObservationKind::NothingAvailable
    );

    // Ending the scope stops immediately without waiting for the grace period.
    assert_eq!(
        h.engine
            .end_scope(EndReason::UserStop, 800 * MS)
            .unwrap()
            .command,
        CaptureCommand::Stop
    );
    assert!(!h.engine.is_capturing());
    assert!(
        h.engine
            .take_observation(Consumer::Verifier, 801 * MS)
            .is_err()
    );
}

#[test]
fn releasing_twice_still_honors_the_deadline() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.engine.release_capture(Consumer::Verifier, 0).unwrap();
    let update = h
        .engine
        .release_capture(Consumer::Verifier, 500 * MS)
        .unwrap();
    assert_eq!(update.command, CaptureCommand::Stop);
    h.engine
        .acquire_capture(Consumer::Verifier, 600 * MS)
        .unwrap();
    assert_eq!(
        h.take(Consumer::Verifier, 601 * MS).kind,
        ObservationKind::NothingAvailable,
        "pixels from the stopped stream are gone"
    );
}

#[test]
fn capability_refresh_preserves_and_expires_release_deadline() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    let release = h.engine.release_capture(Consumer::Verifier, 0).unwrap();
    let updated = capture_caps().with(Capability::SemanticAccess, CapabilityStatus::Available);
    assert_eq!(
        h.engine.set_capabilities(updated, 250 * MS).unwrap(),
        release
    );
    let expired = h.engine.set_capabilities(capture_caps(), 500 * MS).unwrap();
    assert_eq!(expired.command, CaptureCommand::Stop);
    assert_eq!(expired.next_deadline_ns, None);
    assert!(!h.engine.is_capturing());
}

#[test]
fn acquire_after_expired_grace_restarts_instead_of_reusing() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    h.consume_baseline(Consumer::Verifier, 0);
    let update = h.engine.release_capture(Consumer::Verifier, 0).unwrap();
    assert_eq!(update.next_deadline_ns, Some(500 * MS));
    // Nobody polled at the deadline; acquiring exactly at expiry must not reuse the old stream.
    let update = h.engine.acquire_capture(Consumer::Model, 500 * MS).unwrap();
    assert_eq!(update.command, CaptureCommand::Restart);
    assert_eq!(update.next_deadline_ns, None);
    assert!(h.engine.is_capturing());
    assert_eq!(
        h.take(Consumer::Model, 501 * MS).kind,
        ObservationKind::NothingAvailable,
        "pixels from the old stream are gone"
    );
    assert_eq!(
        h.engine.poll(10_000 * MS).unwrap(),
        CaptureUpdate::NONE,
        "the expired deadline does not fire later"
    );
    h.changed(10_001 * MS, &[SEARCH]);
    let fresh = h.take(Consumer::Model, 10_002 * MS);
    assert_eq!(fresh.kind, ObservationKind::Full);
    // Before expiry the stream is reused.
    h.engine
        .release_capture(Consumer::Model, 10_003 * MS)
        .unwrap();
    assert_eq!(
        h.engine
            .acquire_capture(Consumer::Model, 10_502 * MS)
            .unwrap()
            .command,
        CaptureCommand::None
    );
}

#[test]
fn stale_revision_sample_after_a_gap_still_forces_full() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.engine.update_geometry(2, transform(), MS).unwrap();
    h.revision = 2;
    h.submit(10, 2 * MS, FrameStatus::Complete, DamageKind::Full, &[]);
    let baseline = h.take(Consumer::Verifier, 3 * MS);
    assert_eq!(baseline.full_reason, FullReason::GeometryChanged);
    h.engine.acknowledge(
        Consumer::Verifier,
        baseline.ticket,
        ConsumeOutcome::Processed,
    );
    // Sample 11 is lost. Sample 12 still carries the previous revision.
    h.revision = 1;
    assert_eq!(
        h.submit(
            12,
            4 * MS,
            FrameStatus::Complete,
            DamageKind::Known,
            &[SEARCH]
        )
        .disposition,
        FrameDisposition::Stale
    );
    h.revision = 2;
    let decision = h.submit(13, 5 * MS, FrameStatus::Complete, DamageKind::Known, &[]);
    assert_eq!(decision.disposition, FrameDisposition::Unchanged);
    let observation = h.take(Consumer::Verifier, 6 * MS);
    assert_eq!(
        observation.kind,
        ObservationKind::Full,
        "sample 11 may have changed content"
    );
    assert_eq!(observation.full_reason, FullReason::Discontinuity);
    assert_eq!(observation.frame_sequence, 13);

    // Without a gap, a late stale-revision sample does not force a refresh.
    h.engine.acknowledge(
        Consumer::Verifier,
        observation.ticket,
        ConsumeOutcome::Processed,
    );
    h.revision = 1;
    h.submit(
        14,
        7 * MS,
        FrameStatus::Complete,
        DamageKind::Known,
        &[SEARCH],
    );
    h.revision = 2;
    h.submit(15, 8 * MS, FrameStatus::Complete, DamageKind::Known, &[]);
    assert_eq!(
        h.take(Consumer::Verifier, 9 * MS).kind,
        ObservationKind::Unchanged
    );
}

#[test]
fn capture_capability_gates_and_revocation_ends_scope() {
    let mut engine = Engine::default();
    let spec = ScopeSpec {
        session_id: 3,
        target_id: 9,
        geometry_revision: 1,
        transform: transform(),
    };
    engine.begin_scope(spec, 0).unwrap();
    assert_eq!(
        engine.acquire_capture(Consumer::Verifier, 1),
        Err(EngineError::Unavailable)
    );
    engine.set_capabilities(capture_caps(), 2).unwrap();
    assert_eq!(
        engine
            .acquire_capture(Consumer::Verifier, 3)
            .unwrap()
            .command,
        CaptureCommand::Start
    );
    let revoked = capture_caps().with(Capability::VisualCapture, CapabilityStatus::Denied);
    assert_eq!(
        engine.set_capabilities(revoked, 4).unwrap().command,
        CaptureCommand::Stop
    );
    assert!(engine.scope().is_none(), "capture loss ends the scope");
}

#[test]
fn target_selection_loss_ends_idle_scope() {
    let mut engine = Engine::default();
    engine.set_capabilities(capture_caps(), 0).unwrap();
    let spec = ScopeSpec {
        session_id: 3,
        target_id: 9,
        geometry_revision: 1,
        transform: transform(),
    };
    engine.begin_scope(spec, 1).unwrap();
    assert!(
        !engine.is_capturing(),
        "selecting a target does not capture"
    );
    let lost = capture_caps().with(Capability::TargetSelection, CapabilityStatus::Denied);
    assert_eq!(
        engine.set_capabilities(lost, 2).unwrap(),
        CaptureUpdate::NONE,
        "nothing to stop while idle"
    );
    assert!(
        engine.scope().is_none(),
        "target selection loss ends the scope"
    );
    assert!(engine.acquire_capture(Consumer::Model, 3).is_err());
    assert!(
        engine
            .map_pixel_rect(1, &PixelRect::new(0, 0, 1, 1))
            .is_err()
    );

    // Losing only visual capture while idle keeps the scope; acquiring reports it unavailable.
    engine.set_capabilities(capture_caps(), 4).unwrap();
    engine.begin_scope(spec, 5).unwrap();
    let no_capture = capture_caps().with(Capability::VisualCapture, CapabilityStatus::Denied);
    assert_eq!(
        engine.set_capabilities(no_capture, 6).unwrap(),
        CaptureUpdate::NONE
    );
    assert!(engine.scope().is_some());
    assert_eq!(
        engine.acquire_capture(Consumer::Model, 7),
        Err(EngineError::Unavailable)
    );

    // While streaming, target selection loss stops the stream too.
    engine.set_capabilities(capture_caps(), 8).unwrap();
    engine.acquire_capture(Consumer::Model, 9).unwrap();
    assert_eq!(
        engine.set_capabilities(lost, 10).unwrap().command,
        CaptureCommand::Stop
    );
    assert!(engine.scope().is_none());
    assert!(!engine.is_capturing());
}

#[test]
fn input_validation() {
    let mut engine = Engine::default();
    let mut spec = ScopeSpec {
        session_id: 0,
        target_id: 9,
        geometry_revision: 1,
        transform: transform(),
    };
    assert!(engine.begin_scope(spec, 0).is_err());
    spec.session_id = 1;
    spec.transform.window_width = f64::NAN;
    assert!(engine.begin_scope(spec, 0).is_err());
    spec.transform = transform();
    engine.begin_scope(spec, 10).unwrap();
    assert!(engine.poll(9).is_err(), "time must not move backwards");
    let info = FrameInfo {
        sequence: 1,
        capture_time_ns: 0,
        session_id: 1,
        target_id: 9,
        geometry_revision: 1,
        pixel_width: 1600,
        pixel_height: 1000,
        status: FrameStatus::Complete,
        damage: DamageKind::Known,
    };
    let bad = PixelRect::new(0, 0, u32::MAX, 1);
    assert!(engine.submit_frame(&info, &[bad]).is_err());
    let too_many = vec![PixelRect::new(0, 0, 1, 1); 4097];
    assert!(engine.submit_frame(&info, &too_many).is_err());
}

#[test]
fn new_scope_makes_old_tickets_and_frames_stale() {
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    h.frame(0, FrameStatus::Complete, DamageKind::Full, &[]);
    let old = h.take(Consumer::Verifier, MS);
    let update = h
        .engine
        .begin_scope(
            ScopeSpec {
                session_id: 2,
                target_id: 7,
                geometry_revision: 1,
                transform: transform(),
            },
            2 * MS,
        )
        .unwrap();
    assert_eq!(update.command, CaptureCommand::Stop, "old stream stops");
    assert_eq!(
        h.engine
            .acknowledge(Consumer::Verifier, old.ticket, ConsumeOutcome::Processed),
        AckResult::Ignored,
        "same window, new session: old result ignored"
    );
    h.engine
        .acquire_capture(Consumer::Verifier, 3 * MS)
        .unwrap();
    assert_eq!(
        h.changed(4 * MS, &[SEARCH]).disposition,
        FrameDisposition::Stale
    );
}

/// Randomized: tickets are single-use and tickets from before a reset never
/// apply afterwards.
#[test]
fn randomized_tickets_are_single_use() {
    let mut state = 0x00C0_FFEE_u64;
    let mut next = move |bound: u64| {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1);
        (state >> 33) % bound
    };
    let mut h = Harness::new();
    h.engine.acquire_capture(Consumer::Verifier, 0).unwrap();
    let mut time = 0;
    let mut used: Vec<u64> = Vec::new();
    let mut outstanding: Option<u64> = None;
    for _ in 0..2_000 {
        time += MS;
        match next(5) {
            0 | 1 => {
                let rect = PixelRect::new(
                    i32::try_from(next(1500)).unwrap(),
                    i32::try_from(next(900)).unwrap(),
                    1 + u32::try_from(next(100)).unwrap(),
                    1 + u32::try_from(next(100)).unwrap(),
                );
                h.changed(time, &[rect]);
            }
            2 => {
                let observation = h.take(Consumer::Verifier, time);
                if observation.ticket != 0 {
                    assert!(outstanding.is_none());
                    outstanding = Some(observation.ticket);
                }
            }
            3 => {
                if let Some(ticket) = outstanding.take() {
                    assert_eq!(
                        h.engine
                            .acknowledge(Consumer::Verifier, ticket, ConsumeOutcome::Processed),
                        AckResult::Accepted
                    );
                    used.push(ticket);
                }
                if let Some(&old) =
                    used.get(usize::try_from(next(used.len().max(1) as u64)).unwrap())
                {
                    assert_eq!(
                        h.engine
                            .acknowledge(Consumer::Verifier, old, ConsumeOutcome::Processed),
                        AckResult::Ignored
                    );
                }
            }
            _ => {
                if next(10) == 0 {
                    let mut t = transform();
                    t.window_origin_x += 1.0;
                    h.revision += 1;
                    h.engine.update_geometry(h.revision, t, time).unwrap();
                    if let Some(ticket) = outstanding.take() {
                        used.push(ticket);
                    }
                }
            }
        }
    }
    assert!(used.len() > 20);
}
