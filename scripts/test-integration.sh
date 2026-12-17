#!/usr/bin/env bash
# Opt-in live integration checks against a freshly launched SwoopFixture.
#
#
#   SWOOP_INTEGRATION=1        required; otherwise this exits 0 without building
#   SWOOP_ALLOW_LIVE_INPUT=1   allow the listen-only event tap (takeover, focus)
#   SWOOP_INTEGRATION_CHECKS   comma list: ax,takeover,focus,capture (default all)
#   SWOOP_INTEGRATION_STRICT=1 skipped checks fail the run
#   SWOOP_INTEGRATION_SKIP_BUILD=1  reuse existing Debug products
#   DERIVED_DATA               default build/DerivedData (same as the Makefile)
#
# Never requests a permission, posts input, contacts a provider or touches
# any process other than the fixture it launches.
set -euo pipefail

if [[ "${SWOOP_INTEGRATION:-}" != "1" ]]; then
    echo "test-integration: skipped (disabled). Set SWOOP_INTEGRATION=1 to run live checks."
    exit 0
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "test-integration: refused: live checks need macOS." >&2
    exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
DERIVED_DATA="${DERIVED_DATA:-build/DerivedData}"
PRODUCTS="$DERIVED_DATA/Build/Products/Debug"

if [[ "${SWOOP_INTEGRATION_SKIP_BUILD:-}" != "1" ]]; then
    xcodebuild -project apps/macos/Swoop.xcodeproj -derivedDataPath "$DERIVED_DATA" \
        -destination 'platform=macOS,arch=arm64' -scheme SwoopIntegration -configuration Debug \
        -quiet build
fi

HARNESS="$PRODUCTS/SwoopIntegration"
FIXTURE="$PRODUCTS/SwoopFixture.app"
for product in "$HARNESS" "$FIXTURE"; do
    if [[ ! -e "$product" ]]; then
        echo "test-integration: refused: missing $product (build the SwoopIntegration scheme first)." >&2
        exit 2
    fi
done

exec "$HARNESS" --fixture "$FIXTURE"
