#!/usr/bin/env bash
# pr-context.sh - Fetch PR data using gh CLI
#
# Usage:
#   pr-context.sh <pr-number-or-url>
#
# Arguments:
#   pr-number-or-url: Either a PR number (e.g., 123) or full PR URL
#
# Output (JSON):
#   {
#     "org": "posthog",
#     "repo": "posthog",
#     "number": 123,
#     "title": "Fix bug in authentication",
#     "body": "This PR fixes...",
#     "url": "https://github.com/PostHog/posthog/pull/123",
#     "author": "haacked",
#     "head_ref": "fix-auth",
#     "head_sha": "abc123def456...",
#     "base_ref": "main",
#     "state": "open",
#     "is_fork": false,
#     "diff": "diff content...",
#     "comments": {
#       "conversation": [...],  # PR discussion thread comments
#       "reviews": [...],       # Review summaries with state
#       "inline": [...]         # Line-level code review comments; each
#                                # thread's root comment is stamped with
#                                # "resolved"/"outdated" when that state was
#                                # fetched (replies are left as-is)
#     }
#   }

# Source error helpers
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/helpers/error-helpers.sh
source "${SCRIPT_DIR}/helpers/error-helpers.sh"

set -euo pipefail

# shellcheck source=lib/helpers/gh-wrapper.sh
source "${SCRIPT_DIR}/helpers/gh-wrapper.sh"

# shellcheck source=helpers/gh-review-helpers.sh
source "${SCRIPT_DIR}/helpers/gh-review-helpers.sh"

# Check if gh is installed
if ! command -v gh &> /dev/null; then
    error "gh CLI is not installed. Install it with: brew install gh"
    exit 1
fi

# Validate repo_spec format (owner/repo pattern)
# Returns 0 if valid, 1 if invalid
validate_repo_spec() {
    local repo_spec="$1"
    if [[ ! "${repo_spec}" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]]; then
        error "Invalid repo specification: ${repo_spec}"
        return 1
    fi
    return 0
}

# Validate PR number (numeric only)
# Returns 0 if valid, 1 if invalid
validate_pr_number() {
    local pr_number="$1"
    if [[ ! "${pr_number}" =~ ^[0-9]+$ ]]; then
        error "Invalid PR number: ${pr_number}"
        return 1
    fi
    return 0
}

# Parse PR identifier (number or URL)
parse_pr_identifier() {
    local input="$1"

    # If it's a URL, extract the PR number
    if [[ ${input} =~ github\.com/([^/]+)/([^/]+)/pull/([0-9]+) ]]; then
        local org="${BASH_REMATCH[1]}"
        local repo="${BASH_REMATCH[2]}"
        local number="${BASH_REMATCH[3]}"

        # Normalize to lowercase for case-insensitive comparison
        org=$(echo "${org}" | tr '[:upper:]' '[:lower:]')
        repo=$(echo "${repo}" | tr '[:upper:]' '[:lower:]')

        echo "${org}|${repo}|${number}"
    elif [[ ${input} =~ ^[0-9]+$ ]]; then
        # Just a number, use current repo
        echo "|${input}"
    else
        error "Invalid PR identifier: ${input}"
        echo "Expected: PR number (e.g., 123) or PR URL (e.g., https://github.com/org/repo/pull/123)" >&2
        exit 1
    fi
}

# Fetch PR metadata
fetch_pr_metadata() {
    local pr_number="$1"
    local repo_spec="${2:-}"

    # Use array to prevent command injection
    local gh_cmd=(gh pr view "${pr_number}")
    if [[ -n "${repo_spec}" ]]; then
        gh_cmd+=(--repo "${repo_spec}")
    fi

    "${gh_cmd[@]}" --json number,title,body,url,author,headRefName,headRefOid,baseRefName,state,isCrossRepository
}

# Print the OID of the base commit of the PR at URL $1. gh pr view has a
# baseRefOid field only from gh 2.63.0. An older gh rejects the whole --json
# call. The REST field works on every gh version. gh api sends a request to
# github.com unless --hostname names another host, so the host, owner, and repo
# come from the PR's URL.
fetch_pr_base_oid() {
    if [[ ! "$1" =~ ^https?://([^/]+)/([^/]+)/([^/]+)/pull/([0-9]+)$ ]]; then
        echo "the PR URL ${1} names no host, owner, repo, and PR number" >&2
        return 1
    fi
    gh api --hostname "${BASH_REMATCH[1]}" \
        "repos/${BASH_REMATCH[2]}/${BASH_REMATCH[3]}/pulls/${BASH_REMATCH[4]}" --jq '.base.sha'
}

# Fetch PR diff
fetch_pr_diff() {
    local pr_number="$1"
    local repo_spec="${2:-}"

    # Use array to prevent command injection
    local gh_cmd=(gh pr diff "${pr_number}")
    if [[ -n "${repo_spec}" ]]; then
        gh_cmd+=(--repo "${repo_spec}")
    fi

    "${gh_cmd[@]}"
}

# GitHub refuses `gh pr diff` with HTTP 406 for a PR that changes more than
# 300 files. Its message matches this extended regex.
TOO_MANY_FILES_ERROR="HTTP 406: .*exceeded the maximum number of files"
# GitHub also refuses `gh pr diff` for a diff over this many lines. The git
# fallback refuses the same diffs, so both paths review the same PRs.
MAX_PR_DIFF_LINES=20000

# Succeeds when the repo at $1 has every commit named in the later arguments.
# The check runs in the isolated repo, which has no remote. In a partial clone,
# a missing commit then fails the check instead of starting a lazy fetch.
# That fetch would record its filter in the clone's config.
has_commits() {
    local clone="$1" oid
    shift
    for oid in "$@"; do
        git_isolated "${clone}" cat-file -e "${oid}^{commit}" 2> /dev/null || return 1
    done
}

# Fetches into the repo at $1 the commits, trees, and blobs that the PR's diff
# reads and that the repo lacks. Succeeds when the repo can then give the diff
# as GitHub computes it: the repo has full history, holds both commits after
# fetching each one it lacks from origin, finds a merge base for them, and
# holds every tree and blob the diff reads after fetching each one it lacks
# from its promisor remotes. Otherwise warns with the reason.
#
# The fetch writes only objects, because the repo can be a checkout that
# another process is working in. --refmap= stops git from updating the
# remote-tracking branch that origin's configured refspec maps the base to.
# The commit check after the fetch is what proves the repo holds this PR: in a
# clone of another repo, pull/<n>/head is some other PR, and its commits do
# not match the OIDs from the PR metadata.
# Args: $1 = repo path, $2 = PR number, $3 = head OID, $4 = base OID,
#       $5 = base branch name
fetch_pr_objects() {
    local clone="$1" pr_number="$2" head_oid="$3" base_oid="$4" base_ref="$5"

    # A shallow boundary can hide the real merge base while git still finds an
    # older one, and the diff then holds changes that are not the PR's.
    # Stderr stays out of the answer, because GIT_TRACE writes to it when the
    # command succeeds.
    local shallow
    if ! shallow=$(git -C "${clone}" rev-parse --is-shallow-repository 2> /dev/null); then
        warning "git cannot open ${clone}: $(git -C "${clone}" rev-parse --is-shallow-repository 2>&1 > /dev/null)"
        return 1
    fi
    if [[ "${shallow}" != "false" ]]; then
        warning "${clone} is a shallow clone, so git cannot find the PR's merge base in it"
        return 1
    fi

    # A fetch from a promisor remote that has no filter in config either fails
    # in a partial clone or, when git adds the filter itself, records it in
    # the clone's config. Each -c gives one promisor remote a filter for a
    # single command, so neither happens.
    local promisor
    local -a git_in_clone=(git -C "${clone}")
    while IFS= read -r promisor; do
        git_in_clone+=(-c "remote.${promisor}.partialclonefilter=blob:none")
    done < <(
        git -C "${clone}" config --type=bool --get-regexp '^remote\..*\.promisor$' 2> /dev/null \
            | sed -n 's/^remote\.\(.*\)\.promisor true$/\1/p' || true
        git -C "${clone}" config extensions.partialclone 2> /dev/null
    )

    local -a missing_refs=()
    has_commits "${clone}" "${head_oid}" || missing_refs+=("refs/pull/${pr_number}/head")
    has_commits "${clone}" "${base_oid}" || missing_refs+=("refs/heads/${base_ref}")
    if [[ ${#missing_refs[@]} -gt 0 ]]; then
        local fetch_err
        if ! fetch_err=$("${git_in_clone[@]}" fetch --quiet --no-tags --no-write-fetch-head \
            --no-recurse-submodules --refmap= origin "${missing_refs[@]}" 2>&1); then
            warning "git could not fetch the PR from origin in ${clone}: ${fetch_err}"
            return 1
        fi
        if ! has_commits "${clone}" "${head_oid}" "${base_oid}"; then
            warning "The PR's commits ${base_oid} and ${head_oid} are not in ${clone} after fetching from origin"
            return 1
        fi
    fi

    local merge_base
    if ! merge_base=$(git_isolated "${clone}" merge-base "${base_oid}" "${head_oid}" 2> /dev/null); then
        warning "git found no merge base of ${base_oid} and ${head_oid} in ${clone}"
        return 1
    fi

    # A partial clone lacks trees or blobs, and the isolated repo has no remote
    # to fetch them from. The diff-tree in the clone makes git fetch them from
    # the clone's promisor remotes: all trees of a commit in one fetch, and
    # all changed blobs in one fetch. That fetch writes no ref or FETCH_HEAD.
    # The script discards the diff-tree's patch. The second missing_pr_blobs
    # call decides whether the clone now holds every tree and blob.
    # GIT_NO_REPLACE_OBJECTS keeps a replace ref from naming other trees.
    local missing
    if ! missing=$(missing_pr_blobs "${clone}" "${merge_base}" "${head_oid}" 2> /dev/null) || [[ -n "${missing}" ]]; then
        GIT_NO_REPLACE_OBJECTS=1 "${git_in_clone[@]}" diff-tree -r -p --no-renames \
            "${merge_base}" "${head_oid}" > /dev/null 2>&1 || true
        if ! missing=$(missing_pr_blobs "${clone}" "${merge_base}" "${head_oid}" 2> /dev/null); then
            warning "git could not list the PR's changed files in ${clone}, and could not fetch the trees it lacks"
            return 1
        fi
        if [[ -n "${missing}" ]]; then
            warning "git could not fetch the PR's files in ${clone}"
            return 1
        fi
    fi
}

# Print the OID of each blob that the diff of commits $2 and $3 reads and that
# the repo at $1 lacks. Fails when the repo lacks a tree of either commit. A
# gitlink names a submodule commit, which the diff prints without reading, so
# it is never listed.
missing_pr_blobs() {
    git_isolated "$1" diff-tree -r --no-renames "$2" "$3" \
        | awk '$1 != ":160000" && $3 !~ /^0+$/ { print $3 } $2 != "160000" && $4 !~ /^0+$/ { print $4 }' \
        | git_isolated "$1" cat-file --batch-check | awk '$2 == "missing" { print $1 }'
}

# Run git with the remaining arguments in an empty temporary repo that reads
# the objects of the repo at $1 through its alternates file. That repo has no
# config, attributes, grafts, replace refs, or shallow file, and env -i drops
# the user's config files and GIT_* variables. Git's defaults then apply, as
# they do in GitHub's diff. The commits' recorded parents give the merge base.
# Git takes the current directory as the work tree of GIT_DIR and reads
# its .gitattributes, so git runs in the empty repo. The alternates file also
# lists the directories in GIT_ALTERNATE_OBJECT_DIRECTORIES, which env -i
# drops. The function body runs in a subshell, so its traps do not replace
# main's EXIT trap. The signal traps exit, so the EXIT trap removes the repo.
git_isolated() (
    clone="$1"
    shift
    objects=$(cd "${clone}" && cd "$(git rev-parse --git-path objects)" && pwd -P) || exit 1
    # macOS mktemp ignores TMPDIR without a template.
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/pr-context.XXXXXX") || exit 1
    trap 'rm -rf "${tmp}"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -p "${tmp}/objects/info" "${tmp}/refs"
    printf 'ref: refs/heads/none\n' > "${tmp}/HEAD"
    {
        printf '%s\n' "${objects}"
        if [[ -n "${GIT_ALTERNATE_OBJECT_DIRECTORIES:-}" ]]; then
            tr ':' '\n' <<< "${GIT_ALTERNATE_OBJECT_DIRECTORIES}"
        fi
    } > "${tmp}/objects/info/alternates"
    env -i PATH="${PATH}" HOME="${tmp}" GIT_DIR="${tmp}" GIT_CONFIG_NOSYSTEM=1 \
        GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 git -C "${tmp}" "$@"
)

# Print the diff of base...head in the repo at $1, the same merge-base diff
# GitHub serves. Warns and fails when git cannot build it. The prefix, context,
# and submodule flags repeat git's defaults, which GitHub's diff uses.
# Args: $1 = repo path, $2 = base OID, $3 = head OID
git_pr_diff() {
    local clone="$1" base_oid="$2" head_oid="$3"

    if ! git_isolated "${clone}" diff --no-color --src-prefix=a/ --dst-prefix=b/ -U3 \
        --submodule=short "${base_oid}...${head_oid}"; then
        warning "git could not build the diff in ${clone}"
        return 1
    fi
}

# Build the PR diff with git, for when GitHub refuses to serve it. Tries the
# clone that repos.conf maps to owner/repo, then the repo of the current
# directory, and prints the diff from the first where fetch_pr_objects and
# git_pr_diff both succeed.
# Args: $1 = PR number, $2 = owner/repo, $3 = head OID, $4 = base OID,
#       $5 = base branch name
# Output: the unified diff of base...head
build_pr_diff_with_git() {
    local pr_number="$1" repo_spec="$2" head_oid="$3" base_oid="$4" base_ref="$5"
    local oid_pattern='^[0-9a-f]{40}$'
    local refused="GitHub refuses the diff for #${pr_number} because it changes more than 300 files"

    if [[ ! "${head_oid}" =~ ${oid_pattern} || ! "${base_oid}" =~ ${oid_pattern} ]]; then
        error "Cannot build the diff for #${pr_number} with git: the PR metadata has no valid head and base commits"
        return 1
    fi

    # shellcheck source=helpers/repos-config.sh
    source "${SCRIPT_DIR}/helpers/repos-config.sh"
    local mapped current
    mapped=$(resolve_local_clone "${repo_spec%%/*}" "${repo_spec#*/}")
    # --show-toplevel fails in a bare repo, which has no worktree.
    current=$(git rev-parse --show-toplevel 2> /dev/null || git rev-parse --absolute-git-dir 2> /dev/null || true)
    if [[ "${current}" == "${mapped}" ]]; then
        current=""
    fi

    local candidate diff lines
    for candidate in "${mapped}" "${current}"; do
        [[ -n "${candidate}" ]] || continue
        fetch_pr_objects "${candidate}" "${pr_number}" "${head_oid}" "${base_oid}" "${base_ref}" || continue
        warning "${refused}. Building it with git in ${candidate}."
        if diff=$(git_pr_diff "${candidate}" "${base_oid}" "${head_oid}"); then
            lines=$(grep -c '' <<< "${diff}")
            if ((lines > MAX_PR_DIFF_LINES)); then
                error "Cannot review #${pr_number}: its diff has ${lines} lines, and GitHub refuses a PR diff over ${MAX_PR_DIFF_LINES} lines"
                return 1
            fi
            printf '%s\n' "${diff}"
            return 0
        fi
    done

    error "${refused}, and git could not build it locally. Run the review from a full clone of ${repo_spec}, or map ${repo_spec} to one in repos.conf, and rerun it if the PR was just pushed to."
    return 1
}

# Fetch PR conversation comments (main discussion thread)
# Uses paginated API to handle PRs with many comments.
fetch_conversation_comments() {
    local pr_number="$1"
    local repo_spec="$2"

    # Validate inputs before interpolating into URL
    validate_pr_number "${pr_number}" || return 1
    validate_repo_spec "${repo_spec}" || return 1

    gh api --paginate "repos/${repo_spec}/issues/${pr_number}/comments" \
        | jq -s 'add | [.[] | {id, author: .user.login, body, created_at, url: .html_url}]'
}

# Fetch inline review comments (line-level code feedback)
# Uses paginated API to handle PRs with many review comments.
#
# Omits `diff_hunk`: nothing in the skill reads it back (every reviewer
# already has the full diff), and on a busy PR it dominates the payload —
# 76% of comments.json on a measured 163-comment PR.
fetch_inline_comments() {
    local pr_number="$1"
    local repo_spec="$2"

    # Validate inputs before interpolating into URL
    validate_pr_number "${pr_number}" || return 1
    validate_repo_spec "${repo_spec}" || return 1

    gh api --paginate "repos/${repo_spec}/pulls/${pr_number}/comments" \
        | jq -s 'add | [.[] | {id, author: .user.login, body, path, line, side, created_at, in_reply_to_id, url: .html_url}]'
}

# Fetch each review-comment thread's resolution state, keyed by the thread's
# root comment id (as a string, for use as a JSON object key). The REST
# comments endpoint fetch_inline_comments uses has no notion of thread state;
# only the GraphQL reviewThreads connection does.
#
# Non-fatal by convention with the rest of this file: callers should fall
# back to an empty object on failure rather than treat this as fatal, since
# every comment then just renders as an open thread, same as before this
# existed.
fetch_review_thread_state() {
    local pr_number="$1"
    local repo_spec="$2"

    validate_pr_number "${pr_number}" || return 1
    validate_repo_spec "${repo_spec}" || return 1

    local owner="${repo_spec%%/*}"
    local repo_name="${repo_spec##*/}"

    local nodes
    nodes=$(fetch_review_threads "${owner}" "${repo_name}" "${pr_number}") || return 1

    echo "${nodes}" | jq '
        [ .[] | select(.commentId != null)
          | { (.commentId | tostring): {resolved: .isResolved, outdated: .isOutdated} }
        ] | add // {}
    '
}

# Stamp each thread's root comment (in_reply_to_id == null) with its
# resolution state; replies are left untouched, since format-existing-comments.sh
# only ever reads the state off the root once it has grouped a thread. A root
# missing from state_json (state_json is "{}" on fetch failure) defaults to
# open: resolved=false, outdated=false.
merge_thread_state() {
    local inline_json="$1" state_json="$2"

    jq --argjson state "${state_json}" '
        map(
            if .in_reply_to_id == null then
                (.id | tostring) as $tk
                | . + ($state[$tk] // {resolved: false, outdated: false})
            else
                .
            end
        )
    ' <<< "${inline_json}"
}

# Fetch review summaries (approval/changes requested with body text)
fetch_reviews() {
    local pr_number="$1"
    local repo_spec="${2:-}"

    local gh_cmd=(gh pr view "${pr_number}" --json reviews)
    if [[ -n "${repo_spec}" ]]; then
        gh_cmd+=(--repo "${repo_spec}")
    fi

    "${gh_cmd[@]}" | jq '.reviews | [.[] | {id, author: .author.login, state, body, submitted_at: .submittedAt}]'
}

# Extract issue references from PR body and fetch their details.
# Looks for patterns like "Fixes #123", "Closes #456", "Resolves #789".
# Non-fatal: silently skips issues that fail to fetch.
# Args: $1 = PR body text, $2 = repo_spec (owner/repo)
# Output: JSON array of issue objects
fetch_linked_issues() {
    local body="$1"
    local repo_spec="$2"

    if [[ -z "${body}" ]] || [[ -z "${repo_spec}" ]]; then
        echo "[]"
        return
    fi

    # Extract issue numbers using grep (case-insensitive match for fix/close/resolve variants)
    local issue_numbers
    issue_numbers=$(echo "${body}" | grep -ioE '(fix(es|ed)?|close[sd]?|resolve[sd]?)\s+#[0-9]+' \
        | grep -oE '#[0-9]+' \
        | tr -d '#' \
        | sort -u \
        | head -5) || true

    if [[ -z "${issue_numbers}" ]]; then
        echo "[]"
        return
    fi

    validate_repo_spec "${repo_spec}" || {
        echo "[]"
        return
    }

    local issues="[]"
    while IFS= read -r issue_num; do
        [[ -z "${issue_num}" ]] && continue

        # Validate issue number is numeric
        if [[ ! "${issue_num}" =~ ^[0-9]+$ ]]; then
            continue
        fi

        local issue_data
        issue_data=$(gh issue view "${issue_num}" --repo "${repo_spec}" \
            --json number,title,body,labels,state 2> /dev/null) || continue

        # Truncate body to 2000 chars to control token usage
        issue_data=$(echo "${issue_data}" | jq '.body = (.body // "" | if length > 2000 then .[:2000] + "…" else . end)')

        issues=$(echo "${issues}" | jq --argjson issue "${issue_data}" '. + [$issue]')
    done <<< "${issue_numbers}"

    echo "${issues}"
}

# Main logic
main() {
    if [[ $# -eq 0 ]]; then
        echo "Usage: pr-context.sh <pr-number-or-url>" >&2
        exit 1
    fi

    local input="$1"
    local parsed
    parsed=$(parse_pr_identifier "${input}")

    local org="" repo="" pr_number=""
    if [[ ${parsed} == "|"* ]]; then
        # Just a number, use current repo
        pr_number="${parsed#|}"
    else
        org="${parsed%%|*}"
        local rest="${parsed#*|}"
        repo="${rest%%|*}"
        pr_number="${rest#*|}"
    fi

    # Build repo spec for gh if needed
    local repo_spec=""
    if [[ -n "${repo}" ]]; then
        repo_spec="${org}/${repo}"
    fi

    # gh prints hints on stderr even when a command succeeds. Stderr goes to a
    # file so that only stdout is parsed. gh's text reaches the error message
    # only when the command fails.
    local gh_stderr
    gh_stderr=$(mktemp "${TMPDIR:-/tmp}/pr-context.XXXXXX")
    # shellcheck disable=SC2064  # expand gh_stderr now, while it is in scope
    trap "rm -f '${gh_stderr}'" EXIT

    local metadata
    if ! metadata=$(fetch_pr_metadata "${pr_number}" "${repo_spec}" 2> "${gh_stderr}"); then
        error "Failed to fetch PR metadata for #${pr_number}: $(< "${gh_stderr}")"
        exit 1
    fi

    # Extract fields from metadata JSON
    local title
    title=$(echo "${metadata}" | jq -r '.title')
    local body
    body=$(echo "${metadata}" | jq -r '.body // ""')
    local url
    url=$(echo "${metadata}" | jq -r '.url')
    local author
    author=$(echo "${metadata}" | jq -r '.author.login')
    local head_ref
    head_ref=$(echo "${metadata}" | jq -r '.headRefName')
    local base_ref
    base_ref=$(echo "${metadata}" | jq -r '.baseRefName')
    local state
    state=$(echo "${metadata}" | jq -r '.state')
    local is_fork
    is_fork=$(echo "${metadata}" | jq -r '.isCrossRepository // false')
    local head_sha
    head_sha=$(echo "${metadata}" | jq -r '.headRefOid // ""')

    # Extract org/repo from URL if not already set
    if [[ -z "${org}" ]]; then
        if [[ ${url} =~ github\.com/([^/]+)/([^/]+)/pull/ ]]; then
            org="${BASH_REMATCH[1]}"
            repo="${BASH_REMATCH[2]}"
        fi
    fi

    # Normalize org/repo to lowercase regardless of how they were set
    if [[ -n "${org}" ]]; then
        org=$(echo "${org}" | tr '[:upper:]' '[:lower:]')
    fi
    if [[ -n "${repo}" ]]; then
        repo=$(echo "${repo}" | tr '[:upper:]' '[:lower:]')
    fi

    # Rebuild repo_spec now that we have org/repo
    if [[ -z "${repo_spec}" && -n "${org}" && -n "${repo}" ]]; then
        repo_spec="${org}/${repo}"
    fi

    local diff
    if ! diff=$(fetch_pr_diff "${pr_number}" "${repo_spec}" 2> "${gh_stderr}"); then
        if ! grep -qE "${TOO_MANY_FILES_ERROR}" "${gh_stderr}"; then
            error "Failed to fetch PR diff for #${pr_number}: $(< "${gh_stderr}")"
            exit 1
        fi
        local base_sha
        if ! base_sha=$(fetch_pr_base_oid "${url}" 2> "${gh_stderr}"); then
            error "Failed to fetch the base commit of PR #${pr_number}: $(< "${gh_stderr}")"
            exit 1
        fi
        diff=$(build_pr_diff_with_git "${pr_number}" "${repo_spec}" "${head_sha}" "${base_sha}" "${base_ref}") || exit 1
    fi

    # Extract and fetch linked issues from PR body
    local linked_issues="[]"
    linked_issues=$(fetch_linked_issues "${body}" "${repo_spec}")

    # Fetch all comment types (conversation, inline, reviews) with pagination
    local conversation_comments="[]"
    local inline_comments="[]"
    local reviews="[]"

    if [[ -n "${repo_spec}" ]]; then
        if ! conversation_comments=$(fetch_conversation_comments "${pr_number}" "${repo_spec}"); then
            # Non-fatal: log warning but continue
            warning "Failed to fetch conversation comments"
            conversation_comments="[]"
        fi

        if ! inline_comments=$(fetch_inline_comments "${pr_number}" "${repo_spec}"); then
            # Non-fatal: log warning but continue
            warning "Failed to fetch inline comments"
            inline_comments="[]"
        fi

        if [[ "$(echo "${inline_comments}" | jq 'length')" -gt 0 ]]; then
            local thread_state="{}"
            if ! thread_state=$(fetch_review_thread_state "${pr_number}" "${repo_spec}"); then
                # Non-fatal: every comment renders as an open thread instead
                warning "Failed to fetch review thread resolution state"
                thread_state="{}"
            fi
            inline_comments=$(merge_thread_state "${inline_comments}" "${thread_state}")
        fi
    fi

    if ! reviews=$(fetch_reviews "${pr_number}" "${repo_spec}"); then
        # Non-fatal: log warning but continue
        warning "Failed to fetch reviews"
        reviews="[]"
    fi

    # Escape special characters for JSON
    diff=$(echo "${diff}" | jq -Rs .)
    body=$(echo "${body}" | jq -Rs . | jq -r .)

    # Output combined JSON
    cat << EOF
{
    "org": "${org}",
    "repo": "${repo}",
    "number": ${pr_number},
    "title": $(echo "${title}" | jq -Rs .),
    "body": $(echo "${body}" | jq -Rs .),
    "url": "${url}",
    "author": "${author}",
    "head_ref": "${head_ref}",
    "head_sha": "${head_sha}",
    "base_ref": "${base_ref}",
    "state": "${state}",
    "is_fork": ${is_fork},
    "diff": ${diff},
    "linked_issues": ${linked_issues},
    "comments": {
        "conversation": ${conversation_comments},
        "reviews": ${reviews},
        "inline": ${inline_comments}
    }
}
EOF
}

# Main execution (only run if script is executed directly, not sourced)
if [[ "${BASH_SOURCE[0]:-}" = "${0}" ]]; then
    main "$@"
fi
