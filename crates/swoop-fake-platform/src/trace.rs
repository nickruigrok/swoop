//! Line-based synthetic traces with expected engine decisions.
//!
//! ```text
//! # comment
//! environment all|window-picker-only|semantic-only|visual-only|none [at=T]
//! scope target=N image=WxH content=X,Y,WxH window=WxH origin=X,Y [at=T] [expect=none|stop]
//! geometry image=WxH content=X,Y,WxH window=WxH origin=X,Y at=T
//! acquire verifier|model at=T [expect=start|restart|none|unavailable]
//! release verifier|model at=T [expect=none|stop] [deadline=T]
//! poll at=T [expect=none|stop] [deadline=T|none]
//! frame at=T [status=complete|idle|blank|suspended|started|stopped]
//!       [damage=none|unknown|full|R;R...] [lost=N] [size=WxH] [revision=old]
//!       [expect=accepted|unchanged|idle|discontinuity|stale|not-captured] [motion=still|moving]
//! take verifier|model at=T expect=nothing|unchanged|regions|full|busy|deferred|detached|error
//!       [reason=baseline|many|unknown|discontinuity|geometry] [regions=N] [covers=R;R...]
//!       [exact=R;R...] [frame=N] [retry=T]
//! ack verifier|model outcome=processed|failed [ticket=last|N] expect=accepted|requeued|ignored
//! end at=T [reason=user|target-lost|capture-lost|permission|locked|quit|sleep] [expect=stop|none]
//! map rect=R [revision=current|N] expect=X,Y,WxH|stale|error
//! counters [starts=N] [stops=N] [delivered=N] [not-captured=N]
//! stats [delivered=N] [unchanged=N] [deferred=N] [ignored=N] [stale=N]
//! ```
//!
//! Times (`T`) accept `ns`, `us`, `ms` and `s` suffixes. Rectangles (`R`) are
//! `x,y,wxh` in capture pixels.

use std::collections::HashMap;
use std::fmt;

use swoop_core::observation::DamageSet;
use swoop_core::{
    AckResult, CaptureCommand, CaptureUpdate, ConsumeOutcome, Consumer, DamageKind, EndReason,
    EngineError, FrameDisposition, FrameStatus, FullReason, MotionState, ObservationKind,
    ObservationTransform, PixelRect,
};

use crate::{Delivery, FakePlatform, SyntheticEnvironment, SyntheticFrame};

/// A trace failed to parse or an expectation did not hold.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TraceError {
    pub line: usize,
    pub message: String,
}

impl fmt::Display for TraceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "line {}: {}", self.line, self.message)
    }
}

impl std::error::Error for TraceError {}

/// The outcome of a successful replay.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ReplayReport {
    /// One human-readable line per step.
    pub log: Vec<String>,
    pub checks: usize,
}

struct Line<'a> {
    number: usize,
    command: &'a str,
    positional: Option<&'a str>,
    keys: HashMap<&'a str, &'a str>,
}

impl<'a> Line<'a> {
    fn parse(number: usize, text: &'a str) -> Result<Self, TraceError> {
        let mut words = text.split_whitespace();
        let command = words.next().unwrap_or_default();
        let mut positional = None;
        let mut keys = HashMap::new();
        for word in words {
            match word.split_once('=') {
                Some((key, value)) => {
                    if keys.insert(key, value).is_some() {
                        return Err(err(number, format!("duplicate key `{key}`")));
                    }
                }
                None if positional.is_none() => positional = Some(word),
                None => return Err(err(number, format!("unexpected word `{word}`"))),
            }
        }
        Ok(Self {
            number,
            command,
            positional,
            keys,
        })
    }

    fn get(&self, key: &str) -> Option<&'a str> {
        self.keys.get(key).copied()
    }

    fn require(&self, key: &str) -> Result<&'a str, TraceError> {
        self.get(key)
            .ok_or_else(|| err(self.number, format!("missing `{key}=`")))
    }

    fn time(&self) -> Result<u64, TraceError> {
        self.get("at").map_or(Ok(0), |value| {
            parse_time(value).map_err(|m| err(self.number, m))
        })
    }

    fn consumer(&self) -> Result<Consumer, TraceError> {
        match self.positional {
            Some("verifier") => Ok(Consumer::Verifier),
            Some("model") => Ok(Consumer::Model),
            other => Err(err(
                self.number,
                format!("expected consumer, found {other:?}"),
            )),
        }
    }

    fn fail(&self, message: impl Into<String>) -> TraceError {
        err(self.number, message.into())
    }
}

fn err(line: usize, message: String) -> TraceError {
    TraceError { line, message }
}

fn parse_time(value: &str) -> Result<u64, String> {
    let (digits, scale) = if let Some(v) = value.strip_suffix("ns") {
        (v, 1)
    } else if let Some(v) = value.strip_suffix("us") {
        (v, 1_000)
    } else if let Some(v) = value.strip_suffix("ms") {
        (v, 1_000_000)
    } else if let Some(v) = value.strip_suffix('s') {
        (v, 1_000_000_000)
    } else {
        (value, 1)
    };
    digits
        .parse::<u64>()
        .ok()
        .and_then(|n| n.checked_mul(scale))
        .ok_or_else(|| format!("invalid time `{value}`"))
}

fn parse_size(value: &str) -> Result<(u32, u32), String> {
    let (w, h) = value
        .split_once('x')
        .ok_or_else(|| format!("invalid size `{value}`"))?;
    Ok((
        w.parse().map_err(|_| format!("invalid width `{w}`"))?,
        h.parse().map_err(|_| format!("invalid height `{h}`"))?,
    ))
}

fn parse_point(value: &str) -> Result<(f64, f64), String> {
    let (x, y) = value
        .split_once(',')
        .ok_or_else(|| format!("invalid point `{value}`"))?;
    Ok((
        x.parse().map_err(|_| format!("invalid x `{x}`"))?,
        y.parse().map_err(|_| format!("invalid y `{y}`"))?,
    ))
}

fn parse_rect(value: &str) -> Result<PixelRect, String> {
    let mut parts = value.splitn(3, ',');
    let (Some(x), Some(y), Some(size)) = (parts.next(), parts.next(), parts.next()) else {
        return Err(format!("invalid rectangle `{value}`"));
    };
    let (width, height) = parse_size(size)?;
    Ok(PixelRect::new(
        x.parse().map_err(|_| format!("invalid x `{x}`"))?,
        y.parse().map_err(|_| format!("invalid y `{y}`"))?,
        width,
        height,
    ))
}

fn parse_rects(value: &str) -> Result<Vec<PixelRect>, String> {
    value.split(';').map(parse_rect).collect()
}

fn parse_transform(line: &Line<'_>) -> Result<ObservationTransform, TraceError> {
    let fail = |m: String| line.fail(m);
    let (image_width, image_height) = parse_size(line.require("image")?).map_err(fail)?;
    let content = match line.get("content") {
        Some(value) => parse_rect(value).map_err(fail)?,
        None => PixelRect::new(0, 0, image_width, image_height),
    };
    let (ww, wh) = parse_size(line.require("window")?).map_err(fail)?;
    let (ox, oy) = match line.get("origin") {
        Some(value) => parse_point(value).map_err(fail)?,
        None => (0.0, 0.0),
    };
    Ok(ObservationTransform {
        image_width,
        image_height,
        content,
        window_width: ww as f64,
        window_height: wh as f64,
        window_origin_x: ox,
        window_origin_y: oy,
    })
}

fn command_name(command: CaptureCommand) -> &'static str {
    match command {
        CaptureCommand::None => "none",
        CaptureCommand::Start => "start",
        CaptureCommand::Stop => "stop",
        CaptureCommand::Restart => "restart",
    }
}

fn check_update(
    line: &Line<'_>,
    update: &CaptureUpdate,
    checks: &mut usize,
) -> Result<(), TraceError> {
    if let Some(expected) = line.get("expect") {
        *checks += 1;
        let actual = command_name(update.command);
        if expected != actual {
            return Err(line.fail(format!("expected capture command {expected}, got {actual}")));
        }
    }
    if let Some(expected) = line.get("deadline") {
        *checks += 1;
        let expected = if expected == "none" {
            None
        } else {
            Some(parse_time(expected).map_err(|m| line.fail(m))?)
        };
        if expected != update.next_deadline_ns {
            return Err(line.fail(format!(
                "expected deadline {expected:?}, got {:?}",
                update.next_deadline_ns
            )));
        }
    }
    Ok(())
}

fn count(line: &Line<'_>, key: &str, actual: u64, checks: &mut usize) -> Result<(), TraceError> {
    if let Some(expected) = line.get(key) {
        *checks += 1;
        let expected: u64 = expected
            .parse()
            .map_err(|_| line.fail(format!("invalid count `{expected}`")))?;
        if expected != actual {
            return Err(line.fail(format!("expected {key}={expected}, got {actual}")));
        }
    }
    Ok(())
}

fn engine_error(line: &Line<'_>, error: EngineError) -> TraceError {
    line.fail(format!("engine error: {error}"))
}

/// Parses and replays a trace against a fresh [`FakePlatform`].
pub fn replay(source: &str) -> Result<ReplayReport, TraceError> {
    let mut platform = FakePlatform::new(SyntheticEnvironment::AllCapabilities);
    let mut report = ReplayReport::default();
    let mut last_ticket: HashMap<u32, u64> = HashMap::new();
    let mut now = 0u64;

    for (index, raw) in source.lines().enumerate() {
        let text = raw.split('#').next().unwrap_or_default().trim();
        if text.is_empty() {
            continue;
        }
        let line = Line::parse(index + 1, text)?;
        if line.get("at").is_some() {
            now = line.time()?;
        }
        let checks = &mut report.checks;
        let entry = match line.command {
            "environment" => {
                let name = line.positional.unwrap_or_default();
                let env = SyntheticEnvironment::parse(name)
                    .ok_or_else(|| line.fail(format!("unknown environment `{name}`")))?;
                let update = platform
                    .set_environment(env, now)
                    .map_err(|e| engine_error(&line, e))?;
                check_update(&line, &update, checks)?;
                format!("environment {name} -> {}", command_name(update.command))
            }
            "scope" => {
                let target: u64 = line
                    .require("target")?
                    .parse()
                    .map_err(|_| line.fail("invalid target"))?;
                let transform = parse_transform(&line)?;
                let update = platform
                    .select_target(target, transform, now)
                    .map_err(|e| engine_error(&line, e))?;
                check_update(&line, &update, checks)?;
                format!("scope target={target} -> {}", command_name(update.command))
            }
            "geometry" => {
                let transform = parse_transform(&line)?;
                platform
                    .change_geometry(transform, now)
                    .map_err(|e| engine_error(&line, e))?;
                format!("geometry -> revision {}", platform.geometry_revision())
            }
            "acquire" | "release" => {
                let consumer = line.consumer()?;
                let result = if line.command == "acquire" {
                    platform.acquire(consumer, now)
                } else {
                    platform.release(consumer, now)
                };
                match result {
                    Ok(update) => {
                        check_update(&line, &update, checks)?;
                        format!(
                            "{} {:?} -> {}",
                            line.command,
                            consumer,
                            command_name(update.command)
                        )
                    }
                    Err(EngineError::Unavailable) if line.get("expect") == Some("unavailable") => {
                        *checks += 1;
                        format!("{} {:?} -> unavailable", line.command, consumer)
                    }
                    Err(error) => return Err(engine_error(&line, error)),
                }
            }
            "poll" => {
                let update = platform.poll(now).map_err(|e| engine_error(&line, e))?;
                check_update(&line, &update, checks)?;
                format!("poll -> {}", command_name(update.command))
            }
            "frame" => {
                let status = match line.get("status").unwrap_or("complete") {
                    "complete" => FrameStatus::Complete,
                    "idle" => FrameStatus::Idle,
                    "blank" => FrameStatus::Blank,
                    "suspended" => FrameStatus::Suspended,
                    "started" => FrameStatus::Started,
                    "stopped" => FrameStatus::Stopped,
                    other => return Err(line.fail(format!("unknown status `{other}`"))),
                };
                let (damage, rects) = match line.get("damage").unwrap_or("none") {
                    "none" => (DamageKind::Known, Vec::new()),
                    "unknown" => (DamageKind::Unknown, Vec::new()),
                    "full" => (DamageKind::Full, Vec::new()),
                    value => (
                        DamageKind::Known,
                        parse_rects(value).map_err(|m| line.fail(m))?,
                    ),
                };
                let frame = SyntheticFrame {
                    time_ns: now,
                    status,
                    damage,
                    rects,
                    lost_before: line
                        .get("lost")
                        .map_or(Ok(0), |v| v.parse().map_err(|_| line.fail("invalid lost")))?,
                    pixel_size: line
                        .get("size")
                        .map(|v| parse_size(v).map_err(|m| line.fail(m)))
                        .transpose()?,
                    old_revision: line.get("revision") == Some("old"),
                };
                let delivery = platform
                    .deliver(&frame)
                    .map_err(|e| engine_error(&line, e))?;
                let (actual, motion) = match delivery {
                    Delivery::NotCaptured => ("not-captured", None),
                    Delivery::Decided(decision) => (
                        match decision.disposition {
                            FrameDisposition::Accepted => "accepted",
                            FrameDisposition::Unchanged => "unchanged",
                            FrameDisposition::Idle => "idle",
                            FrameDisposition::Discontinuity => "discontinuity",
                            FrameDisposition::Stale => "stale",
                        },
                        Some(decision.motion),
                    ),
                };
                if let Some(expected) = line.get("expect") {
                    *checks += 1;
                    if expected != actual {
                        return Err(line.fail(format!("expected frame {expected}, got {actual}")));
                    }
                }
                if let Some(expected) = line.get("motion") {
                    *checks += 1;
                    let actual_motion = match motion {
                        Some(MotionState::Moving) => "moving",
                        Some(MotionState::Still) => "still",
                        None => "none",
                    };
                    if expected != actual_motion {
                        return Err(
                            line.fail(format!("expected motion {expected}, got {actual_motion}"))
                        );
                    }
                }
                format!("frame {:?} -> {actual}", frame.status)
            }
            "take" => {
                let consumer = line.consumer()?;
                let expected = line.require("expect")?;
                let observation = match platform.take(consumer, now) {
                    Ok(observation) => observation,
                    Err(_) if expected == "error" => {
                        *checks += 1;
                        report.log.push(format!("take {consumer:?} -> error"));
                        continue;
                    }
                    Err(error) => return Err(engine_error(&line, error)),
                };
                let actual = match observation.kind {
                    ObservationKind::NothingAvailable => "nothing",
                    ObservationKind::Unchanged => "unchanged",
                    ObservationKind::Regions => "regions",
                    ObservationKind::Full => "full",
                    ObservationKind::Busy => "busy",
                    ObservationKind::Deferred => "deferred",
                    ObservationKind::Detached => "detached",
                };
                *checks += 1;
                if expected != actual {
                    return Err(line.fail(format!(
                        "expected {expected}, got {actual} ({observation:?})"
                    )));
                }
                if let Some(reason) = line.get("reason") {
                    *checks += 1;
                    let actual = match observation.full_reason {
                        FullReason::None => "none",
                        FullReason::Baseline => "baseline",
                        FullReason::ManyChanges => "many",
                        FullReason::UnknownDamage => "unknown",
                        FullReason::Discontinuity => "discontinuity",
                        FullReason::GeometryChanged => "geometry",
                    };
                    if reason != actual {
                        return Err(line.fail(format!("expected reason {reason}, got {actual}")));
                    }
                }
                count(&line, "regions", observation.regions.len() as u64, checks)?;
                count(&line, "frame", observation.frame_sequence, checks)?;
                if let Some(value) = line.get("retry") {
                    *checks += 1;
                    let expected = parse_time(value).map_err(|m| line.fail(m))?;
                    if observation.retry_at_ns != Some(expected) {
                        return Err(line.fail(format!(
                            "expected retry at {expected}, got {:?}",
                            observation.retry_at_ns
                        )));
                    }
                }
                if let Some(value) = line.get("covers") {
                    let mut delivered = DamageSet::new();
                    observation.regions.iter().for_each(|r| delivered.add(*r));
                    for rect in parse_rects(value).map_err(|m| line.fail(m))? {
                        *checks += 1;
                        if !delivered.covers(&rect) {
                            return Err(line.fail(format!(
                                "{rect:?} not covered by {:?}",
                                observation.regions
                            )));
                        }
                    }
                }
                if let Some(value) = line.get("exact") {
                    *checks += 1;
                    let mut expected = parse_rects(value).map_err(|m| line.fail(m))?;
                    let mut actual = observation.regions.clone();
                    expected.sort_by_key(|r| (r.y, r.x, r.width, r.height));
                    actual.sort_by_key(|r| (r.y, r.x, r.width, r.height));
                    if expected != actual {
                        return Err(
                            line.fail(format!("expected regions {expected:?}, got {actual:?}"))
                        );
                    }
                }
                if observation.ticket != 0 {
                    last_ticket.insert(consumer as u32, observation.ticket);
                }
                format!(
                    "take {consumer:?} -> {actual} frame={} regions={} reason={:?}",
                    observation.frame_sequence,
                    observation.regions.len(),
                    observation.full_reason
                )
            }
            "ack" => {
                let consumer = line.consumer()?;
                let outcome = match line.require("outcome")? {
                    "processed" => ConsumeOutcome::Processed,
                    "failed" => ConsumeOutcome::Failed,
                    other => return Err(line.fail(format!("unknown outcome `{other}`"))),
                };
                let ticket = match line.get("ticket").unwrap_or("last") {
                    "last" => last_ticket.get(&(consumer as u32)).copied().unwrap_or(0),
                    value => value.parse().map_err(|_| line.fail("invalid ticket"))?,
                };
                let result = platform.acknowledge(consumer, ticket, outcome);
                let actual = match result {
                    AckResult::Accepted => "accepted",
                    AckResult::Requeued => "requeued",
                    AckResult::Ignored => "ignored",
                };
                *checks += 1;
                let expected = line.require("expect")?;
                if expected != actual {
                    return Err(line.fail(format!("expected ack {expected}, got {actual}")));
                }
                format!("ack {consumer:?} ticket={ticket} -> {actual}")
            }
            "end" => {
                let reason = match line.get("reason").unwrap_or("user") {
                    "user" => EndReason::UserStop,
                    "target-lost" => EndReason::TargetLost,
                    "capture-lost" => EndReason::CaptureLost,
                    "permission" => EndReason::PermissionRevoked,
                    "locked" => EndReason::ScreenLocked,
                    "quit" => EndReason::Quit,
                    "sleep" => EndReason::SystemSleep,
                    other => return Err(line.fail(format!("unknown reason `{other}`"))),
                };
                let update = platform
                    .end(reason, now)
                    .map_err(|e| engine_error(&line, e))?;
                check_update(&line, &update, checks)?;
                format!("end {reason:?} -> {}", command_name(update.command))
            }
            "map" => {
                let rect = parse_rect(line.require("rect")?).map_err(|m| line.fail(m))?;
                let revision = match line.get("revision").unwrap_or("current") {
                    "current" => platform.geometry_revision(),
                    value => value.parse().map_err(|_| line.fail("invalid revision"))?,
                };
                let expected = line.require("expect")?;
                *checks += 1;
                let actual = match platform.map(revision, &rect) {
                    Ok(r) => format!("{},{},{}x{}", r.x, r.y, r.width, r.height),
                    Err(EngineError::Stale) => "stale".to_owned(),
                    Err(_) => "error".to_owned(),
                };
                if expected != actual {
                    return Err(line.fail(format!("expected map {expected}, got {actual}")));
                }
                format!("map {rect:?} r{revision} -> {actual}")
            }
            "counters" => {
                let c = platform.counters;
                count(&line, "starts", c.capture_starts, checks)?;
                count(&line, "stops", c.capture_stops, checks)?;
                count(&line, "delivered", c.frames_delivered, checks)?;
                count(&line, "not-captured", c.frames_not_captured, checks)?;
                format!("counters {c:?}")
            }
            "stats" => {
                let s = platform.engine().stats();
                count(&line, "delivered", s.observations_delivered, checks)?;
                count(&line, "unchanged", s.observations_unchanged, checks)?;
                count(&line, "deferred", s.observations_deferred, checks)?;
                count(&line, "ignored", s.acknowledgements_ignored, checks)?;
                count(&line, "stale", s.frames_stale, checks)?;
                format!("stats {s:?}")
            }
            other => return Err(line.fail(format!("unknown command `{other}`"))),
        };
        report
            .log
            .push(format!("{:>8.1} ms  {entry}", now as f64 / 1e6));
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_units_and_rectangles() {
        assert_eq!(parse_time("16ms"), Ok(16_000_000));
        assert_eq!(parse_time("2s"), Ok(2_000_000_000));
        assert_eq!(parse_time("5"), Ok(5));
        assert!(parse_time("x").is_err());
        assert_eq!(
            parse_rect("-10,20,30x40"),
            Ok(PixelRect::new(-10, 20, 30, 40))
        );
        assert!(parse_rect("1,2").is_err());
    }

    #[test]
    fn reports_failed_expectations_with_line_numbers() {
        let trace =
            "scope target=1 image=100x100 window=100x100\nacquire verifier at=0 expect=none\n";
        let error = replay(trace).unwrap_err();
        assert_eq!(error.line, 2);
        assert!(
            error
                .message
                .contains("expected capture command none, got start")
        );
    }

    #[test]
    fn rejects_unknown_commands() {
        assert!(replay("teleport now\n").is_err());
    }
}
