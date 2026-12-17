# Swoop

Swoop is a native macOS menu-bar app that shows which parts of a selected window change. Its portable Rust engine decides which updates matter, even when the consumer processing them falls behind.

**Early development.** The current build is a developer preview of the observation engine. The goal is a desktop assistant that follows typed or spoken instructions under your control. This build cannot take actions, listen or contact a model.

## What works today

- **Menu-bar app** with Start, Settings and Quit. Launch requests no permissions and does not use the microphone, capture the screen or open network connections.
- **Window selection.** The window that was frontmost before Swoop opened is preselected. You always confirm the target. Swoop excludes its own windows.
- **Session panel** with Guide mode, the default. Act mode stays unavailable until physical takeover detection exists. Stop is always available.
- **Visual diagnostics** for developers. Captures only the selected window and outlines changed regions over it. It also shows observation decisions, suppressed updates, frame age, retained buffers and memory. You can slow down a simulated consumer to confirm that skipped frames lose no changes, and release the capture to see it stop after 500 ms.
- **Portable decision engine** written in Rust with no dependencies outside the standard library. It covers changed-region accumulation, motion classification, capture lifecycle and geometry transforms. A small versioned C ABI connects it to Swift. CI targets macOS, Linux and Windows for the core tests and synthetic traces. The native app currently targets macOS only.
- **Fixture app.** A deterministic test window with a search field, two identically labeled buttons, a Filters menu, a scrolling list, a secure field, a spinner, a delayed result and a custom-drawn surface whose accessibility labels can be hidden.

## Principles

- **One window, explicit scope.** Swoop observes only the window you select and never silently widens to a display.
- **Local first.** The current build needs no account or network. Remote assistance will be a separate opt-in with a preview of what is sent.
- **You stay in control.** Guide is the default. Actions will be validated, verified and stopped immediately by physical input.
- **Nothing kept.** No screen content, audio, transcripts or typed text in logs or history. No analytics, update checks or launch at login.

## Requirements

| Tool | Version |
|---|---|
| macOS | 14 or later on Apple silicon (arm64) |
| Xcode | 16 or later with Swift 6. Tested with Xcode 27.3 |
| Rust | Install with [rustup](https://rustup.rs). `rust-toolchain.toml` pins 1.99.1 and rustup installs it automatically |
| XcodeGen | Only needed to regenerate the Xcode project (`brew install xcodegen`) |

## Quick start

```sh
git clone https://github.com/nickruigrok/swoop.git
cd swoop
make test          # Rust, C ABI, Swift and fixture tests (offline, no permissions)
make run           # build and open Swoop from the menu bar
make run-fixture   # open the deterministic test window
```

Xcode users can open `apps/macos/Swoop.xcodeproj` and run the **Swoop** or **SwoopFixture** scheme. The first build compiles the Rust core automatically.

### Try the observation demo

1. Run `make run-fixture` and `make run`.
2. Choose **Start** from the Swoop menu-bar item and select the **Swoop Fixture** window.
3. In the session panel, choose **Allow Screen Recording…**. Grant access in System Settings, then quit and reopen Swoop. macOS asks only once. Swoop never asks at launch.
4. Choose **Start Visual Diagnostics**. Type in the fixture's search field, open the Filters menu, scroll the list and resize the window. Orange outlines show the changed regions of each observation.
5. Set **Consumer delay** to 1,000 ms and turn on the fixture's **Change marker every 500 ms**. Intermediate frames are skipped, but every change appears in the next observation.
6. Turn off **Hold capture** to see the stream stop after 500 ms. Choose **Stop** to end the session and release all buffers.

## Commands

| Command | What it does |
|---|---|
| `make build` | Build the Rust workspace and the macOS app, fixture and shell baseline (Debug) |
| `make test` | Run every offline test: `test-core`, `test-abi` and `test-macos` |
| `make test-core` | Run `cargo fmt --check`, `clippy -D warnings` and Rust tests, including all synthetic traces |
| `make test-abi` | Compile `swoop.h` with a C compiler and check layout and behavior against the static library |
| `make test-macos` | Run Swift unit tests (fake capture, no permissions) and hosted fixture tests |
| `make replay` | Print the engine's decisions for every trace in `fixtures/observation` |
| `make bench` | Measure release bundle sizes and idle memory, Swift-only shell versus Swoop with the Rust core |
| `make package` | Build a local release archive in `dist/` and check it contains no fixture or secrets. Nothing is published |
| `make project` | Regenerate the Xcode project from `apps/macos/project.yml` |

There are no permission-based integration tests yet, so there is no `make test-integration`. They will arrive with Accessibility work in M2.

## Architecture

```text
Swift menu bar, session panel, settings and overlay          apps/macos/Swoop
                 |
Swift services: window catalog, capture, coordinator          apps/macos/SwoopKit
                 |  one actor owns each engine instance
                 |
        narrow, versioned C ABI                                crates/swoop-core/include/swoop.h
                 |
Rust decision engine: scope, capture lifecycle,               crates/swoop-core
changed regions, motion, transforms
```

Swift owns OS objects, permissions, capture, timers and buffer lifetimes. Rust makes deterministic decisions from typed events and injected monotonic time. It never performs I/O, holds platform objects or calls back into Swift. Pixels never cross the boundary, only metadata. The engine contains no operating-system branches, so future Windows and Linux clients can reuse it unchanged.

```text
Cargo.toml, Cargo.lock           Rust workspace
crates/swoop-core/               Portable engine (rlib + staticlib), C header, ABI tests
crates/swoop-fake-platform/      Synthetic adapter, trace format and swoop-replay CLI
apps/macos/project.yml           XcodeGen spec (generated Swoop.xcodeproj is committed)
apps/macos/Swoop/                Menu-bar app (AppKit + SwiftUI)
apps/macos/SwoopKit/             Swift bridge and native services (static framework)
apps/macos/FixtureApp/           Deterministic test window, never bundled with Swoop
fixtures/observation/            Synthetic event traces with expected decisions
scripts/                         Core build, benchmark and packaging scripts
```

## Contributing

Contributions are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup, tests, ABI changes and privacy rules. To report a vulnerability, follow [SECURITY.md](SECURITY.md).

## License

Swoop is licensed under the [GNU Affero General Public License v3.0 only](LICENSE) (`AGPL-3.0-only`).
