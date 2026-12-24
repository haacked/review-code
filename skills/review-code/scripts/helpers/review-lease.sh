#!/usr/bin/env bash
# review-lease.sh - Read the lease that marks a PR as under review
#
# Usage (sourced):
#   source helpers/review-lease.sh
#   file=$(review_lease_file "org" "repo" 42)
#   if review_lease_active "$file"; then …; fi

# Print the path of a PR's lease file.
review_lease_file() {
    local org="$1" repo="$2" pr="$3"
    local root="${REVIEW_CODE_REVIEW_DIR:-${HOME}/.agents/skills/review-code/.reviews}"
    echo "${root}/${org}/${repo}/pr-${pr}.lease.json"
}

# Succeed while the lease in $1 has not expired. A missing or unreadable lease
# counts as expired, so a corrupt file never blocks a review.
review_lease_active() {
    local file="$1"
    [[ -f "${file}" ]] || return 1
    jq -e --argjson now "$(date +%s)" \
        '(.expires_at | fromdateiso8601) > $now' "${file}" > /dev/null 2>&1
}
