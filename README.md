# Swoop

Swoop is a lightweight, native macOS menu-bar assistant for working in one selected window. Swift handles the Mac interface and system services. A portable Rust engine interprets requests, chooses targets and checks whether an action is allowed.

**Developer preview.** Start with Guide in the included fixture. Native actions, speech, screen capture and provider connections have offline tests. Live validation and release qualification are pending.

## What works today

- **Menu-bar app** with Start, Settings and Quit. Launch requests no permissions and does not use the microphone, capture the screen or open network connections.
- **Window selection.** The window that was frontmost before Swoop opened is preselected. Switch Window starts a new Guide session. You can bring an unsent draft, but approvals and remote consent end with the old session.
- **Session panel** with Guide mode, the default. Guide highlights a matching control. Act requires Accessibility and reliable input observation. It can focus, scroll, open a supported menu or insert your text. With a verified model it can also press a labeled button or submit a focused field if the app exposes that operation. Every model action requires approval. A button press ends the task with an unverified result.
- **Show Swoop shortcut.** Optional and off until you choose one in Settings. From any app it brings back the open window picker or session, or starts choosing a window. It never uses the microphone and can't match the talk shortcut. Pressed in another app, it counts as a key press in that app even though macOS delivers it to Swoop. Before Swoop comes forward, it interrupts Act, withdraws a pending approval and drops a request that hasn't started yet. Resume works as after any takeover. Pressed in a Swoop window, it changes nothing.
- **Voice.** Enable on-device speech recognition, then hold the talk button or shortcut for one request. [Hands-free mode](#hands-free-mode) listens for successive requests, even while another app is active.
- **Visual diagnostics** for developers. Captures only the selected window and outlines changed regions over it. It also shows observation decisions, suppressed updates, frame age, retained buffers and memory. You can slow down a simulated consumer to confirm that skipped frames lose no changes, and release the capture to see it stop after 500 ms.
- **Portable decision engine** written in Rust with no dependencies outside the standard library. It covers changed-region accumulation, motion classification, capture lifecycle geometry transforms and command policy. A small versioned C ABI connects it to Swift. CI targets macOS, Linux and Windows for the core tests and synthetic traces. The native app currently targets macOS only.
- **Fixture app.** A deterministic test window with a search field, two identically labeled buttons, a Filters menu, a scrolling list, a secure field, a spinner, a delayed result and a custom-drawn surface whose accessibility labels can be hidden.

## Principles

- **One window, explicit scope.** Swoop observes only the window you select and never silently widens to a display.
- **Local first.** The current build needs no account or network. Remote assistance requires a verified model and session consent. Images require separate opt-in and approval for each transfer.
- **You stay in control.** Guide is the default. Swoop rechecks targets before acting and looks for evidence afterward. Physical takeover cancels pending actions. It cannot undo a native operation already submitted.
- **No local conversation history.** Swoop keeps one text exchange in memory for a follow-up when using model interpretation. New Topic clears it. Swoop keeps screen content, audio, transcripts and typed text out of logs. No analytics, update checks or launch at login.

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

### Try Guide first

1. Select **Start** from the menu bar and confirm the Swoop Fixture window.
2. Keep **Guide** selected. Enable Accessibility for Swoop if needed.
3. Enter `show me the search field`. Check that Swoop highlights the field without changing its contents. Try `scroll down` to see the direction and target.
4. Choose **Stop** to end the session.

### Hands-free mode

Choose **Start Hands-Free** to listen for successive requests. The microphone pauses for approvals. Switching the selected window, typing in Swoop’s request field or choosing **Stop Hands-Free** ends the conversation. Restart it explicitly to listen again.

**Without Input Monitoring, typing in another app won’t stop hands-free.** The Show Swoop shortcut is the exception. With monitoring active, typing elsewhere ends hands-free even during readback or between turns. Swoop stops speaking and discards any transcript it hasn’t submitted. A request already submitted can keep running.

Swoop counts key presses without retaining which keys you pressed. The talk shortcut switches to push-to-talk. The Show Swoop shortcut has no such exemption: pressed in another app, it counts as ordinary typing and ends hands-free, with or without Input Monitoring. Swoop discards that turn’s transcript, even if it arrives later. When you start hands-free, Swoop clears any pending modifier press. After that, pressing Command, Option, Shift or Control starts a possible shortcut. You can add more modifiers. Releasing any key before completing the shortcut counts as typing. Holding a modifier alone won’t keep the microphone closed.

With a function-key talk shortcut such as F5, Fn follows the same modifier rules. Otherwise, pressing or releasing Fn counts as typing, even if you were already holding it when you started hands-free.

### Optional model connections

Open Settings to configure an eligible ChatGPT plan or a separately billed OpenAI API key. Pick a model or enter its ID, then run its capability test. This contacts the provider and can consume quota or incur charges. Test image support separately if needed. Switching models clears consent. Swoop never switches billing sources automatically.

With a verified model available, Swoop defaults to interpreting typed and spoken goals with that model. It asks for consent before sending a request. Text review starts on. Each image requires separate approval. Choose **Keep Local** to use the limited offline command set. If a model rejects native structured output, test **JSON by instructions**. Both formats use the same local validation.

Choose **Correct…** to change a model goal while it runs, waits for approval or is interrupted. Swoop stops hands-free listening and declines any pending approval. An action already sent to the app may still take effect. Type your correction or use **Hold to Talk**. Choose **Cancel Correction** to discard it. Turning window images off, withdrawing remote help, or changing the model, mode or window also discards it, including speech still being recorded or finalized. Nothing is sent for it.

The model receives the original goal, up to two recent corrections, up to eight verified step summaries and a flag indicating whether an action may have taken effect. This context cannot authorize an action or supply text to insert. Earlier images are never resent. The same consent, text review and image approval rules apply.

### Numbered highlights

For a comparison or walkthrough, Guide can outline up to four controls at once and number them in the model's order. The panel lists the same numbers for VoiceOver. The model test leaves numbered highlights off unless you turn on **Also test numbered highlights**, which sends one more synthetic request. If the test fails, Guide highlights one control at a time. Skipping it keeps the stored result for that output format; Settings shows it under **Numbered highlights**.

Swoop offers numbering only for model-first Guide goals, and only while Input Monitoring lets it see scrolling. Every control must be one Swoop described to the model in this request, with a position in the current window. Swoop rejects lists that are malformed, mixed, unknown, duplicated or longer than four, along with secure fields, and never acts on a numbered control. Link captions withheld from the model stay withheld in the list, and also when Swoop shows the answer as a single highlight or as text. When Swoop can't draw over the window, the panel lists every numbered control in order instead, under the same checks.

The model's note for a numbered answer appears only while its numbered list does. If Swoop shows the answer as a single highlight, or the numbers clear, the note goes with them. A note for a single highlight is unaffected.

Scrolling, clicking or typing outside Swoop's panel (including Page Down or Space) after Swoop read the window, moving or resizing it, losing Input Monitoring, changing or losing the model or connection, a model without a passing test, Stop and quitting all clear the numbers. Pointer movement and the panel do not. Swoop checks on every input notice and at each window check, so a missed notice still clears them at the next check. They come back only with the next answer.

### Window images and continuous capture

Window images are a separate opt-in after text consent. With model interpretation, each step captures one fresh image of the selected window. Swoop shows that exact image and sends it only after you approve it. Nothing is sent for a rejected image.

Continuous capture is a second opt-in, off by default and available only while window images are on. Instead of a screenshot per step, Swoop keeps one stream of the window. The stream starts only inside a step whose checks pass. It stops 20 seconds after the last step and restarts with the next one. Turning it off, turning window images off, switching connection or model, losing Screen Recording, a privacy refusal or ending the session stops the stream at once and releases its buffers. You must turn it on again afterward.

Privacy checks for each image, streamed or not:

- The app is identified and not excluded, Screen Recording is granted and no app holds Secure Event Input (a password is being typed).
- A complete Accessibility read of the window shows no password field.
- For a streamed frame, these checks also run before the stream starts and immediately before the native start, including whether continuous capture is still on. They run again while the step waits and before the frame is returned. Only a frame presented after the step's checks began counts. Otherwise the step takes one screenshot.
- After the capture, Swoop reads the window with Accessibility again and checks its identity, position and Secure Event Input before preparing the image.

Limitation: privacy checks run per step, not per frame. During the 20 seconds after a step, the stream keeps receiving the window's frames, including a password field that appears in it. Swoop drops these frames on arrival and never keeps or sends them. While continuous capture is on, it checks about every 250 ms for Secure Event Input, an exclusion and a password field in its newest Accessibility read. This check runs on its own schedule, so a slow window lookup can't hold it back. The interval is a target, not a guarantee: a busy Mac can delay a check. If any of them refuses, continuous capture turns off at once. A password field that appears without Secure Event Input is caught only by the next step's Accessibility read. That read withholds the image and turns continuous capture off.

### Try the observation demo

1. Run `make run-fixture` and `make run`.
2. Choose **Start** from the Swoop menu-bar item and select the **Swoop Fixture** window.
3. In the session panel, choose **Allow Screen Recording…**. Grant access in System Settings, then quit and reopen Swoop. macOS asks only once. Swoop never asks at launch.
4. Expand **Visual diagnostics (developer)** and choose **Start Visual Diagnostics**. Type in the fixture's search field, open the Filters menu, scroll the list and resize the window. Orange outlines show the changed regions of each observation.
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
| `make qualify` | Run the macOS qualification smoke test. Use `QUALIFY_STEPS=stress` for synthetic checks without launching the app. |
| `make package` | Build a local release archive in `dist/` and check it contains no fixture or secrets. Nothing is published |
| `make project` | Regenerate the Xcode project from `apps/macos/project.yml` |

The live integration harness runs separately against a freshly launched fixture. `make test-integration` skips unless explicitly enabled. It never requests permissions.

## Architecture

```text
Swift menu bar, session panel, settings and overlay          apps/macos/Swoop
                 |
Swift services: capture, Accessibility, voice, providers          apps/macos/SwoopKit
                 |  one actor owns each engine instance
                 |
        narrow, versioned C ABI                                crates/swoop-core/include/
                 |
Rust decision engine: scope, capture lifecycle,               crates/swoop-core
changed regions, transforms, command policy, verification
```

Swift owns OS objects, permissions, capture, timers and buffer lifetimes. Rust makes deterministic decisions from typed events and injected monotonic time. It never performs I/O, holds platform objects or calls back into Swift. The core receives observation metadata, request text and selected element facts. Pixels, audio and account credentials stay in Swift. The engine contains no operating-system branches, so future Windows and Linux clients can reuse it unchanged.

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
