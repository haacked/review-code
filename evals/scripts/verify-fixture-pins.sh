#!/usr/bin/env bash
# verify-fixture-pins.sh - Check that a PR fixture's diff.patch is the change
# from its base_sha to its source_sha.
#
# Usage:
#   verify-fixture-pins.sh <fixture>...       Check each fixture's pins
#   verify-fixture-pins.sh --all              Check every registry fixture with a source_url
#   verify-fixture-pins.sh --find <fixture>   List the PR commits whose files match diff.patch
#
# A <fixture> is a registry id or a fixture directory.
#
# A pin passes when diff.patch applies to base_sha and every file it touches
# ends up with the blob that file has at source_sha. The script compares text
# files after it applies the patch. It compares a binary file whose hunk has no
# content by the post-image hash prefix on its index line. source_sha must be reachable
# from the PR's refs/pull/N/head, because pr-worktree.sh refuses a pin that
# is not.
#
# Environment:
#   EVAL_OBJECT_STORE  A local clone whose objects the cache borrows, so a fetch
#                      downloads only the PR's own commits. Without it, the
#                      first fetch downloads the repository's full history.
#   EVAL_PIN_CACHE     Where the per-repository cache lives
#                      (default: ~/.cache/review-code-evals/pins).
#   EVAL_PIN_REMOTE    Fetch URL (default: https://github.com/<org>/<repo>.git).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EVALS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PIN_CACHE="${EVAL_PIN_CACHE:-${XDG_CACHE_HOME:-${HOME}/.cache}/review-code-evals/pins}"

source "${SCRIPT_DIR}/helpers/eval-helpers.sh"

# Args: $1 = registry id or fixture directory
# Outputs: the fixture directory
fixture_dir() {
    if [[ -d "$1" ]]; then
        (cd "$1" && pwd)
    else
        resolve_benchmark_dir "$1"
    fi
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

# List each file the patch touches, as "text<TAB>path" or "binary<TAB>path".
# git apply drops every path outside the current directory when it runs in a
# repository subdirectory. numstat runs in the bare cache to avoid that.
# Args: $1 = cache, $2 = patch file
patch_paths() {
    local record added path
    while IFS= read -r -d '' record; do
        added="${record%%$'\t'*}"
        path="${record#*$'\t'}"
        path="${path#*$'\t'}"
        if [[ "${added}" == "-" ]]; then
            printf 'binary\t%s\n' "${path}"
        else
            printf 'text\t%s\n' "${path}"
        fi
    done < <(git -C "$1" apply --numstat -z "$2")
}

# Succeeds when the patch renames a binary file and leaves out its content.
# The apply skips that file. Its old path then stays in the index, and the
# script cannot compare it.
# Args: $1 = patch file
renames_binary_without_content() {
    awk '
        /^diff --git / { renamed = 0 }
        /^rename from / { renamed = 1 }
        renamed && /^Binary files / { found = 1 }
        END { exit !found }
    ' "$1"
}

# git apply --exclude takes a wildmatch pattern. A literal path needs its
# pattern characters escaped.
# Args: $1 = path
glob_escape() {
    # shellcheck disable=SC2001  # bash 5.2's patsub_replacement changes what \ and & mean in a ${var//} replacement.
    sed 's/[][*?\\]/\\&/g' <<< "$1"
}

# The post-image hash on a binary file's index line, as the patch abbreviates it.
# Args: $1 = patch file, $2 = path
binary_post_image() {
    awk -v want=" b/$2" '
        index($0, "diff --git ") == 1 {
            in_file = (substr($0, length($0) - length(want) + 1) == want)
            next
        }
        in_file && /^index / { split($2, hashes, "\\.\\."); print hashes[2]; exit }
    ' "$1"
}

# Print each file whose content at head differs from base with the patch applied.
# The paths come from comparing the index with base after the apply. That
# comparison includes a rename's old path.
# Args: $1 = cache, $2 = patch file, $3 = base sha, $4 = head sha
# Returns: 0 when every file matches, 1 when any differs, 2 when the patch
#          does not apply to base, 3 when the patch touches no files, 4 when
#          it renames a binary file without its content
patch_mismatches() {
    local cache="$1" patch="$2" base="$3" head="$4"
    local binary_paths=() excludes=() kind path touched=0
    while IFS=$'\t' read -r kind path; do
        touched=$((touched + 1))
        if [[ "${kind}" == "binary" ]]; then
            binary_paths+=("${path}")
            excludes+=("--exclude=$(glob_escape "${path}")")
        fi
    done < <(patch_paths "${cache}" "${patch}")
    [[ ${touched} -gt 0 ]] || return 3
    renames_binary_without_content "${patch}" && return 4

    local index
    index=$(mktemp)
    if ! GIT_INDEX_FILE="${index}" git -C "${cache}" read-tree "${base}" 2> /dev/null \
        || ! GIT_INDEX_FILE="${index}" git -C "${cache}" apply --cached "${excludes[@]}" "${patch}" 2> /dev/null; then
        rm -f "${index}"
        return 2
    fi

    local applied=() differing=()
    mapfile -t -d '' applied < <(GIT_INDEX_FILE="${index}" git -C "${cache}" \
        diff-index -z --cached --name-only --no-renames "${base}")
    if [[ ${#applied[@]} -gt 0 ]]; then
        mapfile -t -d '' differing < <(GIT_INDEX_FILE="${index}" git --literal-pathspecs -C "${cache}" \
            diff-index -z --cached --name-only --no-renames "${head}" -- "${applied[@]}")
    fi
    rm -f "${index}"

    if [[ ${#binary_paths[@]} -gt 0 ]]; then
        local -A actual=()
        local entry sha
        while IFS= read -r -d '' entry; do
            read -r _ _ sha <<< "${entry%%$'\t'*}"
            actual["${entry#*$'\t'}"]="${sha}"
        done < <(git --literal-pathspecs -C "${cache}" ls-tree -r -z "${head}" -- "${binary_paths[@]}")

        local expected
        for path in "${binary_paths[@]}"; do
            expected=$(binary_post_image "${patch}" "${path}")
            if [[ "${expected}" =~ ^0+$ ]]; then
                [[ -z "${actual[${path}]:-}" ]] || differing+=("${path}")
            elif [[ -z "${expected}" || "${actual[${path}]:-}" != "${expected}"* ]]; then
                differing+=("${path}")
            fi
        done
    fi

    [[ ${#differing[@]} -eq 0 ]] && return 0
    printf '%s\n' "${differing[@]}"
    return 1
}

# Args: $1 = fixture directory
# Returns: 0 when the pins match diff.patch
verify_fixture() {
    local dir="$1" id
    id=$(basename "${dir}")
    local pr_org pr_repo pr_number
    if ! parse_benchmark_pr_url "$(jq -r '.source_url // ""' "${dir}/metadata.json")"; then
        echo "skip ${id}: not a PR fixture"
        return 0
    fi

    local source_sha base_sha
    source_sha=$(jq -r '.source_sha // ""' "${dir}/metadata.json")
    base_sha=$(jq -r '.base_sha // ""' "${dir}/metadata.json")
    if [[ -z "${source_sha}" || -z "${base_sha}" ]]; then
        echo "FAIL ${id}: metadata.json needs both source_sha and base_sha"
        return 1
    fi

    local key="${pr_org}/${pr_repo}" pr_ref="refs/pull/${pr_number}/head" cache
    cache=$(cache_for "${key}")
    if ! git -C "${cache}" rev-parse -q --verify "${pr_ref}" > /dev/null; then
        echo "FAIL ${id}: ${pr_ref} could not be fetched from $(remote_for "${key}")"
        return 1
    fi
    fetch_missing_commits "${cache}" "$(remote_for "${key}")" "${source_sha}" "${base_sha}"

    if ! git -C "${cache}" merge-base --is-ancestor "${source_sha}" "${pr_ref}" 2> /dev/null; then
        echo "FAIL ${id}: source_sha ${source_sha} is not reachable from ${pr_ref}"
        return 1
    fi
    if ! git -C "${cache}" merge-base --is-ancestor "${base_sha}" "${source_sha}" 2> /dev/null; then
        echo "FAIL ${id}: base_sha ${base_sha} is not an ancestor of source_sha ${source_sha}"
        return 1
    fi

    local differing status=0
    differing=$(patch_mismatches "${cache}" "${dir}/diff.patch" "${base_sha}" "${source_sha}") || status=$?
    case "${status}" in
        0)
            echo "ok ${id}"
            return 0
            ;;
        2) echo "FAIL ${id}: diff.patch does not apply to base_sha ${base_sha}" ;;
        3) echo "FAIL ${id}: diff.patch touches no files" ;;
        4) echo "FAIL ${id}: diff.patch renames a binary file without its content, so its old path can't be checked" ;;
        *)
            echo "FAIL ${id}: these files differ at source_sha ${source_sha}:"
            local path
            while IFS= read -r path; do
                echo "    ${path}"
            done <<< "${differing}"
            ;;
    esac
    return 1
}

# List each commit of the PR whose files match diff.patch, with its merge base.
# The upstream is the first parent of the PR's merge commit, which gh reports.
# Args: $1 = fixture directory
find_pins() {
    local dir="$1"
    local pr_org pr_repo pr_number
    if ! parse_benchmark_pr_url "$(jq -r '.source_url // ""' "${dir}/metadata.json")"; then
        echo "Error: $(basename "${dir}") has no GitHub PR source_url" >&2
        return 1
    fi

    fetch_pr_heads "${dir}"
    local key="${pr_org}/${pr_repo}" pr_ref="refs/pull/${pr_number}/head" cache
    cache=$(cache_for "${key}")
    if [[ -z "$(patch_paths "${cache}" "${dir}/diff.patch")" ]]; then
        echo "Error: $(basename "${dir}")'s diff.patch touches no files" >&2
        return 1
    fi

    local merge
    merge=$(gh api "repos/${key}/pulls/${pr_number}" --jq '.merge_commit_sha' 2> /dev/null) || merge=""
    if [[ -z "${merge}" || "${merge}" == "null" ]]; then
        echo "Error: gh did not report a merge commit for ${key}#${pr_number}" >&2
        return 1
    fi
    fetch_missing_commits "${cache}" "$(remote_for "${key}")" "${merge}"

    local upstream="${merge}^1" found=false commit base
    while IFS= read -r commit; do
        base=$(git -C "${cache}" merge-base "${commit}" "${upstream}")
        if patch_mismatches "${cache}" "${dir}/diff.patch" "${base}" "${commit}" > /dev/null; then
            echo "${commit} base_sha=${base}"
            found=true
        fi
    done < <(git -C "${cache}" rev-list "${pr_ref}" --not "${upstream}")

    if [[ "${found}" == "false" ]]; then
        echo "No commit of ${key}#${pr_number} matches $(basename "${dir}")'s diff.patch" >&2
        return 1
    fi
}

main() {
    if [[ $# -eq 0 ]]; then
        echo "Usage: verify-fixture-pins.sh <fixture>... | --all | --find <fixture>" >&2
        exit 1
    fi

    if [[ "$1" == "--find" ]]; then
        find_pins "$(fixture_dir "${2:?--find requires a fixture}")"
        return
    fi

    local fixtures=() arg dir
    if [[ "$1" == "--all" ]]; then
        local pr_org pr_repo pr_number
        while IFS= read -r arg; do
            dir=$(resolve_benchmark_dir "${arg}")
            parse_benchmark_pr_url "$(jq -r '.source_url // ""' "${dir}/metadata.json")" && fixtures+=("${dir}")
        done < <(jq -r '.benchmarks[].id' "${REGISTRY}")
    else
        for arg in "$@"; do
            fixtures+=("$(fixture_dir "${arg}")")
        done
    fi

    fetch_pr_heads "${fixtures[@]}"

    local failed=0
    for dir in "${fixtures[@]}"; do
        verify_fixture "${dir}" || failed=$((failed + 1))
    done
    if [[ ${failed} -gt 0 ]]; then
        echo "${failed} fixture(s) failed" >&2
        exit 1
    fi
}

main "$@"
