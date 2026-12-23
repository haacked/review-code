#!/usr/bin/env bats
# Tests for pr-context.sh

bats_require_minimum_version 1.5.0

setup() {
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    export PROJECT_ROOT
}

# =============================================================================
# gh CLI validation tests
# =============================================================================

@test "pr-context.sh: checks for gh CLI" {
    # Only run if gh is not installed
    if ! command -v gh &> /dev/null; then
        run "$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh" 123
        [ "$status" -eq 1 ]
        [[ "$output" == *"gh CLI is not installed"* ]]
    else
        skip "gh CLI is installed"
    fi
}

# =============================================================================
# Usage validation tests
# =============================================================================

@test "pr-context.sh: requires PR identifier" {
    run "$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Usage"* ]]
}

# =============================================================================
# parse_pr_identifier tests
# =============================================================================

@test "pr-context.sh: parses PR number" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier '123'"
    [ "$status" -eq 0 ]
    [ "$output" = "|123" ]
}

@test "pr-context.sh: parses PR URL with org and repo" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'https://github.com/PostHog/posthog/pull/456'"
    [ "$status" -eq 0 ]
    [ "$output" = "posthog|posthog|456" ]
}

@test "pr-context.sh: normalizes org to lowercase" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'https://github.com/PostHog/posthog/pull/789'"
    [ "$status" -eq 0 ]
    [[ "$output" == "posthog"* ]]
}

@test "pr-context.sh: rejects invalid PR identifier" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'invalid'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid PR identifier"* ]]
}

@test "pr-context.sh: extracts number from various URL formats" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'https://github.com/owner/repo/pull/999'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"|999" ]]
}

# =============================================================================
# Command array safety tests
# =============================================================================

@test "pr-context.sh: fetch_pr_metadata uses array for command" {
    # Check that the function exists and doesn't execute unsafely
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_pr_metadata | grep -q 'gh_cmd=('"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: fetch_pr_diff uses array for command" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_pr_diff | grep -q 'gh_cmd=('"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: fetch_reviews uses array for command" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_reviews | grep -q 'gh_cmd=('"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: fetch_conversation_comments uses paginated API" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_conversation_comments | grep -q 'gh api --paginate'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: fetch_conversation_comments uses jq slurp for pagination" {
    # jq -s is required to combine multiple pages into a single array
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_conversation_comments | grep -q 'jq -s'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: fetch_inline_comments uses paginated API" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_inline_comments | grep -q 'gh api --paginate'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: fetch_inline_comments uses jq slurp for pagination" {
    # jq -s is required to combine multiple pages into a single array
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_inline_comments | grep -q 'jq -s'"
    [ "$status" -eq 0 ]
}

# =============================================================================
# URL extraction tests
# =============================================================================

@test "pr-context.sh: extracts org from GitHub URL" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'https://github.com/myorg/myrepo/pull/42'"
    [ "$status" -eq 0 ]
    [[ "$output" == "myorg|"* ]]
}

@test "pr-context.sh: extracts repo from GitHub URL" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'https://github.com/myorg/myrepo/pull/42'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"|myrepo|"* ]]
}

@test "pr-context.sh: extracts PR number from GitHub URL" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'https://github.com/myorg/myrepo/pull/42'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"|42" ]]
}

@test "pr-context.sh: normalizes repo to lowercase" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && parse_pr_identifier 'https://github.com/PostHog/PostHog/pull/789'"
    [ "$status" -eq 0 ]
    [ "$output" = "posthog|posthog|789" ]
}

# =============================================================================
# is_fork / isCrossRepository tests
# =============================================================================

@test "pr-context.sh: fetch_pr_metadata requests isCrossRepository field" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_pr_metadata | grep -q 'isCrossRepository'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: main outputs is_fork field in JSON" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f main | grep -q 'is_fork'"
    [ "$status" -eq 0 ]
}

# =============================================================================
# Input validation tests
# =============================================================================

@test "pr-context.sh: validate_repo_spec accepts valid owner/repo" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_repo_spec 'owner/repo'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: validate_repo_spec accepts owner with dots and dashes" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_repo_spec 'my-org.name/my_repo-name'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: validate_repo_spec rejects empty string" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_repo_spec ''"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid repo specification"* ]]
}

@test "pr-context.sh: validate_repo_spec rejects missing repo" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_repo_spec 'owner/'"
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: validate_repo_spec rejects path traversal attempt" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_repo_spec '../etc/passwd'"
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: validate_repo_spec rejects special characters" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_repo_spec 'owner/repo;rm -rf'"
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: validate_pr_number accepts numeric PR" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_pr_number '123'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: validate_pr_number accepts large PR number" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_pr_number '999999'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: validate_pr_number rejects empty string" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_pr_number ''"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid PR number"* ]]
}

@test "pr-context.sh: validate_pr_number rejects non-numeric" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_pr_number 'abc'"
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: validate_pr_number rejects mixed alphanumeric" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_pr_number '123abc'"
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: validate_pr_number rejects path traversal attempt" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && validate_pr_number '123/../456'"
    [ "$status" -eq 1 ]
}

# =============================================================================
# Fetch function input validation tests
# =============================================================================

@test "pr-context.sh: fetch_conversation_comments validates pr_number" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_conversation_comments 'invalid' 'owner/repo'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid PR number"* ]]
}

@test "pr-context.sh: fetch_conversation_comments validates repo_spec" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_conversation_comments '123' 'invalid'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid repo specification"* ]]
}

@test "pr-context.sh: fetch_inline_comments validates pr_number" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_inline_comments 'invalid' 'owner/repo'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid PR number"* ]]
}

@test "pr-context.sh: fetch_inline_comments validates repo_spec" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_inline_comments '123' 'invalid'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid repo specification"* ]]
}

# =============================================================================
# head_sha tests
# =============================================================================

@test "pr-context.sh: fetch_pr_metadata requests headRefOid field" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_pr_metadata | grep -q 'headRefOid'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: main outputs head_sha field in JSON" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f main | grep -q 'head_sha'"
    [ "$status" -eq 0 ]
}

# =============================================================================
# fetch_linked_issues tests
# =============================================================================

@test "pr-context.sh: fetch_linked_issues returns empty array for empty body" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_linked_issues '' 'owner/repo'"
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "pr-context.sh: fetch_linked_issues returns empty array for empty repo_spec" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_linked_issues 'Fixes #123' ''"
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "pr-context.sh: fetch_linked_issues returns empty array when body has no issue references" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { return 1; }
        fetch_linked_issues 'This is a normal PR body with no issue refs' 'owner/repo'
    "
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "pr-context.sh: fetch_linked_issues extracts Fixes pattern" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { echo '{\"number\": 123, \"title\": \"Bug fix\", \"body\": \"description\", \"labels\": [], \"state\": \"OPEN\"}'; }
        fetch_linked_issues 'Fixes #123' 'owner/repo'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.[0].number == 123'
}

@test "pr-context.sh: fetch_linked_issues extracts Closes pattern" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { echo '{\"number\": 456, \"title\": \"Feature request\", \"body\": \"details\", \"labels\": [], \"state\": \"OPEN\"}'; }
        fetch_linked_issues 'Closes #456' 'owner/repo'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.[0].number == 456'
}

@test "pr-context.sh: fetch_linked_issues extracts Resolves pattern" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { echo '{\"number\": 789, \"title\": \"Issue\", \"body\": \"info\", \"labels\": [], \"state\": \"OPEN\"}'; }
        fetch_linked_issues 'Resolves #789' 'owner/repo'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.[0].number == 789'
}

@test "pr-context.sh: fetch_linked_issues is case insensitive" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { echo '{\"number\": 123, \"title\": \"Bug\", \"body\": \"desc\", \"labels\": [], \"state\": \"OPEN\"}'; }
        fetch_linked_issues 'fixes #123' 'owner/repo'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.[0].number == 123'
}

@test "pr-context.sh: fetch_linked_issues deduplicates issue numbers" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { echo '{\"number\": 123, \"title\": \"Bug\", \"body\": \"desc\", \"labels\": [], \"state\": \"OPEN\"}'; }
        fetch_linked_issues 'Fixes #123 and also Closes #123' 'owner/repo'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e 'length == 1'
}

@test "pr-context.sh: fetch_linked_issues returns empty array for invalid repo_spec" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { return 1; }
        fetch_linked_issues 'Fixes #123' 'invalid;repo'
    "
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | tail -1)" = "[]" ]
}

# =============================================================================
# fetch_review_thread_state / merge_thread_state
# =============================================================================

@test "pr-context.sh: fetch_review_thread_state validates pr_number" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_review_thread_state 'invalid' 'owner/repo'"
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: fetch_review_thread_state validates repo_spec" {
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && fetch_review_thread_state '123' 'invalid'"
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: fetch_review_thread_state keys the result by root comment id" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() {
            echo '{\"data\":{\"repository\":{\"pullRequest\":{\"reviewThreads\":{
                \"nodes\":[
                    {\"isResolved\":true,\"isOutdated\":false,\"comments\":{\"nodes\":[{\"databaseId\":4}]}},
                    {\"isResolved\":false,\"isOutdated\":true,\"comments\":{\"nodes\":[{\"databaseId\":5}]}}
                ],
                \"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null}
            }}}}}'
        }
        fetch_review_thread_state 42 'owner/repo'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.["4"] == {resolved: true, outdated: false}'
    echo "$output" | jq -e '.["5"] == {resolved: false, outdated: true}'
}

@test "pr-context.sh: fetch_review_thread_state delegates the fetch to fetch_review_threads" {
    # The GraphQL query and its pagination now live in gh-review-helpers.sh
    # (see test-gh-review-helpers.bats), shared with resolve-review-threads.sh.
    run bash -c "source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh' && declare -f fetch_review_thread_state | grep -q 'fetch_review_threads'"
    [ "$status" -eq 0 ]
}

@test "pr-context.sh: fetch_review_thread_state merges multiple pages into one map" {
    # A real --paginate call streams one JSON document per page to stdout from
    # a single gh invocation; a bash stub can't drive gh's own re-request
    # loop, so this mock reproduces that output shape directly instead of
    # trying to simulate the loop.
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() {
            printf '%s\n' '{\"data\":{\"repository\":{\"pullRequest\":{\"reviewThreads\":{\"nodes\":[{\"isResolved\":true,\"isOutdated\":false,\"comments\":{\"nodes\":[{\"databaseId\":1}]}}],\"pageInfo\":{\"hasNextPage\":true,\"endCursor\":\"NEXT\"}}}}}}'
            printf '%s\n' '{\"data\":{\"repository\":{\"pullRequest\":{\"reviewThreads\":{\"nodes\":[{\"isResolved\":false,\"isOutdated\":false,\"comments\":{\"nodes\":[{\"databaseId\":2}]}}],\"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null}}}}}}'
        }
        fetch_review_thread_state 42 'owner/repo'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '(keys | length) == 2'
    echo "$output" | jq -e '.["1"].resolved == true'
    echo "$output" | jq -e '.["2"].resolved == false'
}

@test "pr-context.sh: fetch_review_thread_state fails non-zero on a GraphQL error" {
    # The real gh binary exits non-zero whenever a GraphQL response body
    # carries an errors array, even alongside a 200 response; this stub
    # matches that instead of relying on jq's incidental failure to iterate
    # a missing .data field.
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() { echo '{\"errors\":[{\"message\":\"boom\"}]}' >&2; return 1; }
        fetch_review_thread_state 42 'owner/repo'
    "
    [ "$status" -eq 1 ]
}

@test "pr-context.sh: merge_thread_state stamps a root comment from state" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        merge_thread_state '[{\"id\":1,\"in_reply_to_id\":null}]' '{\"1\":{\"resolved\":true,\"outdated\":false}}'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.[0].resolved == true and .[0].outdated == false'
}

@test "pr-context.sh: merge_thread_state leaves a reply untouched" {
    # format-existing-comments.sh only ever reads resolved/outdated off a
    # thread's root after grouping, so stamping a reply too would be state
    # nothing reads, carried into the session file for no reason.
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        merge_thread_state '[{\"id\":1,\"in_reply_to_id\":null},{\"id\":2,\"in_reply_to_id\":1}]' '{\"1\":{\"resolved\":true,\"outdated\":false}}'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.[1] == {id: 2, in_reply_to_id: 1}'
}

@test "pr-context.sh: merge_thread_state defaults to open when state is unavailable" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        merge_thread_state '[{\"id\":1,\"in_reply_to_id\":null}]' '{}'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.[0].resolved == false and .[0].outdated == false'
}

@test "pr-context.sh: main merges thread state into inline comments" {
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() {
            args=\"\$*\"
            if [[ \"\$args\" == *'graphql'* ]]; then
                echo '{\"data\":{\"repository\":{\"pullRequest\":{\"reviewThreads\":{
                    \"nodes\":[{\"isResolved\":true,\"isOutdated\":false,\"comments\":{\"nodes\":[{\"databaseId\":7}]}}],
                    \"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null}
                }}}}}'
            elif [[ \"\$args\" == *'--json reviews'* ]]; then
                echo '{\"reviews\":[]}'
            elif [[ \"\$args\" == *'pulls/9/comments'* ]]; then
                echo '[{\"id\":7,\"user\":{\"login\":\"eve\"},\"body\":\"note\",\"path\":\"f.py\",\"line\":1,\"side\":\"RIGHT\",\"diff_hunk\":\"\",\"created_at\":\"now\",\"in_reply_to_id\":null,\"html_url\":\"u\"}]'
            elif [[ \"\$args\" == *'pr view 9'* ]]; then
                echo '{\"number\":9,\"title\":\"t\",\"body\":\"b\",\"url\":\"https://github.com/owner/repo/pull/9\",\"author\":{\"login\":\"a\"},\"headRefName\":\"h\",\"headRefOid\":\"sha\",\"baseRefName\":\"main\",\"state\":\"OPEN\",\"isCrossRepository\":false}'
            elif [[ \"\$args\" == *'pr diff 9'* ]]; then
                echo 'diff --git a/f.py b/f.py'
            elif [[ \"\$args\" == *'issues/9/comments'* ]]; then
                echo '[]'
            else
                echo '[]'
            fi
        }
        main 'https://github.com/owner/repo/pull/9'
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.comments.inline[0].resolved == true'
}

@test "pr-context.sh: main degrades to open threads when the GraphQL fetch fails" {
    # The non-fatal contract this file documents in three places (the
    # fetch_review_thread_state header, the warning branch in main, and
    # merge_thread_state's header): a failed thread-state fetch must not
    # fail the whole PR context fetch, just leave every thread open.
    run bash -c "
        source '$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh'
        gh() {
            args=\"\$*\"
            if [[ \"\$args\" == *'graphql'* ]]; then
                echo 'gh: Could not resolve to a Repository' >&2
                return 1
            elif [[ \"\$args\" == *'--json reviews'* ]]; then
                echo '{\"reviews\":[]}'
            elif [[ \"\$args\" == *'pulls/9/comments'* ]]; then
                echo '[{\"id\":7,\"user\":{\"login\":\"eve\"},\"body\":\"note\",\"path\":\"f.py\",\"line\":1,\"side\":\"RIGHT\",\"diff_hunk\":\"\",\"created_at\":\"now\",\"in_reply_to_id\":null,\"html_url\":\"u\"}]'
            elif [[ \"\$args\" == *'pr view 9'* ]]; then
                echo '{\"number\":9,\"title\":\"t\",\"body\":\"b\",\"url\":\"https://github.com/owner/repo/pull/9\",\"author\":{\"login\":\"a\"},\"headRefName\":\"h\",\"headRefOid\":\"sha\",\"baseRefName\":\"main\",\"state\":\"OPEN\",\"isCrossRepository\":false}'
            elif [[ \"\$args\" == *'pr diff 9'* ]]; then
                echo 'diff --git a/f.py b/f.py'
            elif [[ \"\$args\" == *'issues/9/comments'* ]]; then
                echo '[]'
            else
                echo '[]'
            fi
        }
        main 'https://github.com/owner/repo/pull/9' 2>/dev/null
    "
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.comments.inline[0].resolved == false and .comments.inline[0].outdated == false'
}

# =============================================================================
# gh writes to stderr while succeeding
# =============================================================================

# Put a gh executable on PATH that answers every call main makes for PR 9.
# GH_STUB_HEAD_OID overrides the head commit in the metadata.
# GH_STUB_BASE_OID overrides the base commit that the REST pull request call
# prints. GH_STUB_PR_URL overrides the PR's URL in the metadata. The REST call
# answers only when it names the host, owner, and repo of that URL, and
# otherwise fails as GitHub does for a repo it does not have. The metadata call rejects a --json field it does not list, as gh
# before 2.63.0 rejects baseRefOid. When GH_STUB_HINT is set, every call that
# succeeds also prints gh 2.105.0's polling hint on stderr.
# GH_STUB_FAIL_SITES lists the calls that print GH_STUB_FAIL_TEXT on stderr and
# exit 1 instead. The base call prints GH_STUB_BASE_FAIL_TEXT when it is set.
# Sites: metadata, diff, base, reviews, conversation, inline, threads, other.
install_pr_context_gh_stub() {
    GH_STUB_HINT_FILE="$PROJECT_ROOT/tests/fixtures/gh-hint.txt"
    export GH_STUB_HINT_FILE
    local bin_dir="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin_dir"
    cat > "$bin_dir/gh" << 'STUB_EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
    *graphql*) site=threads ;;
    *"--json reviews"*) site=reviews ;;
    *"pr view 9"*) site=metadata ;;
    *"pr diff 9"*) site=diff ;;
    *"pulls/9 --jq .base.sha"*) site=base ;;
    *"issues/9/comments"*) site=conversation ;;
    *"pulls/9/comments"*) site=inline ;;
    *) site=other ;;
esac

if [[ " ${GH_STUB_FAIL_SITES:-} " == *" ${site} "* ]]; then
    if [[ "$site" == base && -n "${GH_STUB_BASE_FAIL_TEXT:-}" ]]; then
        echo "${GH_STUB_BASE_FAIL_TEXT}" >&2
        exit 1
    fi
    echo "${GH_STUB_FAIL_TEXT:-gh failed}" >&2
    exit 1
fi

case "$site" in
    metadata)
        # Like gh, print only the fields that --json names. Exit 1 when it
        # names a field that is not in this object.
        jq -nc \
            --arg fields "${args##*--json }" \
            --arg head "${GH_STUB_HEAD_OID:-0123456789abcdef0123456789abcdef01234567}" \
            --arg url "${GH_STUB_PR_URL:-https://github.com/owner/repo/pull/9}" \
            '{"number":9,"title":"Add widget","body":"Adds a widget.","url":$url,"author":{"login":"alice"},"headRefName":"widget","headRefOid":$head,"baseRefName":"main","state":"OPEN","isCrossRepository":false}
            | ($fields | split(",")) as $names
            | ($names - keys) as $unknown
            | if $unknown == []
              then with_entries(select(.key as $key | $names | index($key)))
              else "Unknown JSON field: \"\($unknown[0])\"\n" | halt_error(1)
              end'
        ;;
    diff)
        printf '%s\n' 'diff --git a/f.py b/f.py' '--- a/f.py' '+++ b/f.py' '@@ -1 +1 @@' '-old' '+new'
        ;;
    base)
        pr_url="${GH_STUB_PR_URL:-https://github.com/owner/repo/pull/9}"
        pr_path="${pr_url#https://}"
        host="${pr_path%%/*}"
        pr_path="${pr_path#*/}"
        if [[ "$args" != "api --hostname ${host} repos/${pr_path%/pull/*}/pulls/9 --jq .base.sha" ]]; then
            echo "gh: Not Found (HTTP 404)" >&2
            exit 1
        fi
        printf '%s\n' "${GH_STUB_BASE_OID:-89abcdef0123456789abcdef0123456789abcdef}"
        ;;
    reviews)
        echo '{"reviews":[]}'
        ;;
    *)
        echo '[]'
        ;;
esac

if [[ -n "${GH_STUB_HINT:-}" ]]; then
    cat "${GH_STUB_HINT_FILE}" >&2
fi
STUB_EOF
    chmod +x "$bin_dir/gh"
    PATH="$bin_dir:$PATH"
    export PATH
}

# main passes .title and .body through `echo | jq -Rs`, which adds a trailing
# newline, so the assertions below compare them with that newline trimmed.
PR_CONTEXT_STUB_DIFF=$'diff --git a/f.py b/f.py\n--- a/f.py\n+++ b/f.py\n@@ -1 +1 @@\n-old\n+new\n'

@test "pr-context.sh: main prints clean JSON when gh prints a hint on stderr for every call" {
    install_pr_context_gh_stub
    export GH_STUB_HINT=1

    run_pr_context

    [ "$status" -eq 0 ]
    echo "$output" | jq -e --arg diff "$PR_CONTEXT_STUB_DIFF" '
        .number == 9
        and (.title | rtrimstr("\n")) == "Add widget"
        and (.body | rtrimstr("\n")) == "Adds a widget."
        and .author == "alice"
        and .head_ref == "widget"
        and .head_sha == "0123456789abcdef0123456789abcdef01234567"
        and .base_ref == "main"
        and .state == "OPEN"
        and .is_fork == false
        and .diff == $diff
        and .comments == {conversation: [], reviews: [], inline: []}
    '
}

@test "pr-context.sh: main keeps the hint out of the JSON when the PR is given by number" {
    # A bare number fetches metadata and the diff without --repo. main then
    # takes owner/repo from the metadata URL for the later fetches.
    install_pr_context_gh_stub
    export GH_STUB_HINT=1

    run --separate-stderr "$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh" 9

    [ "$status" -eq 0 ]
    echo "$output" | jq -e --arg diff "$PR_CONTEXT_STUB_DIFF" '(.title | rtrimstr("\n")) == "Add widget" and .diff == $diff and .org == "owner" and .repo == "repo"'
}

@test "pr-context.sh: main reports gh's error text when the metadata fetch fails" {
    install_pr_context_gh_stub
    export GH_STUB_FAIL_SITES="metadata"
    export GH_STUB_FAIL_TEXT="GraphQL: Could not resolve to a PullRequest with the number of 9. (repository.pullRequest)"

    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Failed to fetch PR metadata for #9"* ]]
    [[ "$stderr" == *"Could not resolve to a PullRequest with the number of 9"* ]]
}

@test "pr-context.sh: main reports gh's error text when the diff fetch fails" {
    install_pr_context_gh_stub
    export GH_STUB_FAIL_SITES="diff"
    export GH_STUB_FAIL_TEXT="HTTP 406: Sorry, the diff exceeded the maximum number of lines (20000)"

    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Failed to fetch PR diff for #9"* ]]
    [[ "$stderr" == *"the diff exceeded the maximum number of lines"* ]]
}

# =============================================================================
# GitHub refuses the diff of a PR that changes more than 300 files
# =============================================================================

PR_CONTEXT_TOO_MANY_FILES="Could not find pull request diff: HTTP 406: Sorry, the diff exceeded the maximum number of files (300). Consider using 'List pull requests files' API or locally cloning the repository instead. (https://api.github.com/repos/owner/repo/pulls/9)
PullRequest.diff too_large"

# Build a bare "remote" whose main branch moves on after the PR branches off,
# with the PR head at refs/pull/9/head, and clone it to $BATS_TEST_TMPDIR/clone
# with any extra `git clone` flags passed as arguments. The clone has only main,
# so the fallback has to fetch the PR head. Sets PR_BASE_OID, PR_HEAD_OID, and
# PR_BRANCH_POINT_OID.
#
# The change to f.txt gives a different patch under each of fewer context
# lines, the histogram algorithm, and diff.suppressBlankEmpty. The name of the
# added café.txt is quoted unless core.quotePath is false. The two inexact
# renames show as deletions and additions when diff.renameLimit is 1.
make_pr_remote_and_clone() {
    local remote="$BATS_TEST_TMPDIR/remote.git" work="$BATS_TEST_TMPDIR/work"
    git init --quiet --bare --initial-branch=main "$remote"
    git init --quiet --initial-branch=main "$work"
    git -C "$work" config user.email test@example.com
    git -C "$work" config user.name Test
    git -C "$work" config commit.gpgsign false
    printf 'one\n' > "$work/a.txt"
    printf 'base\n' > "$work/b.txt"
    printf 'moved\n' > "$work/d.txt"
    printf '%s\n' alpha '' 'start {' '    one' '}' '' 'start {' '    two' '}' '' omega > "$work/f.txt"
    printf '%s\n' g1 g2 g3 g4 g5 > "$work/g.txt"
    printf '%s\n' h1 h2 h3 h4 h5 > "$work/h.txt"
    git -C "$work" add . && git -C "$work" commit --quiet -m base
    PR_BRANCH_POINT_OID=$(git -C "$work" rev-parse HEAD)

    git -C "$work" checkout --quiet -b widget
    printf 'two\n' > "$work/a.txt"
    printf 'new\n' > "$work/c.txt"
    printf 'new\n' > "$work/$(printf 'caf\303\251.txt')"
    printf '%s\n' alpha '' 'start {' '    two' '}' '' 'start {' '    three' '}' '' 'start {' '    one' '}' '' omega > "$work/f.txt"
    git -C "$work" mv d.txt e.txt
    git -C "$work" mv g.txt g2.txt
    git -C "$work" mv h.txt h2.txt
    printf 'g6\n' >> "$work/g2.txt"
    printf 'h6\n' >> "$work/h2.txt"
    git -C "$work" add . && git -C "$work" commit --quiet -m widget
    PR_HEAD_OID=$(git -C "$work" rev-parse HEAD)

    git -C "$work" checkout --quiet main
    printf 'moved on\n' > "$work/b.txt"
    git -C "$work" commit --quiet -am "main moves on"
    PR_BASE_OID=$(git -C "$work" rev-parse HEAD)

    git -C "$work" push --quiet "$remote" main "widget:refs/pull/9/head"
    git clone --quiet "$@" "file://$remote" "$BATS_TEST_TMPDIR/clone"
    ! git -C "$BATS_TEST_TMPDIR/clone" cat-file -e "${PR_HEAD_OID}^{commit}"
}

# Clone the remote from make_pr_remote_and_clone as a partial clone with no
# checkout. The remote serves filtered fetches and fetches of any commit.
# Args: $1 = the filter, $2 = the clone's directory, $3 = the name of the
#       clone's remote, which defaults to origin.
make_partial_clone() {
    local remote="$BATS_TEST_TMPDIR/remote.git"
    git -C "$remote" config uploadpack.allowFilter true
    git -C "$remote" config uploadpack.allowAnySHA1InWant true
    git clone --quiet --filter="$1" --no-checkout ${3:+--origin "$3"} "file://$remote" "$2"
}

# Add a commit to the PR from make_pr_remote_and_clone that adds big.txt, sized
# so that the PR's diff has exactly $1 lines. Moves refs/pull/9/head and
# PR_HEAD_OID to that commit. Call it before stub_diff_too_many_files, which
# reads PR_HEAD_OID.
grow_pr_diff_to_lines() {
    local work="$BATS_TEST_TMPDIR/work" lines
    lines=$(($(expected_pr_diff | wc -l)))
    git -C "$work" checkout --quiet widget
    # A new file's diff has six header lines and one line per line of the file.
    seq 1 $(($1 - lines - 6)) > "$work/big.txt"
    git -C "$work" add big.txt && git -C "$work" commit --quiet -m big
    PR_HEAD_OID=$(git -C "$work" rev-parse HEAD)
    git -C "$work" checkout --quiet main
    git -C "$work" push --quiet --force "$BATS_TEST_TMPDIR/remote.git" "widget:refs/pull/9/head"
    [ "$(($(expected_pr_diff | wc -l)))" -eq "$1" ]
}

# Map owner/repo to the clone at $1 in the fallback's repos.conf.
map_repos_conf() {
    mkdir -p "$REVIEW_CODE_CONFIG_DIR" && printf 'owner/repo %s\n' "$1" > "$REVIEW_CODE_CONFIG_DIR/repos.conf"
}

# Install the gh stub so that `gh pr diff` refuses the PR as too large. The
# metadata names the commits that make_pr_remote_and_clone set.
stub_diff_too_many_files() {
    install_pr_context_gh_stub
    export GH_STUB_FAIL_SITES="diff"
    export GH_STUB_FAIL_TEXT="$PR_CONTEXT_TOO_MANY_FILES"
    export GH_STUB_HEAD_OID="${PR_HEAD_OID:-}" GH_STUB_BASE_OID="${PR_BASE_OID:-}"
    # Keeps the fallback from reading the host's repos.conf.
    export REVIEW_CODE_CONFIG_DIR="$BATS_TEST_TMPDIR/config"
}

# The base...head diff that GitHub serves for the PR from make_pr_remote_and_clone.
# Git reads no global or system config here, and work has no config or
# attributes of its own that change a diff.
expected_pr_diff() {
    env -i PATH="$PATH" HOME="$BATS_TEST_TMPDIR/no-home" GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1 \
        git -C "$BATS_TEST_TMPDIR/work" diff --no-color "$PR_BRANCH_POINT_OID" "$PR_HEAD_OID"
}

run_pr_context() {
    run --separate-stderr "$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh" 'https://github.com/owner/repo/pull/9'
}

# Run the fallback from the directory $1 and assert that it prints the diff
# GitHub serves for the PR, that it leaves the refs of the repo at $1
# unchanged and writes no FETCH_HEAD there, and that it removes every temp
# file and repo it creates.
assert_fallback_diff_matches_github() {
    cd "$1"
    local refs_before
    refs_before=$(git for-each-ref)
    export TMPDIR="$BATS_TEST_TMPDIR/script-tmp"
    mkdir -p "$TMPDIR"
    run_pr_context

    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$TMPDIR")" ]
    [ "$(git for-each-ref)" = "$refs_before" ]
    [ ! -e "$(git rev-parse --git-path FETCH_HEAD)" ]
    echo "$output" | jq -e --arg diff "$(expected_pr_diff)"$'\n' '.diff == $diff'
}

# Move the remote's main past the clone's copy, so the clone lacks the PR's base
# commit. Call it before stub_diff_too_many_files, which reads PR_BASE_OID.
advance_remote_main() {
    local work="$BATS_TEST_TMPDIR/work"
    printf 'moved on again\n' > "$work/b.txt"
    git -C "$work" commit --quiet -am "main moves on again"
    PR_BASE_OID=$(git -C "$work" rev-parse HEAD)
    git -C "$work" push --quiet "$BATS_TEST_TMPDIR/remote.git" main
    ! git -C "$BATS_TEST_TMPDIR/clone" cat-file -e "${PR_BASE_OID}^{commit}"
}

@test "pr-context.sh: main builds the diff with git when GitHub refuses a PR over 300 files" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    # origin/main lags the remote. The clone still holds the base commit, so
    # the fallback fetches only the PR head.
    git -C "$BATS_TEST_TMPDIR/clone" update-ref refs/remotes/origin/main "$PR_BRANCH_POINT_OID"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
    [[ "$stderr" == *"changes more than 300 files"* ]]
    echo "$output" | jq -e '.head_sha != ""'
    local expected
    expected=$(expected_pr_diff)
    [[ "$expected" == *"@@ -1 +1 @@"* ]]
    [[ "$expected" == *"diff --git a/a.txt b/a.txt"* ]]
    [[ "$expected" == *"diff --git a/c.txt b/c.txt"* ]]
    [[ "$expected" == *"rename from d.txt"* ]]
    [[ "$expected" == *'caf\303\251.txt'* ]]
    [[ "$expected" == *"@@ -1,11 +1,15 @@"* ]]
    [[ "$expected" != *"b.txt"* ]]
}

@test "pr-context.sh: the git fallback skips the fetch when the clone has both commits" {
    make_pr_remote_and_clone
    stub_diff_too_many_files

    # work has both commits and no origin remote, so a fetch would fail.
    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
}

@test "pr-context.sh: the git fallback uses the clone that repos.conf maps outside a clone" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    map_repos_conf "$BATS_TEST_TMPDIR/clone"
    mkdir "$BATS_TEST_TMPDIR/not-a-repo"
    cd "$BATS_TEST_TMPDIR/not-a-repo"
    export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"

    run_pr_context

    [ "$status" -eq 0 ]
    echo "$output" | jq -e --arg diff "$(expected_pr_diff)"$'\n' '.diff == $diff'
}

@test "pr-context.sh: the git fallback fails outside a clone" {
    stub_diff_too_many_files
    mkdir "$BATS_TEST_TMPDIR/not-a-repo"
    cd "$BATS_TEST_TMPDIR/not-a-repo"
    export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"

    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"changes more than 300 files"* ]]
    [[ "$stderr" == *"Run the review from a full clone of owner/repo"* ]]
}

@test "pr-context.sh: the git fallback reports gh's error when the base commit lookup fails" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GH_STUB_FAIL_SITES="diff base" GH_STUB_BASE_FAIL_TEXT="gh: API rate limit exceeded (HTTP 403)"

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Failed to fetch the base commit of PR #9: gh: API rate limit exceeded (HTTP 403)"* ]]
}

@test "pr-context.sh: the git fallback fails when the PR URL names no host, owner, and repo" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GH_STUB_PR_URL="https://github.com/owner/repo/pulls/9"

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Failed to fetch the base commit of PR #9: the PR URL https://github.com/owner/repo/pulls/9 names no host"* ]]
}

@test "pr-context.sh: the git fallback looks up the base commit on the PR's own GitHub host" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GH_STUB_PR_URL="https://ghe.example.com/owner/repo/pull/9"

    cd "$BATS_TEST_TMPDIR/clone"
    run --separate-stderr "$PROJECT_ROOT/skills/review-code/scripts/pr-context.sh" 9

    [ "$status" -eq 0 ]
    echo "$output" | jq -e --arg diff "$(expected_pr_diff)"$'\n' '.diff == $diff'
}

@test "pr-context.sh: the git fallback builds a diff of exactly 20,000 lines" {
    make_pr_remote_and_clone
    grow_pr_diff_to_lines 20000
    stub_diff_too_many_files

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

@test "pr-context.sh: the git fallback refuses a diff over 20,000 lines" {
    make_pr_remote_and_clone
    grow_pr_diff_to_lines 20001
    stub_diff_too_many_files

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"its diff has 20001 lines, and GitHub refuses a PR diff over 20000 lines"* ]]
    [ "$output" = "" ]
}

@test "pr-context.sh: the git fallback refuses a head commit that is not a 40-hex OID" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GH_STUB_HEAD_OID="not-an-oid"

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"the PR metadata has no valid head and base commits"* ]]
}

@test "pr-context.sh: the git fallback refuses a base commit that is not a 40-hex OID" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GH_STUB_BASE_OID="${PR_BASE_OID:0:39}"

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"the PR metadata has no valid head and base commits"* ]]
}

@test "pr-context.sh: the git fallback fails when the clone holds a different PR head" {
    # In a clone of another repo, pull/9/head is some other PR. The commits
    # from the metadata are then missing even though the fetch succeeds.
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GH_STUB_HEAD_OID="1111111111111111111111111111111111111111"

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"1111111111111111111111111111111111111111 are not in"* ]]
    [[ "$output" == "" ]]
}

@test "pr-context.sh: the git fallback fails when origin has no head for the PR" {
    make_pr_remote_and_clone
    git --git-dir="$BATS_TEST_TMPDIR/remote.git" update-ref -d refs/pull/9/head
    stub_diff_too_many_files

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"git could not fetch the PR from origin"* ]]
}

@test "pr-context.sh: the git fallback refuses a shallow clone that has no merge base" {
    make_pr_remote_and_clone --depth=1
    stub_diff_too_many_files

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"is a shallow clone"* ]]
    [[ "$stderr" == *"Run the review from a full clone of owner/repo"* ]]
    [[ "$output" == "" ]]
}

@test "pr-context.sh: the git fallback refuses a shallow clone where git finds a merge base" {
    # The boundary is the branch point, so merge-base succeeds. Git cannot
    # tell whether a nearer merge base lies behind a boundary.
    make_pr_remote_and_clone
    stub_diff_too_many_files
    git -C "$BATS_TEST_TMPDIR/clone" rev-parse "$PR_BRANCH_POINT_OID" > "$BATS_TEST_TMPDIR/clone/.git/shallow"
    git -C "$BATS_TEST_TMPDIR/clone" merge-base "$PR_BASE_OID" "$PR_BRANCH_POINT_OID"

    cd "$BATS_TEST_TMPDIR/clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"is a shallow clone"* ]]
    [[ "$output" == "" ]]
}

@test "pr-context.sh: the git fallback fails in a full clone when the commits share no history" {
    make_pr_remote_and_clone
    local empty_tree
    empty_tree=$(git -C "$BATS_TEST_TMPDIR/work" hash-object -t tree /dev/null)
    PR_BASE_OID=$(git -C "$BATS_TEST_TMPDIR/work" commit-tree -m unrelated "$empty_tree")
    stub_diff_too_many_files

    cd "$BATS_TEST_TMPDIR/work"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"found no merge base"* ]]
    [[ "$output" == "" ]]
}

@test "pr-context.sh: the git fallback builds the diff in a full clone when git traces to stderr" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GIT_TRACE=1

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

# Each row gives the PR head the PR base as its parent in work, which moves
# the merge base from the branch point to the base.

@test "pr-context.sh: the git fallback ignores GIT_GRAFT_FILE" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    printf '%s %s\n' "$PR_HEAD_OID" "$PR_BASE_OID" > "$BATS_TEST_TMPDIR/grafts"
    export GIT_GRAFT_FILE="$BATS_TEST_TMPDIR/grafts"
    [ "$(git -C "$BATS_TEST_TMPDIR/work" merge-base "$PR_BASE_OID" "$PR_HEAD_OID")" = "$PR_BASE_OID" ]

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
}

@test "pr-context.sh: the git fallback ignores the clone's info/grafts" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    printf '%s %s\n' "$PR_HEAD_OID" "$PR_BASE_OID" > "$BATS_TEST_TMPDIR/work/.git/info/grafts"
    [ "$(git -C "$BATS_TEST_TMPDIR/work" merge-base "$PR_BASE_OID" "$PR_HEAD_OID")" = "$PR_BASE_OID" ]

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
}

@test "pr-context.sh: the git fallback ignores replace refs" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    git -C "$BATS_TEST_TMPDIR/work" replace --graft "$PR_HEAD_OID" "$PR_BASE_OID"
    [ "$(git -C "$BATS_TEST_TMPDIR/work" merge-base "$PR_BASE_OID" "$PR_HEAD_OID")" = "$PR_BASE_OID" ]

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
}

# -----------------------------------------------------------------------------
# Which clone the fallback uses
# -----------------------------------------------------------------------------

@test "pr-context.sh: the git fallback uses the current repo when the repos.conf clone cannot fetch the PR" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    git -C "$BATS_TEST_TMPDIR/clone" remote remove origin
    map_repos_conf "$BATS_TEST_TMPDIR/clone"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
    [[ "$stderr" == *"git could not fetch the PR from origin in $BATS_TEST_TMPDIR/clone"* ]]
}

@test "pr-context.sh: the git fallback reports git's error when it cannot open the repos.conf clone" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    git -C "$BATS_TEST_TMPDIR/clone" config core.repositoryformatversion 1
    git -C "$BATS_TEST_TMPDIR/clone" config extensions.bogus true
    map_repos_conf "$BATS_TEST_TMPDIR/clone"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
    [[ "$stderr" == *"git cannot open $BATS_TEST_TMPDIR/clone"* ]]
    [[ "$stderr" == *"bogus"* ]]
    [[ "$stderr" != *"is a shallow clone"* ]]
}

@test "pr-context.sh: the git fallback uses the current repo when the repos.conf clone is shallow" {
    make_pr_remote_and_clone --depth=1
    stub_diff_too_many_files
    map_repos_conf "$BATS_TEST_TMPDIR/clone"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
}

@test "pr-context.sh: the git fallback uses the current repo when the repos.conf clone cannot read the changed files" {
    # The clone is partial: it holds both commits and none of their files, and
    # it cannot fetch the files.
    make_pr_remote_and_clone
    stub_diff_too_many_files
    local clone="$BATS_TEST_TMPDIR/partial"
    make_partial_clone blob:none "$clone"
    git -C "$clone" fetch --quiet --no-write-fetch-head origin refs/pull/9/head
    git -C "$clone" remote set-url origin "file://$BATS_TEST_TMPDIR/gone.git"
    git -C "$clone" merge-base "$PR_BASE_OID" "$PR_HEAD_OID"
    map_repos_conf "$clone"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
    [[ "$stderr" == *"git could not fetch the PR's files in $clone"* ]]
}

@test "pr-context.sh: the git fallback uses the current repo when the diff command fails in the repos.conf clone" {
    # fetch.unpackLimit makes the fetch leave its objects loose. The cut blob
    # still gives its type and size, so the clone passes every check before
    # the diff.
    make_pr_remote_and_clone
    stub_diff_too_many_files
    local clone="$BATS_TEST_TMPDIR/clone" blob file
    git -C "$clone" -c fetch.unpackLimit=100 fetch --quiet --no-write-fetch-head origin refs/pull/9/head
    blob=$(git -C "$clone" rev-parse "$PR_HEAD_OID:c.txt")
    file="$clone/.git/objects/${blob:0:2}/${blob:2}"
    chmod u+w "$file"
    head -c "$(($(wc -c < "$file") - 4))" "$file" > "$file.cut" && mv "$file.cut" "$file"
    [ "$(git -C "$clone" cat-file -t "$blob")" = "blob" ]
    ! git -C "$clone" cat-file -p "$blob"
    map_repos_conf "$clone"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/work"
    [[ "$stderr" == *"git could not build the diff in $clone"* ]]
}

@test "pr-context.sh: the git fallback fails when the repos.conf clone cannot fetch the PR outside a clone" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    git -C "$BATS_TEST_TMPDIR/clone" remote remove origin
    map_repos_conf "$BATS_TEST_TMPDIR/clone"
    mkdir "$BATS_TEST_TMPDIR/not-a-repo"
    cd "$BATS_TEST_TMPDIR/not-a-repo"
    export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"

    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"git could not fetch the PR from origin in $BATS_TEST_TMPDIR/clone"* ]]
    [[ "$output" == "" ]]
}

@test "pr-context.sh: the git fallback builds the diff in a bare clone" {
    make_pr_remote_and_clone
    stub_diff_too_many_files

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/remote.git"
}

# -----------------------------------------------------------------------------
# Which refs the fallback fetches
# -----------------------------------------------------------------------------

@test "pr-context.sh: the git fallback fetches both commits when the clone lacks both" {
    make_pr_remote_and_clone
    advance_remote_main
    stub_diff_too_many_files

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

@test "pr-context.sh: the git fallback fetches only the head when origin has deleted the base branch" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    git --git-dir="$BATS_TEST_TMPDIR/remote.git" update-ref -d refs/heads/main

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

@test "pr-context.sh: the git fallback fetches only the base when origin has no head for the PR" {
    make_pr_remote_and_clone
    git -C "$BATS_TEST_TMPDIR/clone" fetch --quiet --no-write-fetch-head origin refs/pull/9/head
    advance_remote_main
    git --git-dir="$BATS_TEST_TMPDIR/remote.git" update-ref -d refs/pull/9/head
    stub_diff_too_many_files

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

# -----------------------------------------------------------------------------
# Which gh errors start the fallback
# -----------------------------------------------------------------------------

@test "pr-context.sh: main reports gh's error when a non-406 failure mentions the maximum number of files" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GH_STUB_FAIL_TEXT="HTTP 403: request exceeded the maximum number of files allowed by policy"

    cd "$BATS_TEST_TMPDIR/work"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Failed to fetch PR diff for #9"* ]]
    [[ "$stderr" == *"allowed by policy"* ]]
    [[ "$output" == "" ]]
}

# -----------------------------------------------------------------------------
# User git settings that change diff output. Each row sets one, and the
# fallback must still print GitHub's diff.
# -----------------------------------------------------------------------------

# Args: git config key and value to set in the clone.
fallback_diff_ignores_config() {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    git -C "$BATS_TEST_TMPDIR/clone" config "$1" "$2"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

@test "pr-context.sh: the git fallback diff ignores diff.noprefix" {
    fallback_diff_ignores_config diff.noprefix true
}

@test "pr-context.sh: the git fallback diff ignores diff.context" {
    fallback_diff_ignores_config diff.context 0
}

@test "pr-context.sh: the git fallback diff ignores diff.algorithm" {
    fallback_diff_ignores_config diff.algorithm histogram
}

@test "pr-context.sh: the git fallback diff ignores diff.renames" {
    fallback_diff_ignores_config diff.renames false
}

@test "pr-context.sh: the git fallback diff ignores diff.renameLimit" {
    fallback_diff_ignores_config diff.renameLimit 1
}

@test "pr-context.sh: the git fallback diff ignores diff.suppressBlankEmpty" {
    fallback_diff_ignores_config diff.suppressBlankEmpty true
}

@test "pr-context.sh: the git fallback diff ignores core.quotePath" {
    fallback_diff_ignores_config core.quotePath false
}

@test "pr-context.sh: the git fallback diff ignores core.bigFileThreshold" {
    fallback_diff_ignores_config core.bigFileThreshold 1
}

@test "pr-context.sh: the git fallback diff ignores core.attributesFile" {
    printf '* -diff\n' > "$BATS_TEST_TMPDIR/attributes"
    fallback_diff_ignores_config core.attributesFile "$BATS_TEST_TMPDIR/attributes"
}

@test "pr-context.sh: the git fallback diff ignores diff.orderFile" {
    printf 'f.txt\n' > "$BATS_TEST_TMPDIR/order"
    fallback_diff_ignores_config diff.orderFile "$BATS_TEST_TMPDIR/order"
}

@test "pr-context.sh: the git fallback diff ignores GIT_DIFF_OPTS" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export GIT_DIFF_OPTS=--unified=0

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

@test "pr-context.sh: the git fallback diff ignores core.abbrev" {
    fallback_diff_ignores_config core.abbrev 12
}

@test "pr-context.sh: the git fallback diff ignores the user's global config" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    printf '* -diff\n' > "$BATS_TEST_TMPDIR/attributes"
    printf 'f.txt\n' > "$BATS_TEST_TMPDIR/order"
    export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig"
    git config --global core.bigFileThreshold 1
    git config --global core.abbrev 12
    git config --global core.attributesFile "$BATS_TEST_TMPDIR/attributes"
    git config --global diff.orderFile "$BATS_TEST_TMPDIR/order"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

# -----------------------------------------------------------------------------
# Attribute rules, which GitHub's diff ignores. "* -diff" replaces every
# file's hunks with a "Binary files differ" line.
# -----------------------------------------------------------------------------

@test "pr-context.sh: the git fallback diff ignores a checked-out .gitattributes" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    printf '* -diff\n' > "$BATS_TEST_TMPDIR/clone/.gitattributes"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

@test "pr-context.sh: the git fallback diff ignores attr.tree" {
    make_pr_remote_and_clone
    local clone="$BATS_TEST_TMPDIR/clone" blob tree
    blob=$(printf '* -diff\n' | git -C "$clone" hash-object -w --stdin)
    tree=$(printf '100644 blob %s\t.gitattributes\n' "$blob" | git -C "$clone" mktree)
    stub_diff_too_many_files
    git -C "$clone" config attr.tree "$tree"

    assert_fallback_diff_matches_github "$clone"
}

# Args: the contents of the clone's info/attributes file. When
# git_config_in_clone is set, the clone sets that config key to true.
fallback_diff_ignores_info_attributes() {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    printf '%s\n' "$1" > "$BATS_TEST_TMPDIR/clone/.git/info/attributes"
    if [[ -n "${git_config_in_clone:-}" ]]; then
        git -C "$BATS_TEST_TMPDIR/clone" config "$git_config_in_clone" true
    fi

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

@test "pr-context.sh: the git fallback diff ignores info/attributes that unsets diff" {
    fallback_diff_ignores_info_attributes '*.txt -diff'
}

@test "pr-context.sh: the git fallback diff ignores info/attributes that sets binary" {
    fallback_diff_ignores_info_attributes 'f.txt binary'
}

@test "pr-context.sh: the git fallback diff ignores info/attributes that names a diff driver" {
    git_config_in_clone=diff.hidden.binary fallback_diff_ignores_info_attributes 'f.txt diff=hidden'
}

@test "pr-context.sh: the git fallback diff ignores info/attributes on a renamed file's old path" {
    fallback_diff_ignores_info_attributes 'g.txt -diff'
}

@test "pr-context.sh: the git fallback builds the diff when info/attributes sets only non-diff attributes" {
    fallback_diff_ignores_info_attributes $'*.txt eol=lf\n*.pbxproj merge=union\n* filter=annex'
}

@test "pr-context.sh: the git fallback builds the diff when info/attributes sets diff only on unchanged files" {
    fallback_diff_ignores_info_attributes 'b.txt -diff'
}

@test "pr-context.sh: the git fallback builds the diff in a clone whose info/attributes has only comments" {
    fallback_diff_ignores_info_attributes $'# no rules\n\n  # indented comment'
}

@test "pr-context.sh: the git fallback diff ignores the user's XDG attributes file" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg"
    mkdir -p "$XDG_CONFIG_HOME/git"
    printf '* -diff\n' > "$XDG_CONFIG_HOME/git/attributes"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

# Clone the PR's remote to $BATS_TEST_TMPDIR/partial as a partial clone that
# holds both PR commits, run the fallback there, and assert that it prints the
# diff and leaves the clone's config unchanged. When replace_head_in_clone is
# set, a replace ref in the clone gives the PR head the tree of the PR base.
# When head_absent_in_clone is set, the clone does not hold the PR head, so the
# fallback has to fetch it.
# promisor_config changes how the clone's config names its promisor remote:
#   no-filter    the remote has no partialclonefilter
#   extension    extensions.partialclone names the remote, which has no
#                promisor or partialclonefilter key
#   promisor-yes the remote has no partialclonefilter, and its promisor key
#                reads yes instead of true
#   two-remotes  the remote cannot be reached and has no partialclonefilter,
#                and neither has a second promisor remote that can be reached
#   extra-origin a plain remote named origin, which is not a promisor remote,
#                points at the same remote as the promisor remote
# Args: $1 = the clone's filter, $2 = the name of the clone's promisor remote
fallback_fetches_what_a_partial_clone_lacks() {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    local remote="$BATS_TEST_TMPDIR/remote.git" clone="$BATS_TEST_TMPDIR/partial"
    make_partial_clone "$1" "$clone" "$2"
    if [[ -z "${head_absent_in_clone:-}" ]]; then
        git -C "$clone" fetch --quiet --no-write-fetch-head "$2" refs/pull/9/head
    fi
    if [[ -n "${replace_head_in_clone:-}" ]]; then
        git -C "$clone" replace "$PR_HEAD_OID" "$PR_BASE_OID"
    fi
    case "${promisor_config:-}" in
        no-filter)
            git -C "$clone" config --unset "remote.$2.partialclonefilter"
            ;;
        promisor-yes)
            git -C "$clone" config --unset "remote.$2.partialclonefilter"
            git -C "$clone" config "remote.$2.promisor" yes
            ;;
        extension)
            git -C "$clone" config --unset "remote.$2.partialclonefilter"
            git -C "$clone" config --unset "remote.$2.promisor"
            git -C "$clone" config extensions.partialclone "$2"
            ;;
        two-remotes)
            git -C "$clone" config --unset "remote.$2.partialclonefilter"
            git -C "$clone" remote set-url "$2" "file://$BATS_TEST_TMPDIR/gone.git"
            git -C "$clone" remote add second "file://$remote"
            git -C "$clone" config remote.second.promisor true
            ;;
        extra-origin)
            git -C "$clone" remote add origin "file://$remote"
            ;;
    esac
    local config_before
    config_before=$(cat "$clone/.git/config")

    assert_fallback_diff_matches_github "$clone"
    [ "$(cat "$clone/.git/config")" = "$config_before" ]
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks from origin" {
    fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks from a promisor remote with another name" {
    fallback_fetches_what_a_partial_clone_lacks blob:none upstream
}

@test "pr-context.sh: the git fallback fetches the trees and files a tree:0 clone lacks from origin" {
    fallback_fetches_what_a_partial_clone_lacks tree:0 origin
}

@test "pr-context.sh: the git fallback fetches the trees and files a tree:0 clone lacks from a promisor remote with another name" {
    fallback_fetches_what_a_partial_clone_lacks tree:0 upstream
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks when a replace ref names another tree" {
    replace_head_in_clone=1 fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the trees and files a tree:0 clone lacks when a replace ref names another tree" {
    replace_head_in_clone=1 fallback_fetches_what_a_partial_clone_lacks tree:0 origin
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks when origin has no partialclonefilter" {
    promisor_config=no-filter fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks when a promisor remote with another name has no partialclonefilter" {
    promisor_config=no-filter fallback_fetches_what_a_partial_clone_lacks blob:none upstream
}

@test "pr-context.sh: the git fallback fetches the trees and files a tree:0 clone lacks when origin has no partialclonefilter" {
    promisor_config=no-filter fallback_fetches_what_a_partial_clone_lacks tree:0 origin
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks when extensions.partialclone names the promisor remote" {
    promisor_config=extension fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the PR head a blob:none clone lacks when origin has no partialclonefilter" {
    head_absent_in_clone=1 promisor_config=no-filter fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the PR head a tree:0 clone lacks when origin has no partialclonefilter" {
    head_absent_in_clone=1 promisor_config=no-filter fallback_fetches_what_a_partial_clone_lacks tree:0 origin
}

@test "pr-context.sh: the git fallback fetches the PR head a blob:none clone lacks when extensions.partialclone names the promisor remote" {
    head_absent_in_clone=1 promisor_config=extension fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks when origin's promisor key reads yes" {
    promisor_config=promisor-yes fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the changed files a blob:none clone lacks when two promisor remotes have no partialclonefilter" {
    promisor_config=two-remotes fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback fetches the PR and the changed files a partial clone lacks" {
    head_absent_in_clone=1 fallback_fetches_what_a_partial_clone_lacks blob:none origin
}

@test "pr-context.sh: the git fallback blob fetch leaves origin's config when the promisor remote is another" {
    head_absent_in_clone=1 promisor_config=extra-origin fallback_fetches_what_a_partial_clone_lacks blob:none upstream
}

@test "pr-context.sh: the git fallback refuses a treeless partial clone that cannot fetch the trees" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    local clone="$BATS_TEST_TMPDIR/treeless"
    make_partial_clone tree:0 "$clone"
    git -C "$clone" fetch --quiet --no-write-fetch-head origin refs/pull/9/head
    git -C "$clone" remote set-url origin "file://$BATS_TEST_TMPDIR/gone.git"

    cd "$clone"
    run_pr_context

    [ "$status" -eq 1 ]
    [[ "$stderr" == *"git could not list the PR's changed files"* ]]
    [[ "$output" == "" ]]
}

@test "pr-context.sh: the git fallback reads objects from GIT_ALTERNATE_OBJECT_DIRECTORIES" {
    make_pr_remote_and_clone
    stub_diff_too_many_files
    local store="$BATS_TEST_TMPDIR/store.git"
    git init --quiet --bare "$store"
    git -C "$BATS_TEST_TMPDIR/work" push --quiet "$store" "$PR_HEAD_OID:refs/heads/pr"
    export GIT_ALTERNATE_OBJECT_DIRECTORIES="$store/objects"

    assert_fallback_diff_matches_github "$BATS_TEST_TMPDIR/clone"
}

# Run the fallback in a blob:none clone on a PR that moves the gitlink at sub
# from one submodule commit to another and changes a file. The submodule
# commits exist in no repo here, as in a real superproject.
# Args: $1 = the OID of sub in the PR's base, $2 = its OID in the PR's head.
#       An empty argument means that the commit has no sub.
fallback_builds_submodule_pr_in_partial_clone() {
    make_pr_remote_and_clone
    local remote="$BATS_TEST_TMPDIR/remote.git" work="$BATS_TEST_TMPDIR/work" clone="$BATS_TEST_TMPDIR/partial"
    git -C "$work" checkout --quiet widget
    if [[ -n "$1" ]]; then
        git -C "$work" update-index --add --cacheinfo "160000,$1,sub"
        git -C "$work" commit --quiet -m "base with submodule"
        PR_BASE_OID=$(git -C "$work" rev-parse HEAD)
        PR_BRANCH_POINT_OID="$PR_BASE_OID"
        git -C "$work" push --quiet --force "$remote" "widget:refs/heads/main"
    fi
    if [[ -n "$2" ]]; then
        git -C "$work" update-index --add --cacheinfo "160000,$2,sub"
    else
        git -C "$work" update-index --force-remove sub
    fi
    printf 'three\n' > "$work/a.txt"
    git -C "$work" add a.txt
    git -C "$work" commit --quiet -m "change submodule"
    PR_HEAD_OID=$(git -C "$work" rev-parse HEAD)
    git -C "$work" push --quiet --force "$remote" "widget:refs/pull/9/head"
    stub_diff_too_many_files
    make_partial_clone blob:none "$clone"

    assert_fallback_diff_matches_github "$clone"
    [[ -z "$1" || "$output" == *"-Subproject commit $1"* ]]
    [[ -z "$2" || "$output" == *"+Subproject commit $2"* ]]
}

@test "pr-context.sh: the git fallback builds the diff of a PR that adds a submodule in a partial clone" {
    fallback_builds_submodule_pr_in_partial_clone "" 1111111111111111111111111111111111111111
}

@test "pr-context.sh: the git fallback builds the diff of a PR that bumps a submodule in a partial clone" {
    fallback_builds_submodule_pr_in_partial_clone 1111111111111111111111111111111111111111 2222222222222222222222222222222222222222
}

@test "pr-context.sh: the git fallback builds the diff of a PR that removes a submodule in a partial clone" {
    fallback_builds_submodule_pr_in_partial_clone 1111111111111111111111111111111111111111 ""
}
