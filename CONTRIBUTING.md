# Contributing to Swoop

Keep changes small and testable. Safety and privacy take priority over performance.

## Setup

1. Install Xcode (16 or later) and run it once to accept the license.
2. Install Rust with [rustup](https://rustup.rs). The pinned toolchain in `rust-toolchain.toml` installs automatically on first use.
3. Optional: `brew install xcodegen` if you will change targets, build settings or file layout of the macOS app.
4. Run `make test`. Everything should pass offline, without granting any permission.

To keep macOS privacy permissions across rebuilds, sign with a stable development identity: copy `apps/macos/Config/Local.xcconfig.example` to `Local.xcconfig` (ignored by git) and fill in your team. Never commit signing identities, team IDs or certificates.

## Day-to-day commands

```sh
make test-core     # fmt, clippy -D warnings, Rust tests and trace replays
make test-abi      # C compiler check of include/swoop.h against the static library
make test-macos    # Swift unit tests and fixture tests
make replay        # print engine decisions for every synthetic trace
make run           # build and open Swoop (Debug)
make run-fixture   # build and open the fixture window
```

Run `make test` before opening a pull request. CI runs the portable core on Linux, Windows and macOS, the C ABI check on Linux and macOS, and Swift tests and packaging on macOS.

## Project layout and generated files

- `apps/macos/project.yml` is the source of truth for the Xcode project. After changing it, or adding, moving or removing Swift files, run `make project` and commit the regenerated `Swoop.xcodeproj`. CI fails if they differ (`make check-project`).
- `Cargo.lock` is committed. Builds use `--locked`.
- The core uses only the Rust standard library. Proposing a dependency requires a measured reason or a concrete second consumer, plus its license, binary size impact and maintenance status.

## Tests

- **Unit tests never need a permission, a screen, a microphone, input injection or the network.** Swift tests use fake capture and injected window lookups. Rust tests use injected time.
- Prefer a synthetic trace in `fixtures/observation/` for engine behavior. Traces run on every CI operating system through `swoop-fake-platform`. The format is documented at the top of `crates/swoop-fake-platform/src/trace.rs`.
- Test permission-dependent behavior separately and report which checks ran.
- Bug fixes come with a regression test.

## Changing the C ABI

The boundary between Swift and Rust is deliberately narrow. When you change it:

1. Update `crates/swoop-core/include/swoop.h` and `crates/swoop-core/src/ffi.rs` together. Use fixed-width integers and explicit counts, never C enums, Rust enums or platform types.
2. Bump `SWOOP_ABI_VERSION` and `swoop_core::ABI_VERSION` for any layout or semantic change.
3. Update layout checks in all three places: `ffi.rs` tests, `tests/c/abi_check.c` and `SwoopKitTests/CoreBridgeTests.swift`.
4. Validate every input at the boundary and return a typed status. Never let a panic unwind across it.

## Code style

- Rust: `cargo fmt` and `cargo clippy -D warnings`. Document every `unsafe` block with a `SAFETY:` comment.
- Swift: Swift 6 language mode with complete concurrency checking. UI on the main actor. One actor owns each engine. Capture callbacks return immediately.
- Use descriptive names. Keep comments about why, not what.
- The engine must not contain operating-system branches, framework imports, native handles or global-coordinate assumptions. Platform specifics stay in the adapter.

## Privacy and safety rules

- Never log, persist or export screen content, audio, transcripts, prompts, responses or typed text. Diagnostics show counters and geometry only.
- Never request a permission at launch or in a loop. Explain the reason before the system prompt.
- Never add network access, analytics, update checks or launch at login without a documented owner decision.
- Never commit credentials, API keys, signing identities or personal paths. Fixtures use synthetic data only.
- Changing supported actions, consent, data destinations, platform boundaries or release scope requires an owner decision.

## Pull requests

- Keep each pull request focused on one change. Describe the behavior change, the tests and any manual verification, including what remains untested.
- Use Conventional Commits such as `fix(macos): refresh the window picker` and branches like `fix/window-picker`. Omit AI attribution from commits and pull requests.
- Keep internal plans, implementation notes and benchmark reports outside version control.
- By contributing you agree that your contribution is licensed under the project's license, [AGPL-3.0-only](LICENSE).
