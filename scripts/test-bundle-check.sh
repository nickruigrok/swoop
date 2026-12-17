#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bundle=$(mktemp -d)
trap 'rm -rf "$bundle"' EXIT
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp ../LICENSE "$bundle/Contents/Resources/LICENSE"
binary="$bundle/Contents/MacOS/Swoop"
printf 'Swoop\0' > "$binary"
./check-bundle.sh "$bundle"

expect_rejection() {
    if ./check-bundle.sh "$bundle" 2>/dev/null; then
        echo "unexpectedly accepted $1" >&2
        exit 1
    fi
}
printf 'wrong license' > "$bundle/Contents/Resources/LICENSE"
expect_rejection 'incorrect license'
cp ../LICENSE "$bundle/Contents/Resources/LICENSE"
touch "$bundle/Fixture.txt"
expect_rejection 'fixture filename'
rm "$bundle/Fixture.txt"
for marker in SwoopFixture "sk-$(printf '%024d' 0)"; do
    printf '\0%s\0\n' "$marker" > "$binary"
    dd if=/dev/zero bs=1024 count=512 >> "$binary" 2>/dev/null
    expect_rejection 'early binary match'
done
printf 'Swoop\0' > "$binary"
printf '#!/bin/sh\nexit 2\n' > "$bundle/grep"
chmod +x "$bundle/grep"
PATH="$bundle:$PATH" expect_rejection 'scan error'
