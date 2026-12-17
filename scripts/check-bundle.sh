#!/bin/bash
# Inspect the entire bundle, including binaries, without printing matched data.
set -euo pipefail
export LC_ALL=C
bundle=${1:?expected an app bundle}
fail() { echo "package check failed: $*" >&2; exit 1; }

[[ -f "$bundle/Contents/MacOS/Swoop" ]] || fail "missing executable"
cmp -s "$(dirname "$0")/../LICENSE" "$bundle/Contents/Resources/LICENSE" || fail "missing or incorrect license"
unexpected=$(find "$bundle" -iname '*fixture*' -o -iname '*baseline*') || fail "cannot enumerate bundle"
[[ -z "$unexpected" ]] || fail "fixture or baseline files inside Swoop.app"

# Read through EOF. grep -q can mask I/O errors or interrupt an upstream writer.
if grep -arE 'SwoopFixture|fixture[.]search|sk-[A-Za-z0-9_-]{20,}|BEGIN ((RSA|EC|OPENSSH) )?PRIVATE KEY' "$bundle" >/dev/null; then
    fail "fixture reference or secret-like string inside Swoop.app"
else
    [[ $? -eq 1 ]] || fail "cannot scan bundle contents"
fi
