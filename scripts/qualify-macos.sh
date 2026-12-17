#!/bin/bash
# Offline qualification: app size, launch-to-ready proxy, idle footprint and
# CPU of the Release app, plus synthetic observation stress and teardown checks.
#
#   scripts/qualify-macos.sh [quick|full] [options]
#
#   quick (default)  smoke run of every step in a few minutes. Not evidence.
#   full             footprint 60 s after launch, idle CPU
#                    over 5 minutes, 100 warm launches. Roughly 45 minutes.
#
# Options
#   --skip-build        reuse Release products already in the derived data folder
#   --app PATH          measure this Swoop.app (for example dist/Swoop.app)
#   --baseline PATH     shell baseline app to compare, or `none`
#   --only LIST         comma-separated steps: size,launch,idle,stress
#   --output DIR        result folder (default below)
#   --strict            exit 1 when a provisional target is missed
#
# Environment overrides: QUALIFY_LAUNCHES, QUALIFY_IDLE_RUNS, QUALIFY_FOOTPRINT_AT,
# QUALIFY_CPU_WINDOW, QUALIFY_REPLAY_ROUNDS, QUALIFY_CYCLES, QUALIFY_TRACE_CYCLES,
# QUALIFY_SESSION_SECONDS, QUALIFY_DERIVED_DATA, QUALIFY_REVISION.
#
# Launching the app shows only a menu-bar item: no permission prompt, capture,
# microphone, input or network. The probe stops only the processes it started.
# Nothing is signed, uploaded or published.
set -euo pipefail
export LC_ALL=C

# Everything runs inside main so bash parses the whole file before starting:
# editing or checking out this script during a long run cannot change it.
main() {

start_dir=$PWD
repo_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_root"
qual_dir=scripts/qualification

mode=quick
skip_build=0
strict=0
app=""
baseline=""
only="size,launch,idle,stress"
output=""

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "qualify: $*" >&2; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        quick | full) mode=$1 ;;
        --skip-build) skip_build=1 ;;
        --strict) strict=1 ;;
        --app) app=${2:?--app needs a path}; shift ;;
        --baseline) baseline=${2:?--baseline needs a path or none}; shift ;;
        --only) only=${2:?--only needs a list}; shift ;;
        --output) output=${2:?--output needs a folder}; shift ;;
        -h | --help) usage; exit 0 ;;
        *) die "unknown argument $1 (see --help)" ;;
    esac
    shift
done
for step in ${only//,/ }; do
    case "$step" in size | launch | idle | stress) ;; *) die "unknown step $step" ;; esac
done
# Relative paths are relative to where the script was invoked.
absolute() { case "$1" in "" | none | /*) echo "$1" ;; *) echo "$start_dir/$1" ;; esac; }
app=$(absolute "$app")
baseline=$(absolute "$baseline")
output=$(absolute "$output")
wants() { case ",$only," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

[ "$(uname -s)" = Darwin ] || die "macOS only"
[ "$(uname -m)" = arm64 ] || die "Apple silicon (arm64) only"
for tool in xcodebuild cargo swiftc cc ditto codesign lipo shasum; do
    command -v "$tool" >/dev/null 2>&1 || die "missing $tool"
done

if [ "$mode" = full ]; then
    launches=${QUALIFY_LAUNCHES:-100}
    idle_runs=${QUALIFY_IDLE_RUNS:-3}
    footprint_at=${QUALIFY_FOOTPRINT_AT:-60}
    cpu_window=${QUALIFY_CPU_WINDOW:-300}
    replay_rounds=${QUALIFY_REPLAY_ROUNDS:-200}
    abi_cycles=${QUALIFY_CYCLES:-1000}
    trace_cycles=${QUALIFY_TRACE_CYCLES:-100}
    session_seconds=${QUALIFY_SESSION_SECONDS:-1800}
else
    launches=${QUALIFY_LAUNCHES:-10}
    idle_runs=${QUALIFY_IDLE_RUNS:-1}
    footprint_at=${QUALIFY_FOOTPRINT_AT:-5}
    cpu_window=${QUALIFY_CPU_WINDOW:-15}
    replay_rounds=${QUALIFY_REPLAY_ROUNDS:-10}
    abi_cycles=${QUALIFY_CYCLES:-100}
    trace_cycles=${QUALIFY_TRACE_CYCLES:-100}
    session_seconds=${QUALIFY_SESSION_SECONDS:-1800}
fi

derived=${QUALIFY_DERIVED_DATA:-build/QualificationDerivedData}
work=build/qualification
stamp=$(date -u +%Y%m%dT%H%M%SZ)
if [ -n "${QUALIFY_REVISION:-}" ]; then
    revision=$QUALIFY_REVISION
elif revision=$(git rev-parse --short=12 HEAD 2>/dev/null); then
    [ -z "$(git status --porcelain 2>/dev/null)" ] || revision="$revision-dirty"
else
    revision=unknown
fi
if [ -z "$output" ]; then
    if [ "$mode" = full ]; then
        output=build/qualification/$(date -u +%Y-%m-%d)-$revision-full
    else
        output=$work/$stamp-quick
    fi
fi
logs=$work/logs/$stamp
tools=$work/tools
mkdir -p "$logs" "$tools"
echo "qualify: $mode run, results in $output"

# ---------------------------------------------------------------- build
products=$derived/Build/Products/Release
build_scheme() {
    echo "qualify: building $1 (Release, arm64)"
    xcodebuild -project apps/macos/Swoop.xcodeproj -derivedDataPath "$derived" \
        -destination "platform=macOS,arch=arm64" -scheme "$1" -configuration Release build \
        >"$logs/xcodebuild-$1.log" 2>&1 || die "$1 build failed, see $logs/xcodebuild-$1.log"
}
built_now=0
if [ $skip_build -eq 0 ] && { wants size || wants launch || wants idle; }; then
    [ -n "$app" ] || build_scheme Swoop
    [ -n "$baseline" ] || build_scheme SwoopShellBaseline
    built_now=1
fi
[ -n "$app" ] || app=$products/Swoop.app
[ -n "$baseline" ] || baseline=$products/SwoopShellBaseline.app
[ "$baseline" != none ] || baseline=""
if wants size || wants launch || wants idle; then
    [ -x "$app/Contents/MacOS/Swoop" ] || die "no Swoop executable in $app (build first or pass --app)"
    if [ -n "$baseline" ] && [ ! -d "$baseline" ]; then die "no baseline app at $baseline (pass --baseline none)"; fi
fi
mkdir -p "$output"
app_executable() { local name; name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$1/Contents/Info.plist"); echo "$1/Contents/MacOS/$name"; }

probe=$tools/probe
echo "qualify: compiling the probe"
swiftc -O "$qual_dir/probe.swift" -o "$probe" >"$logs/probe-build.log" 2>&1 || die "probe build failed, see $logs/probe-build.log"

# ---------------------------------------------------------------- metadata
xcode_version=$(xcodebuild -version | awk 'NR == 1 { v = $2 } NR == 2 { b = $3 } END { print v " (" b ")" }')
power=$(pmset -g ps 2>/dev/null | sed -n "1s/.*'\(.*\)'.*/\1/p")
power_mode=$(pmset -g 2>/dev/null | awk '$1 == "powermode" || $1 == "lowpowermode" { print $1 "=" $2; exit }')
case "$power_mode" in
    powermode=0) power_mode=automatic ;; powermode=1 | lowpowermode=1) power_mode=low-power ;;
    powermode=2) power_mode=high-power ;; lowpowermode=0) power_mode=normal ;; *) power_mode=unknown ;;
esac
booted=$(sysctl -n kern.boottime | sed -n 's/^{ sec = \([0-9]*\),.*/\1/p')
displays=$("$probe" displays)
cat >"$output/metadata.txt" <<META
mode=$mode
date_utc=$(date -u +"%Y-%m-%d %H:%M")
revision=$revision
chip=$(sysctl -n machdep.cpu.brand_string)
memory_gb=$(($(sysctl -n hw.memsize) / 1073741824))
cpu_cores=$(sysctl -n hw.physicalcpu)
macos=$(sw_vers -productVersion) ($(sw_vers -buildVersion))
xcode=$xcode_version
swift=$(swiftc --version 2>&1 | sed -n '1s/.*version \([0-9.]*\).*/\1/p')
rust=$(rustc --version | cut -d' ' -f2)
power_source=${power:-unknown}
energy_mode=$power_mode
$(printf '%s\n' "$displays" | tr ' ' '\n')
load_average_at_start=$(sysctl -n vm.loadavg | tr -d '{}' | awk '{ print $1 }')
uptime_hours_at_start=$([ -n "$booted" ] && echo $((($(date +%s) - booted) / 3600)) || echo unknown)
build=Release arm64, launched without a debugger
built_this_run=$([ $built_now -eq 1 ] && echo yes || echo no)
launches=$launches
idle_runs=$idle_runs
footprint_at_s=$footprint_at
cpu_window_s=$cpu_window
replay_rounds=$replay_rounds
abi_cycles=$abi_cycles
trace_cycles=$trace_cycles
session_virtual_s=$session_seconds
network=not used by any step
META
if pgrep -x Swoop >/dev/null 2>&1; then
    echo "qualify: note: another Swoop process is running; it is left alone but may add noise" >&2
    echo "other_swoop_running=yes" >>"$output/metadata.txt"
fi

failures=0
note_failure() { echo "qualify: FAIL $*" >&2; failures=$((failures + 1)); }
field() { printf '%s\n' "$2" | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1; }
mib() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }
stat_of() { printf '%s\n' "$2" | tr ' ' '\n' | sed -n "s/^$1=//p"; }

declare -a labels paths
labels=(Swoop)
paths=("$app")
if [ -n "$baseline" ]; then labels+=(ShellBaseline); paths+=("$baseline"); fi

# ---------------------------------------------------------------- size
size_rows=""
if wants size; then
    echo "qualify: measuring size"
    printf 'app\tbundle_kib\tapparent_bytes\tfiles\texecutable_bytes\tarchs\tzip_bytes\tdsym_inside\tsignature\n' >"$output/size.tsv"
    for i in "${!labels[@]}"; do
        bundle=${paths[$i]}
        kib=$(du -sk "$bundle" | cut -f1)
        apparent=$(find "$bundle" -type f -exec stat -f %z {} + | awk '{ s += $1 } END { print s + 0 }')
        files=$(find "$bundle" -type f | wc -l | tr -d ' ')
        exe=$(app_executable "$bundle")
        exe_bytes=$(stat -f %z "$exe")
        archs=$(lipo -archs "$exe" | tr ' ' ',')
        zip=$tools/size-${labels[$i]}.zip
        rm -f "$zip"
        ditto -c -k --keepParent "$bundle" "$zip"
        zip_bytes=$(stat -f %z "$zip")
        rm -f "$zip"
        dsym=$(find "$bundle" -name '*.dSYM' | wc -l | tr -d ' ')
        signature=$(codesign -dv "$bundle" 2>&1 | sed -n 's/^Signature=//p' | head -1)
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${labels[$i]}" "$kib" "$apparent" "$files" "$exe_bytes" \
            "$archs" "$zip_bytes" "$dsym" "${signature:-none}" >>"$output/size.tsv"
        size_rows+="| ${labels[$i]} | $kib KiB | $apparent B | $files | $exe_bytes B | $archs | $zip_bytes B | $dsym | ${signature:-none} |"$'\n'
        if [ "${labels[$i]}" = Swoop ]; then
            swoop_kib=$kib
            [ "$archs" = arm64 ] || note_failure "expected an arm64-only executable, found $archs"
            [ "$dsym" = 0 ] || note_failure "debug symbols inside the bundle"
        fi
    done
fi

# ---------------------------------------------------------------- launch
launch_rows=""
first_kind=""
if wants launch; then
    echo "qualify: $launches warm launches per app (plus one first launch)"
    printf 'app\trun\tkind\tfinished_launching_ms\tstatus_item_ms\texit_ms\tattributed\tteardown\tresult\n' >"$output/launch.tsv"
    first_kind=$([ $built_now -eq 1 ] && echo first-after-build || echo first-in-trial)
    for i in "${!labels[@]}"; do
        exe=$(app_executable "${paths[$i]}")
        for ((run = 0; run <= launches; run++)); do
            kind=$([ $run -eq 0 ] && echo "$first_kind" || echo warm)
            line=$("$probe" launch "$exe" --ready-timeout 15) || true
            printf '%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${labels[$i]}" "$run" "$kind" \
                "$(field finished_launching_ms "$line")" "$(field status_item_ms "$line")" "$(field exit_ms "$line")" \
                "$(field status_item_attributed "$line")" "$(field teardown "$line")" "$(field result "$line")" \
                >>"$output/launch.tsv"
            [ "$(field result "$line")" = ok ] || note_failure "${labels[$i]} launch $run: ${line:-no output}"
            sleep 1
        done
        for metric in status_item_ms finished_launching_ms exit_ms; do
            case $metric in finished_launching_ms) column=4 ;; status_item_ms) column=5 ;; *) column=6 ;; esac
            warm=$(awk -F'\t' -v a="${labels[$i]}" -v c="$column" '$1 == a && $3 == "warm" && $c != "none" { print $c }' "$output/launch.tsv" | "$probe" stats)
            first=$(awk -F'\t' -v a="${labels[$i]}" -v c="$column" '$1 == a && $2 == 0 { print $c }' "$output/launch.tsv")
            launch_rows+="| ${labels[$i]} | $metric | $first | $(stat_of n "$warm") | $(stat_of median "$warm") | $(stat_of p95 "$warm") | $(stat_of max "$warm") |"$'\n'
            if [ "${labels[$i]}" = Swoop ] && [ "$metric" = status_item_ms ]; then
                swoop_launch_p95=$(stat_of p95 "$warm")
                swoop_launch_n=$(stat_of n "$warm")
            fi
        done
    done
fi

# ---------------------------------------------------------------- idle
idle_rows=""
if wants idle; then
    echo "qualify: $idle_runs idle run(s) per app: footprint at ${footprint_at} s, CPU over ${cpu_window} s"
    printf 'app\trun\tfootprint_bytes\tcpu_percent\tcpu_ms\twakeups_per_s\tfootprint_end_bytes\tresult\n' >"$output/idle.tsv"
    for ((run = 1; run <= idle_runs; run++)); do
        for i in "${!labels[@]}"; do
            line=$("$probe" launch "$(app_executable "${paths[$i]}")" --footprint-at "$footprint_at" --cpu-window "$cpu_window") || true
            printf '%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\n' "${labels[$i]}" "$run" "$(field footprint_bytes "$line")" \
                "$(field cpu_percent "$line")" "$(field cpu_ms "$line")" "$(field wakeups_per_s "$line")" \
                "$(field footprint_end_bytes "$line")" "$(field result "$line")" >>"$output/idle.tsv"
            [ "$(field result "$line")" = ok ] || note_failure "${labels[$i]} idle run $run: ${line:-no output}"
        done
    done
    for i in "${!labels[@]}"; do
        rows() { awk -F'\t' -v a="${labels[$i]}" -v c="$1" '$1 == a && $c != "" { print $c }' "$output/idle.tsv"; }
        fp=$(rows 3 | "$probe" stats)
        cpu=$(rows 4 | "$probe" stats)
        wake=$(rows 6 | "$probe" stats)
        samples=$(rows 3 | while read -r b; do mib "$b"; echo; done | tr '\n' ' ')
        idle_rows+="| ${labels[$i]} | ${samples% } | $(mib "$(stat_of median "$fp")") | $(stat_of median "$cpu") | $(stat_of max "$cpu") | $(stat_of median "$wake") |"$'\n'
        if [ "${labels[$i]}" = Swoop ]; then
            swoop_fp_median=$(stat_of median "$fp")
            swoop_cpu_median=$(stat_of median "$cpu")
        fi
    done
fi

# ---------------------------------------------------------------- stress
stress_rows=""
if wants stress; then
    echo "qualify: synthetic stress (replay x$replay_rounds, $abi_cycles ABI cycles, ${session_seconds} s virtual session)"
    cargo_target=${CARGO_TARGET_DIR:-target}
    cargo build --target-dir "$cargo_target" --locked --release -q -p swoop-fake-platform --bin swoop-replay >"$logs/cargo-replay.log" 2>&1 ||
        die "swoop-replay build failed, see $logs/cargo-replay.log"
    cargo build --target-dir "$cargo_target" --locked --release -q -p swoop-core --lib >"$logs/cargo-core.log" 2>&1 ||
        die "swoop-core build failed, see $logs/cargo-core.log"
    replay=$cargo_target/release/swoop-replay
    cc -std=c11 -O2 -Wall -Wextra -Werror -I crates/swoop-core/include "$qual_dir/abi_stress.c" \
        "$cargo_target/release/libswoop_core.a" -o "$tools/abi_stress" >"$logs/abi-stress-build.log" 2>&1 ||
        die "abi_stress build failed, see $logs/abi-stress-build.log"

    traces=$tools/traces
    rm -rf "$traces"
    "$qual_dir/gen-traces.sh" "$traces" "$trace_cycles" "$session_seconds"
    set -- fixtures/observation/*.trace "$traces"/*.trace
    trace_count=$#
    # Full decision logs must be byte-identical on every round.
    /usr/bin/time -l "$replay" "$@" >"$tools/replay-first.log" 2>"$tools/replay-time.log" ||
        note_failure "trace replay failed (see $tools/replay-first.log)"
    reference=$(shasum -a 256 <"$tools/replay-first.log" | cut -d' ' -f1)
    max_rss=$(awk '/maximum resident set size/ { print $1 }' "$tools/replay-time.log")
    checks=$(sed -n 's/^PASS .*(\([0-9]*\) checks)$/\1/p' "$tools/replay-first.log" | awk '{ s += $1 } END { print s + 0 }')
    mismatches=0
    started=$(date +%s)
    for ((round = 2; round <= replay_rounds; round++)); do
        digest=$("$replay" "$@" 2>&1 | shasum -a 256 | cut -d' ' -f1) || true
        [ "$digest" = "$reference" ] || mismatches=$((mismatches + 1))
    done
    elapsed=$(($(date +%s) - started))
    [ $mismatches -eq 0 ] || note_failure "$mismatches replay rounds differed from the first"
    stress_rows+="| Trace replay | $trace_count traces ($trace_cycles-cycle and ${session_seconds} s generated), $replay_rounds rounds, $checks checks per round | $([ $mismatches -eq 0 ] && echo pass || echo fail) | identical output every round; max RSS $(mib "${max_rss:-0}") MiB; extra rounds took ${elapsed} s |"$'\n'
    cp "$tools/replay-first.log" "$logs/replay-first.log"
    sed -nE 's#^PASS (.*/)?([^/]*\.trace)#PASS \2#p' "$tools/replay-first.log" >"$output/replay.txt"
    sed -nE 's#^FAIL (.*/)?([^/]*\.trace)#FAIL \2#p' "$tools/replay-time.log" >>"$output/replay.txt"

    "$tools/abi_stress" cycles "$abi_cycles" >"$output/abi-cycles.txt" 2>&1 || note_failure "ABI start/stop cycles (see abi-cycles.txt)"
    "$tools/abi_stress" session "$session_seconds" 30 >"$output/abi-session.txt" 2>&1 || note_failure "ABI long session (see abi-session.txt)"
    kv() { sed -n "s/^$1=//p" "$2" | head -1; }
    stress_rows+="| ABI start/stop cycles | $abi_cycles cycles, fresh and reused engines, end while capturing and release-on-idle | $(kv cycles_result "$output/abi-cycles.txt") | starts $(kv cycles_stream_starts "$output/abi-cycles.txt"), stops $(kv cycles_stream_stops "$output/abi-cycles.txt"); footprint growth after warm-up $(kv cycles_footprint_growth_kib "$output/abi-cycles.txt") KiB |"$'\n'
    stress_rows+="| ABI long session | ${session_seconds} s virtual at 30 fps: typing, scrolling, static, spinner, resize, idle release, slow model consumer | $(kv session_result "$output/abi-session.txt") | $(kv session_frames "$output/abi-session.txt") frames, $(kv session_stream_starts "$output/abi-session.txt") stream restarts balanced, max $(kv session_max_regions "$output/abi-session.txt") regions; footprint growth $(kv session_footprint_growth_kib "$output/abi-session.txt") KiB |"$'\n'
fi

# ---------------------------------------------------------------- report
verdict() { # value target
    if [ -z "$1" ]; then echo "untested"; return; fi
    if awk -v v="$1" -v t="$2" 'BEGIN { exit !(v < t) }'; then echo "met"; else echo "missed"; fi
}
quick_note=""
[ "$mode" = full ] || quick_note=" (quick run: indicative only)"
size_verdict=$(verdict "${swoop_kib:-}" 30720)
fp_verdict=$(verdict "${swoop_fp_median:-}" 41943040)
cpu_verdict=$(verdict "${swoop_cpu_median:-}" 0.1)
launch_verdict=$(verdict "${swoop_launch_p95:-}" 300)
launch_claim="proxy"
if [ -n "${swoop_launch_n:-}" ] && [ "$swoop_launch_n" -lt 100 ]; then launch_claim="proxy, fewer than 100 samples: raw values only"; fi
cpu_claim=""
if [ "$cpu_window" -lt 300 ]; then cpu_claim=", window ${cpu_window} s instead of 300 s"; fi
fp_claim=""
if [ "$footprint_at" -lt 60 ]; then fp_claim=", sampled at ${footprint_at} s instead of 60 s"; fi

report=$output/report.md
{
    echo "# Swoop offline qualification ($mode)"
    echo
    echo "Generated by \`scripts/qualify-macos.sh $mode\`."
    [ "$mode" = full ] || echo "**Quick run. Shortened windows and sample counts: a smoke test of the tooling, not release evidence.**"
    echo
    echo "| Field | Value |"
    echo "|---|---|"
    sed 's/=/ | /; s/^/| /; s/$/ |/' "$output/metadata.txt"
    echo
    echo "## Provisional targets"
    echo
    echo "| Metric | Target | Swoop | Status |"
    echo "|---|---|---|---|"
    echo "| Installed app | under 30 MiB | ${swoop_kib:-–} KiB | $size_verdict |"
    echo "| Idle memory 60 s after launch | under 40 MiB | $([ -n "${swoop_fp_median:-}" ] && mib "$swoop_fp_median" || echo –) MiB median$fp_claim | $fp_verdict$quick_note |"
    echo "| Idle CPU over 5 minutes | under 0.1% of one core | ${swoop_cpu_median:-–}% median$cpu_claim | $cpu_verdict$quick_note |"
    echo "| Launch to usable menu item | p95 under 300 ms | ${swoop_launch_p95:-–} ms p95 ($launch_claim) | $launch_verdict, proxy only |"
    echo "| Idle memory after stopping a session | under 40 MiB | not automated | untested: hardware checklist H3 |"
    echo
    if wants size; then
        echo "## Size"
        echo
        echo "| App | Bundle (allocated) | Apparent | Files | Executable | Archs | Zip | dSYM inside | Signature |"
        echo "|---|---|---|---|---|---|---|---|---|"
        printf '%s' "$size_rows"
        echo
    fi
    if wants launch; then
        echo "## Launch-to-ready (proxy)"
        echo
        echo "PROXY DATA. \`status_item_ms\`: process spawn to a new status-bar window registered with the window server (Control Center hosts it on macOS 26), attributed by its removal after exit; poll resolution about 3 ms. \`finished_launching_ms\`: spawn to LaunchServices reporting the app finished launching. Neither proves the menu is drawn or responds. \`exit_ms\`: SIGTERM to exit. The first launch is $first_kind; caches are not purged, so it is not a cold start."
        echo
        echo "| App | Metric | First launch (ms) | Warm n | Median | p95 | Max |"
        echo "|---|---|---|---|---|---|---|"
        printf '%s' "$launch_rows"
        echo
    fi
    if wants idle; then
        echo "## Idle (menu closed, no session, no debugger)"
        echo
        echo "Physical footprint from \`proc_pid_rusage\` (the value \`footprint\` reports) ${footprint_at} s after launch. CPU is user plus system time of the app process over ${cpu_window} s divided by wall time; wakeups are package-idle plus interrupt wakeups. OS helpers and WindowServer are not included."
        echo
        echo "| App | Footprint samples (MiB) | Median (MiB) | CPU median (% of one core) | CPU max | Wakeups/s median |"
        echo "|---|---|---|---|---|---|"
        printf '%s' "$idle_rows"
        echo
    fi
    if wants stress; then
        echo "## Synthetic stress and teardown (offline)"
        echo
        echo "SYNTHETIC DATA. Virtual time and synthetic frames through the portable core; no capture, ScreenCaptureKit buffers or GPU. Proves engine decisions, stream start/stop balance and core memory stability, not the app's native resource release."
        echo
        echo "| Check | Workload | Result | Detail |"
        echo "|---|---|---|---|"
        printf '%s' "$stress_rows"
        echo
    fi
    echo "## Not covered here"
    echo
    echo "Cold start after reboot, first-run permission prompts, active capture memory and CPU, queue behavior with real buffers, physical interruption latency, multi-display alignment, sleep, lock and permission loss, clean-machine install and upgrade."
    echo
    echo "Raw data: \`metadata.txt\`, \`size.tsv\`, \`launch.tsv\`, \`idle.tsv\`, \`replay.txt\`, \`abi-cycles.txt\`, \`abi-session.txt\`. Failed checks: $failures. Target misses: MISSES."
} >"$report"
# Verdicts are computed in subshells, so count misses from the report.
misses=$(grep -c '| missed' "$report" || true)
sed -i '' "s/Target misses: MISSES\./Target misses: $misses./" "$report"

echo
cat "$report"
echo
echo "qualify: wrote $report"
if [ $failures -gt 0 ]; then
    echo "qualify: $failures check(s) failed" >&2
    exit 1
fi
if [ $strict -eq 1 ] && [ "$misses" -gt 0 ]; then
    echo "qualify: $misses provisional target(s) missed (--strict)" >&2
    exit 1
fi
}

main "$@"
