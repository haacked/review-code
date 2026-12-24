#!/usr/bin/env bash
# review-lease-status.sh - Say whether a PR is under review
#
# Usage: review-lease-status.sh <org> <repo> <pr>
# Prints "active" or "free".

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=helpers/review-lease.sh
source "${SCRIPT_DIR}/helpers/review-lease.sh"

if [[ $# -ne 3 ]]; then
    echo "Usage: review-lease-status.sh <org> <repo> <pr>" >&2
    exit 1
fi

if review_lease_active "$(review_lease_file "$1" "$2" "$3")"; then
    echo "active"
else
    echo "free"
fi
