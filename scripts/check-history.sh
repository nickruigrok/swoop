#!/usr/bin/env bash
# Check every incoming commit, including files deleted before the branch tip.
set -euo pipefail

base=${1:?expected base revision}
head=${2:-HEAD}
git rev-parse --verify "$base^{commit}" >/dev/null
git rev-parse --verify "$head^{commit}" >/dev/null

forbidden=$(git log --full-history --format='%h' -1 "$base..$head" -- \
    ':(icase,glob)**/docs/**' ':(icase,glob)**/benchmarks/**' \
    ':(icase)*.md' ':(icase)*.mdx' ':(icase)*.markdown' ':(icase)*.rst' \
    ':(icase)*.p12' ':(icase)*.pfx' ':(icase)*.key' ':(icase)*.pem' \
    ':(icase,glob)**/.env' ':(icase,glob)**/.env.*' ':(icase,glob)**/Local.xcconfig' \
    ':(top,exclude)README.md' ':(top,exclude)SECURITY.md' \
    ':(top,exclude)CONTRIBUTING.md' ':(top,exclude)CODE_OF_CONDUCT.md' \
    ':(top,exclude)AGENTS.md' ':(top,exclude).github/PULL_REQUEST_TEMPLATE.md')
if [[ -n "$forbidden" ]]; then
    echo "Internal notes, reports or local credentials in $forbidden. Remove them from branch history before merging." >&2
    exit 1
fi
