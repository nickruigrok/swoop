#!/bin/bash
# M0 baseline measurement: release bundle sizes and idle memory of the empty
# Swift menu-bar shell (SwoopShellBaseline) versus Swoop with the linked Rust
# core. Launching never prompts for permissions, captures or uses the network.
#
# Environment:
#   BENCH_IDLE_SECONDS  idle time before sampling memory (default 60, as in the plan)
#   BENCH_RUNS          launches per app (default 3)
#   BENCH_OUTPUT        result file (default build/benchmarks/<date>-m0-shell.md)
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_root"
derived=${DERIVED_DATA:-build/DerivedData}
idle=${BENCH_IDLE_SECONDS:-60}
runs=${BENCH_RUNS:-3}
output=${BENCH_OUTPUT:-build/benchmarks/$(date +%Y-%m-%d)-m0-shell.md}

for scheme in Swoop SwoopShellBaseline; do
    xcodebuild -project apps/macos/Swoop.xcodeproj -derivedDataPath "$derived" -destination "platform=macOS,arch=arm64" \
        -scheme "$scheme" -configuration Release build >/dev/null
done
products="$derived/Build/Products/Release"

kib() { du -sk "$1" | cut -f1; }
bytes() { stat -f %z "$1"; }

measure_footprint() {
    local executable=$1
    "$executable" >/dev/null 2>&1 &
    local pid=$!
    sleep "$idle"
    if ! kill -0 "$pid" 2>/dev/null; then
        echo "error: $executable exited before the memory sample (launch failure?)" >&2
        exit 1
    fi
    local value
    value=$(footprint -p "$pid" -f bytes 2>/dev/null | sed -n 's/.*Footprint: \([0-9]*\) B.*/\1/p' | sed -n '1p') || value=''
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if [ -z "$value" ]; then
        echo "error: could not read the footprint of $executable" >&2
        exit 1
    fi
    echo "$value"
}

mib() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }

declare -a shell_samples swoop_samples
for ((i = 1; i <= runs; i++)); do
    shell_samples+=("$(measure_footprint "$products/SwoopShellBaseline.app/Contents/MacOS/SwoopShellBaseline")")
    swoop_samples+=("$(measure_footprint "$products/Swoop.app/Contents/MacOS/Swoop")")
done

format_samples() { local out=""; for s in "$@"; do out+="$(mib "$s") "; done; echo "${out% }"; }
median() { printf '%s\n' "$@" | sort -n | awk '{ a[NR] = $1 } END { print a[int((NR + 1) / 2)] }'; }

commit=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
if ! git diff --quiet HEAD -- 2>/dev/null || [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    commit="$commit (with uncommitted changes)"
fi
mkdir -p "$(dirname "$output")"
cat >"$output" <<REPORT
# M0 shell measurement

| Field | Value |
|---|---|
| Date | $(date -u +"%Y-%m-%d %H:%M UTC") |
| Revision | $commit |
| Chip | $(sysctl -n machdep.cpu.brand_string) |
| Memory | $(($(sysctl -n hw.memsize) / 1073741824)) GB |
| macOS | $(sw_vers -productVersion) ($(sw_vers -buildVersion)) |
| Xcode | $(xcodebuild -version | head -1 | cut -d' ' -f2) ($(xcodebuild -version | tail -1 | awk '{print $3}')) |
| Rust | $(rustc --version | cut -d' ' -f2) |
| Build | Release, arm64, no debugger |
| Idle time before sample | ${idle} s |
| Runs per app | ${runs} |

## Size

| Artifact | Swift shell only | Swoop (Swift + Rust core) |
|---|---|---|
| App bundle | $(kib "$products/SwoopShellBaseline.app") KiB | $(kib "$products/Swoop.app") KiB |
| Main executable | $(bytes "$products/SwoopShellBaseline.app/Contents/MacOS/SwoopShellBaseline") B | $(bytes "$products/Swoop.app/Contents/MacOS/Swoop") B |
| Rust core static archive (input to the linker, before dead stripping) | — | $(bytes "$products/swoop-core/libswoop_core.a") B |

Target: installed app under 30 MiB. The executable difference includes the Swift
features (session panel, diagnostics, capture) as well as the linked Rust core.

## Idle memory (physical footprint)

| App | Samples (MiB) | Median (MiB) |
|---|---|---|
| Swift shell only | $(format_samples "${shell_samples[@]}") | $(mib "$(median "${shell_samples[@]}")") |
| Swoop (Swift + Rust core) | $(format_samples "${swoop_samples[@]}") | $(mib "$(median "${swoop_samples[@]}")") |

Target: under 40 MiB, ${idle} seconds after launch. Both apps were idle with the
menu closed. Swoop does not create a core engine until a diagnostics session
starts, so this compares the cost of linking and loading the core, not running it.
Launch latency, idle CPU and the after-stop measurement are not covered by this script.
REPORT
echo "Wrote $output"
cat "$output"
