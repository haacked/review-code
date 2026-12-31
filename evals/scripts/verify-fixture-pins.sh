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
# EVAL_OBJECT_STORE, EVAL_PIN_CACHE, and EVAL_PIN_REMOTE set where the commits come
# from. See helpers/eval-helpers.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC2034  # eval-helpers.sh reads EVALS_DIR
EVALS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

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
    # shellcheck disable=SC2034  # read_pr_pins sets source_url
    local source_url source_sha base_sha pr_org pr_repo pr_number
    if ! read_pr_pins "${dir}"; then
        echo "skip ${id}: not a PR fixture"
        return 0
    fi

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

    local fixtures=() arg dir failed=0
    if [[ "$1" == "--all" ]]; then
        local pr_org pr_repo pr_number url
        while IFS= read -r arg; do
            dir=$(resolve_benchmark_dir "${arg}")
            if ! url=$(jq -r '.source_url // ""' "${dir}/metadata.json" 2> /dev/null); then
                echo "FAIL a fixture whose metadata.json cannot be read"
                failed=$((failed + 1))
            elif parse_benchmark_pr_url "${url}"; then
                fixtures+=("${dir}")
            fi
        done < <(jq -r '.benchmarks[].id' "${REGISTRY}")
    else
        for arg in "$@"; do
            fixtures+=("$(fixture_dir "${arg}")")
        done
    fi

    # git names the PR that it cannot fetch, which can be a held-out one.
    # verify_fixture reports each PR that is missing.
    if [[ "$1" == "--all" ]]; then
        fetch_pr_heads "${fixtures[@]}" 2> /dev/null
    else
        fetch_pr_heads "${fixtures[@]}"
    fi

    for dir in "${fixtures[@]}"; do
        if [[ "$1" != "--all" ]] || is_tune_fixture "$(basename "${dir}")"; then
            verify_fixture "${dir}" || failed=$((failed + 1))
        elif verify_fixture "${dir}" > /dev/null 2>&1; then
            echo "ok a held-out fixture"
        else
            echo "FAIL a held-out fixture. Name it to see why."
            failed=$((failed + 1))
        fi
    done
    if [[ ${failed} -gt 0 ]]; then
        echo "${failed} fixture(s) failed" >&2
        exit 1
    fi
}

main "$@"
