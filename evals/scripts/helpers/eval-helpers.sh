#!/usr/bin/env bash
# shellcheck disable=SC2154  # EVALS_DIR is set by the sourcing script (see header)
# eval-helpers.sh - Shared helper functions for eval scripts
#
# Provides:
#   BENCHMARKS_DIR, REGISTRY - The fixture root and its registry.json. Set
#                              EVAL_BENCHMARKS_DIR to read fixtures from
#                              another root.
#   CRAFTED_REVIEW_BRANCH    - The branch a crafted fixture's review repo puts
#                              diff.patch on
#   parse_benchmark_pr_url() - Split a GitHub PR URL into org, repo, and number
#   build_crafted_repo()     - Build the repo a crafted fixture is reviewed in
#   resolve_benchmark_dir()  - Resolve benchmark directory from ID
#   read_benchmark_diff()    - Read diff content for a benchmark
#   check_match()            - Generic finding/trap matching logic
#   check_finding_match()    - Check if a parsed finding matches an expected finding
#   check_trap_match()       - Check if a parsed finding triggers a false-positive trap
#
# Requires EVALS_DIR to be set by the sourcing script.

BENCHMARKS_DIR="${EVAL_BENCHMARKS_DIR:-${EVALS_DIR}/benchmarks}"
REGISTRY="${BENCHMARKS_DIR}/registry.json"
# The reviewer reads the branch name, so it says nothing about the fixture.
CRAFTED_REVIEW_BRANCH="feature"

# Split a GitHub PR URL into its lowercase org and repo and its number.
# Callers declare pr_org, pr_repo, and pr_number local before calling.
# Args: $1 = PR URL
# Sets: pr_org, pr_repo, pr_number
# Returns: 1 when $1 is not a GitHub PR URL
parse_benchmark_pr_url() {
    [[ "$1" =~ github\.com/([^/]+)/([^/]+)/pull/([0-9]+) ]] || return 1
    pr_org=$(tr '[:upper:]' '[:lower:]' <<< "${BASH_REMATCH[1]}")
    pr_repo=$(tr '[:upper:]' '[:lower:]' <<< "${BASH_REMATCH[2]}")
    pr_number="${BASH_REMATCH[3]}"
}

# Build the repo a crafted fixture is reviewed in. Its main holds base.patch, or
# one empty commit when the fixture has none. CRAFTED_REVIEW_BRANCH adds
# diff.patch on top. Its origin is a local bare repo, so a reviewer that fetches
# sees the same main. origin/HEAD names main, so the skill picks main as base.
# Args: $1 = bench dir, $2 = work dir
# Creates: $2/origin.git and $2/repo, left on CRAFTED_REVIEW_BRANCH
# Returns: 1 when a patch does not apply
build_crafted_repo() {
    local bench_dir
    bench_dir=$(cd "$1" && pwd) || return 1
    local origin="$2/origin.git"
    local repo="$2/repo"
    # The host may have no git identity. Its global hooks and signing settings
    # must not run against fixture commits.
    local git=(git -c core.hooksPath=/dev/null -c commit.gpgsign=false
        -c user.name=eval -c user.email=eval@localhost -C "${repo}")

    git init --quiet --bare -b main "${origin}" || return 1
    git init --quiet -b main "${repo}" || return 1
    if [[ -f "${bench_dir}/base.patch" ]]; then
        "${git[@]}" apply --index "${bench_dir}/base.patch" || return 1
    fi
    "${git[@]}" commit --quiet --allow-empty -m "Initial commit" || return 1
    "${git[@]}" remote add origin "${origin}"
    "${git[@]}" push --quiet origin main || return 1
    "${git[@]}" remote set-head origin main || return 1

    "${git[@]}" checkout --quiet -b "${CRAFTED_REVIEW_BRANCH}"
    "${git[@]}" apply --index "${bench_dir}/diff.patch" || return 1
    "${git[@]}" commit --quiet -m "Apply change" || return 1
}

# Resolve the benchmark directory from an ID.
# Args: $1 = benchmark ID
resolve_benchmark_dir() {
    local id="$1"
    local category
    category=$(jq -r --arg id "${id}" '.benchmarks[] | select(.id == $id) | .category' "${REGISTRY}")
    if [[ -z "${category}" ]]; then
        echo "Error: benchmark '${id}' not found in registry" >&2
        return 1
    fi
    echo "${BENCHMARKS_DIR}/${category}/${id}"
}

# Read the diff content for a benchmark.
# Uses frozen diff.patch if available, otherwise fetches via gh pr diff for PR benchmarks.
# Args: $1 = bench dir
# Outputs: diff content on stdout
read_benchmark_diff() {
    local bench_dir="$1"

    # Prefer local diff.patch (always present for crafted benchmarks, frozen for PR benchmarks)
    if [[ -f "${bench_dir}/diff.patch" ]]; then
        cat "${bench_dir}/diff.patch"
        return
    fi

    # For PR benchmarks without a frozen diff, fetch from GitHub
    local source_url
    source_url=$(jq -r '.source_url // empty' "${bench_dir}/metadata.json" 2> /dev/null)
    local pr_org pr_repo pr_number
    if parse_benchmark_pr_url "${source_url}"; then
        gh pr diff "${pr_number}" --repo "${pr_org}/${pr_repo}" 2> /dev/null
        return
    fi

    echo "Error: no diff available for benchmark in ${bench_dir}" >&2
    return 1
}

# Generic match check for findings and traps.
# A match requires: same file path, overlapping line range (within $margin),
# and at least one keyword present in the description.
# Args: $1 = parsed finding (JSON), $2 = expected entry (JSON),
#        $3 = line margin, $4 = jq keyword field expression (e.g. '.keywords[]')
# Returns: 0 if match, 1 if no match
check_match() {
    local parsed="$1"
    local expected="$2"
    local margin="$3"
    local keyword_field="$4"

    local parsed_file parsed_line
    parsed_file=$(echo "${parsed}" | jq -r '.file')
    parsed_line=$(echo "${parsed}" | jq -r '.line')

    local expected_file expected_start expected_end
    expected_file=$(echo "${expected}" | jq -r '.file')
    expected_start=$(echo "${expected}" | jq -r '.line_start')
    expected_end=$(echo "${expected}" | jq -r '.line_end')

    # File must match (allow partial path match), or skip if parsed file is empty
    if [[ -n "${parsed_file}" ]]; then
        if [[ "${parsed_file}" != *"${expected_file}"* ]] && [[ "${expected_file}" != *"${parsed_file}"* ]]; then
            return 1
        fi
    fi

    # Line must be within a generous range (within margin lines of the expected range).
    # Skip line check when parsed line is 0 (unknown) or expected range is null.
    if [[ "${parsed_line}" != "0" ]] && [[ "${expected_start}" != "null" ]] && [[ "${expected_end}" != "null" ]]; then
        if ((parsed_line < expected_start - margin || parsed_line > expected_end + margin)); then
            return 1
        fi
    fi

    # At least one keyword must appear in the description (case-insensitive)
    local desc
    desc=$(echo "${parsed}" | jq -r '.description' | tr '[:upper:]' '[:lower:]')

    local keyword_found=false
    while IFS= read -r kw; do
        kw_lower=$(echo "${kw}" | tr '[:upper:]' '[:lower:]')
        if [[ "${desc}" == *"${kw_lower}"* ]]; then
            keyword_found=true
            break
        fi
    done < <(echo "${expected}" | jq -r "${keyword_field}")

    if [[ "${keyword_found}" != "true" ]]; then
        return 1
    fi

    return 0
}

# Check if a parsed finding matches an expected finding from the answer key.
# Args: $1 = parsed finding (JSON), $2 = expected finding (JSON)
# Returns: 0 if match, 1 if no match
check_finding_match() {
    check_match "$1" "$2" 10 '.keywords[]?'
}

# Check if a parsed finding triggers a false-positive trap.
# Args: $1 = parsed finding (JSON), $2 = trap (JSON)
# Returns: 0 if trap triggered, 1 if not
check_trap_match() {
    check_match "$1" "$2" 5 '.trap_keywords[]?'
}
