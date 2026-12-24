#!/usr/bin/env bash
# write-review-lease.sh - Mark a PR as under review
#
# Usage: write-review-lease.sh <org> <repo> <pr> [ttl-seconds]
# Writes the PR's lease file, which expires after the TTL (default 1800).

set -euo pipefail

if [[ $# -lt 3 ]]; then
    echo "Usage: write-review-lease.sh <org> <repo> <pr> [ttl-seconds]" >&2
    exit 1
fi

ttl="${4:-1800}"
if [[ ! "${ttl}" =~ ^[1-9][0-9]{0,5}$ ]]; then
    echo "Error: ttl-seconds must be a whole number of seconds from 1 to 999999" >&2
    exit 1
fi

root="${REVIEW_CODE_REVIEW_DIR:-${HOME}/.agents/skills/review-code/.reviews}"
file="${root}/$1/$2/pr-$3.lease.json"
mkdir -p "$(dirname "${file}")"

tmp=$(mktemp "${file}.XXXXXX")
trap 'rm -f "${tmp}"' EXIT
jq -n --argjson expires_at "$(($(date +%s) + ttl))" \
    '{expires_at: $expires_at}' > "${tmp}"
mv "${tmp}" "${file}"
