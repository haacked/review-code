#!/usr/bin/env bash
# shellcheck disable=SC2154  # EVALS_DIR is set by the sourcing script (see header)
# eval-helpers.sh - Shared helper functions for eval scripts
#
# Provides:
#   BENCHMARKS_DIR, REGISTRY - The fixture root and its registry.json. Set
#                              EVAL_BENCHMARKS_DIR to read fixtures from
#                              another root.
#   use_fixture_root()       - Switch both to another root
#   recorded_fixture_root()  - The name of the current root for a manifest
#   is_tune_fixture()        - Whether a fixture's id can be printed
#   run_for_fixture()        - Run a command, and hide its output for a held-out
#                              fixture
#   CRAFTED_REVIEW_BRANCH    - The branch a crafted fixture's review repo puts
#                              diff.patch on
#   parse_benchmark_pr_url() - Split a GitHub PR URL into org, repo, and number
#   read_pr_pins()           - Read a PR fixture's PR and pinned commits
#   build_crafted_repo()     - Build the repo a crafted fixture is reviewed in
#   cache_for()              - Create the bare object cache for one repository
#   remote_for()             - The URL that PR commits are fetched from
#   fetch_pr_heads()         - Fetch refs/pull/N/head for PR fixtures
#   fetch_missing_commits()  - Fetch commits the cache does not have
#   build_pr_origin()        - Build a bare repo that stops at a PR fixture's pins
#   clone_pr_origin()        - Clone that repo for one review
#   resolve_benchmark_dir()  - Resolve benchmark directory from ID
#   check_match()            - Generic finding/trap matching logic
#   check_finding_match()    - Check if a parsed finding matches an expected finding
#   check_trap_match()       - Check if a parsed finding triggers a false-positive trap
#
# Requires EVALS_DIR to be set by the sourcing script.
#
# Environment:
#   EVAL_OBJECT_STORE  A local clone whose objects the cache borrows, so a fetch
#                      downloads only the PR's own commits. Without it, the
#                      first fetch downloads the repository's full history.
#   EVAL_PIN_CACHE     Where the per-repository cache lives
#                      (default: ~/.cache/review-code-evals/pins).
#   EVAL_PIN_REMOTE    Fetch URL (default: https://github.com/<org>/<repo>.git).

CHECKED_IN_ROOT="evals/benchmarks"

# Args: $1 = an absolute path, or a path relative to this checkout
# Sets: BENCHMARKS_DIR and REGISTRY
use_fixture_root() {
    BENCHMARKS_DIR="$1"
    [[ "$1" == /* ]] || BENCHMARKS_DIR="${EVALS_DIR%/*}/$1"
    REGISTRY="${BENCHMARKS_DIR}/registry.json"
}
use_fixture_root "${EVAL_BENCHMARKS_DIR:-${CHECKED_IN_ROOT}}"

# The checked-in root gets a relative name, because its path differs between
# worktrees.
recorded_fixture_root() {
    if [[ "${BENCHMARKS_DIR}" -ef "${EVALS_DIR%/*}/${CHECKED_IN_ROOT}" ]]; then
        echo "${CHECKED_IN_ROOT}"
    else
        (cd "${BENCHMARKS_DIR}" && pwd -P)
    fi
}
# The reviewer reads the branch name, so it says nothing about the fixture.
CRAFTED_REVIEW_BRANCH="feature"
PIN_CACHE="${EVAL_PIN_CACHE:-${XDG_CACHE_HOME:-${HOME}/.cache}/review-code-evals/pins}"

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

# Read which PR a fixture reviews and at which commits. A missing pin reads as
# empty. Callers declare the variables local before calling.
# Args: $1 = bench dir
# Sets: source_url, source_sha, base_sha, pr_org, pr_repo, pr_number
# Returns: 1 when the fixture has no GitHub PR URL
read_pr_pins() {
    source_url=$(jq -r '.source_url // ""' "$1/metadata.json")
    source_sha=$(jq -r '.source_sha // ""' "$1/metadata.json")
    base_sha=$(jq -r '.base_sha // ""' "$1/metadata.json")
    parse_benchmark_pr_url "${source_url}"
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
    # must not run against fixture commits. The fixed date gives every
    # repetition the same commit SHAs.
    local date="2026-01-01T00:00:00Z"
    local git=(env GIT_AUTHOR_DATE="${date}" GIT_COMMITTER_DATE="${date}" git -c core.hooksPath=/dev/null -c commit.gpgsign=false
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

# Create the bare cache for one repository and point it at EVAL_OBJECT_STORE.
# Args: $1 = org/repo
# Outputs: the cache path
cache_for() {
    local cache="${PIN_CACHE}/$1.git"
    git init --quiet --bare "${cache}"
    if [[ -n "${EVAL_OBJECT_STORE:-}" ]]; then
        local objects="${EVAL_OBJECT_STORE%/}/objects"
        [[ -d "${EVAL_OBJECT_STORE%/}/.git/objects" ]] && objects="${EVAL_OBJECT_STORE%/}/.git/objects"
        echo "${objects}" > "${cache}/objects/info/alternates"
    fi
    echo "${cache}"
}

# Args: $1 = org/repo
remote_for() {
    echo "${EVAL_PIN_REMOTE:-https://github.com/$1.git}"
}

# Fetch refs/pull/N/head for every PR fixture. Each repository gets one fetch.
# Args: fixture directories
fetch_pr_heads() {
    local -A numbers=()
    local dir pr_org pr_repo pr_number
    for dir in "$@"; do
        parse_benchmark_pr_url "$(jq -r '.source_url // ""' "${dir}/metadata.json")" || continue
        numbers["${pr_org}/${pr_repo}"]+=" ${pr_number}"
    done

    local key number
    for key in "${!numbers[@]}"; do
        local refspecs=()
        for number in ${numbers[${key}]}; do
            refspecs+=("+refs/pull/${number}/head:refs/pull/${number}/head")
        done
        git -C "$(cache_for "${key}")" fetch --quiet --no-tags "$(remote_for "${key}")" "${refspecs[@]}" \
            || echo "Warning: could not fetch PR heads for ${key}" >&2
    done
}

# Args: $1 = cache, $2 = remote URL, remaining = commit shas
fetch_missing_commits() {
    local cache="$1" remote="$2"
    shift 2
    local sha missing=()
    for sha in "$@"; do
        git -C "${cache}" cat-file -e "${sha}^{commit}" 2> /dev/null || missing+=("${sha}")
    done
    [[ ${#missing[@]} -eq 0 ]] \
        || git -C "${cache}" fetch --quiet --no-tags "${remote}" "${missing[@]}" 2> /dev/null || true
}

# Build a bare repo that holds a PR fixture's history up to its pins: master at
# base_sha and refs/pull/N/head at source_sha. The PR's later commits and its
# fix would give the reviewer the answer. The new repo holds its own objects,
# because a repo that borrows them through alternates can list every commit in
# the full clone. --window=0 skips the search for new deltas, which takes minutes
# on a large history.
# Args: $1 = bench dir, $2 = absolute path of the repo to create
# Returns: 1 when a pin or diff.patch is missing, or a pin cannot be fetched
build_pr_origin() {
    local bench_dir="$1" origin="$2"
    local source_url source_sha base_sha pr_org pr_repo pr_number
    read_pr_pins "${bench_dir}" || return 1
    if [[ -z "${source_sha}" || -z "${base_sha}" || ! -f "${bench_dir}/diff.patch" ]]; then
        echo "Error: a PR fixture needs source_sha, base_sha, and diff.patch" >&2
        return 1
    fi

    local key="${pr_org}/${pr_repo}" cache
    cache=$(cache_for "${key}") || return 1
    if ! git -C "${cache}" cat-file -e "${source_sha}^{commit}" 2> /dev/null; then
        fetch_pr_heads "${bench_dir}"
    fi
    fetch_missing_commits "${cache}" "$(remote_for "${key}")" "${source_sha}" "${base_sha}"
    if ! git -C "${cache}" merge-base --is-ancestor "${base_sha}" "${source_sha}" 2> /dev/null; then
        echo "Error: could not fetch the pins, or base_sha is not an ancestor of source_sha" >&2
        return 1
    fi

    git init --quiet --bare -b master "${origin}" || return 1
    printf '%s\n' "${base_sha}" "${source_sha}" \
        | git -C "${cache}" pack-objects --quiet --revs --window=0 --delta-base-offset \
            "${origin}/objects/pack/pack" > /dev/null || return 1
    git -C "${origin}" update-ref refs/heads/master "${base_sha}" || return 1
    git -C "${origin}" update-ref "refs/pull/${pr_number}/head" "${source_sha}"
}

# Clone the repo build_pr_origin made, with its own bare origin so that nothing
# one review writes there reaches the next. Git hardlinks the objects.
# Args: $1 = repo from build_pr_origin, $2 = work dir
# Creates: $2/origin.git and $2/repo, left on the PR's pinned commit
clone_pr_origin() {
    local source_repo="$1" origin="$2/origin.git" repo="$2/repo" pr_ref
    git clone --quiet --mirror "${source_repo}" "${origin}" || return 1
    git -C "${origin}" config --remove-section remote.origin || return 1
    git clone --quiet --no-tags --no-checkout --origin origin "${origin}" "${repo}" || return 1

    pr_ref=$(git -C "${origin}" for-each-ref --format='%(refname)' refs/pull)
    git -C "${repo}" fetch --quiet --no-tags origin "+${pr_ref}:${pr_ref}" || return 1
    GIT_LFS_SKIP_SMUDGE=1 git -C "${repo}" -c core.hooksPath=/dev/null checkout --quiet --detach "${pr_ref}"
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

# Whether a fixture is in the tune split. No script prints the id of any other
# fixture. One whose split cannot be read counts as held out.
# Args: $1 = benchmark ID
is_tune_fixture() {
    local dir
    dir=$(resolve_benchmark_dir "$1" 2> /dev/null) \
        && [[ "$(jq -r '.split' "${dir}/metadata.json" 2> /dev/null)" == "tune" ]]
}

# Run a command that works on one fixture, in this shell. For a held-out fixture,
# print only a count, and send the command's output to a log.
# Args: $1 = benchmark ID, $2 = log file, $3 = what the script is doing, such as
#       "Scoring", remaining = the command
# Adds to: HELD_OUT_COUNT
HELD_OUT_COUNT=0
run_for_fixture() {
    local id="$1" log="$2" doing="$3"
    shift 3
    if is_tune_fixture "${id}"; then
        "$@"
    else
        HELD_OUT_COUNT=$((HELD_OUT_COUNT + 1))
        echo "${doing} held-out fixture ${HELD_OUT_COUNT}"
        "$@" >> "${log}" 2>&1
    fi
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
