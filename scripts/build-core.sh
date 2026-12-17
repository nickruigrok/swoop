#!/bin/sh
# Builds the portable Rust core as a static library for the macOS app.
#
# Called by the SwoopKit target's pre-build phase, and usable on its own:
#   scripts/build-core.sh [debug|release] [output-dir]
# Inside Xcode, CONFIGURATION and BUILT_PRODUCTS_DIR choose the profile and
# output directory. Only Apple silicon (arm64) is supported in v1.
set -eu

repo_root=$(cd "$(dirname "$0")/.." && pwd)

if ! command -v cargo >/dev/null 2>&1 && [ -f "$HOME/.cargo/env" ]; then
    # Xcode build phases do not inherit the login shell PATH.
    . "$HOME/.cargo/env"
fi
if ! command -v cargo >/dev/null 2>&1; then
    echo "error: cargo not found. Install Rust from https://rustup.rs and retry." >&2
    exit 1
fi

configuration=${1:-${CONFIGURATION:-Debug}}
case "$configuration" in
    Release | release) profile=release; profile_dir=release ;;
    *) profile=dev; profile_dir=debug ;;
esac
output_dir=${2:-${SWOOP_CORE_LIB_DIR:-${BUILT_PRODUCTS_DIR:-$repo_root/target/xcode}/swoop-core}}
target=aarch64-apple-darwin

for arch in ${ARCHS:-arm64}; do
    if [ "$arch" != "arm64" ]; then
        echo "error: architecture $arch is not supported; Swoop v1 targets Apple silicon (arm64)." >&2
        exit 1
    fi
done

# Match the app's deployment target and keep Xcode's toolchain variables out
# of cargo so builds from Xcode and the command line are identical.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
unset SDKROOT LIBRARY_PATH CPATH CC CXX LD 2>/dev/null || true

cd "$repo_root"
cargo_target_dir=${CARGO_TARGET_DIR:-"$repo_root/target"}
cargo build --target-dir "$cargo_target_dir" --locked -p swoop-core --lib --profile "$profile" --target "$target"

mkdir -p "$output_dir"
built="$cargo_target_dir/$target/$profile_dir/libswoop_core.a"
# Copy only when changed so Xcode does not relink needlessly.
if ! cmp -s "$built" "$output_dir/libswoop_core.a"; then
    cp "$built" "$output_dir/libswoop_core.a"
fi
echo "swoop-core ($profile) -> $output_dir/libswoop_core.a"
