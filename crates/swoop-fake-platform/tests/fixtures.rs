//! Replays every synthetic trace in `fixtures/observation`.
#![cfg(test)]

use std::path::PathBuf;

fn fixtures() -> Vec<PathBuf> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/observation");
    let mut paths: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("{}: {e}", dir.display()))
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "trace"))
        .collect();
    paths.sort();
    paths
}

#[test]
fn every_fixture_trace_passes() {
    let paths = fixtures();
    assert!(
        paths.len() >= 7,
        "expected the full fixture set, found {paths:?}"
    );
    let mut failures = Vec::new();
    for path in &paths {
        let source = std::fs::read_to_string(path).unwrap();
        match swoop_fake_platform::trace::replay(&source) {
            Ok(report) => assert!(report.checks > 0, "{} checks nothing", path.display()),
            Err(error) => failures.push(format!("{}: {error}", path.display())),
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn replay_is_deterministic() {
    for path in fixtures() {
        let source = std::fs::read_to_string(&path).unwrap();
        let first = swoop_fake_platform::trace::replay(&source).unwrap();
        let second = swoop_fake_platform::trace::replay(&source).unwrap();
        assert_eq!(first, second, "{}", path.display());
    }
}
