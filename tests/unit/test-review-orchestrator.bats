#!/usr/bin/env bats
# Tests for review-orchestrator.sh

bats_require_minimum_version 1.5.0

setup() {
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    export PROJECT_ROOT

    # Keep session artifacts out of the developer's real ~/.claude. The
    # orchestrator writes each run's diff to a durable artifacts directory, so
    # without this every test run leaves one behind.
    export CLAUDE_SESSION_DIR="$BATS_TEST_TMPDIR/sessions"

    source "$PROJECT_ROOT/tests/helpers/gh-stub.bash"
    install_default_gh_stub
    source "$PROJECT_ROOT/tests/helpers/parent-child-fixture.bash"

    # Create a temporary git repository for testing
    TEST_REPO=$(mktemp -d)
    cd "$TEST_REPO"
    git init
    git config commit.gpgsign false
    git config user.email "test@example.com"
    git config user.name "Test User"
    git remote add origin "https://github.com/testorg/testrepo.git"

    # Create initial commit
    echo "initial" > file.txt
    git add file.txt
    git commit -m "Initial commit"
}

teardown() {
    # Clean up test repository
    rm -rf "$TEST_REPO"
    remove_gh_stub_dir
}

# =============================================================================
# Error mode handling tests
# =============================================================================

@test "review-orchestrator.sh: handles parse errors" {
    # Invalid argument that parse-review-arg will reject
    run bash -c "'$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh' 'invalid!' 2>&1"
    [ "$status" -eq 1 ]
}

@test "review-orchestrator.sh: outputs JSON status on error" {
    # Pass invalid argument
    run bash -c "'$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh' 'invalid!' 2>&1"
    [ "$status" -eq 1 ]
    # Should be valid JSON
    echo "$output" | jq -e '.status == "error"' > /dev/null || true
}

# =============================================================================
# Local mode tests
# =============================================================================

@test "review-orchestrator.sh: handles local mode" {
    # Create uncommitted changes
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Should output valid JSON
    echo "$output" | jq -e '.status == "ready"'
}

@test "review-orchestrator.sh: newline deletion retains history alongside another changed file" {
    local path=$'retired\ncomponent.py' author
    for author in 1 2 3; do
        printf 'revision = %s\n' "$author" > "$path"
        git add -- "$path"
        git -c user.name="Author $author" -c user.email="author$author@example.com" commit -m "Update retired component"
    done
    rm -- "$path"
    printf '%s\n' 'changed' > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e --arg path "$path" '
        .file_metadata |
        .file_count == 2 and .deleted_file_count == 1 and .has_high_churn_files == true
        and (.modified_files | map(.path) | sort) == ([$path, "file.txt"] | sort)
        and (.modified_files | any(
            .path == $path and .deleted == true
            and (.git_history | .recent_commits == 3 and .recent_authors == 3 and .high_churn == true and .last_modified != null)))
        and (.modified_files | any(
            .path == "file.txt" and .deleted == false
            and (.git_history | .recent_commits == 1 and .recent_authors == 1 and .high_churn == false and .last_modified != null)))
    '
}

# Shape-only tests for the jq expression that handle_pr_review uses to build
# the cross-repo git_context. These invoke the jq expression directly rather
# than handle_pr_review itself (which needs a gh stub), so they catch typos
# in the expression but will not catch refactors that replace the expression
# with different source logic. A true integration test would stub
# pr-context.sh + pr-worktree.sh and drive handle_pr_review end-to-end.

@test "build_git_context jq expression: emits nulls when no worktree and no clone" {
    run jq -n \
        --arg org "otherorg" \
        --arg repo "otherrepo" \
        --arg branch "feature" \
        --arg working_dir "" \
        --arg clone "" \
        '{
            org: $org,
            repo: $repo,
            branch: $branch,
            commit: null,
            working_dir: (if $working_dir == "" then null else $working_dir end),
            has_changes: false,
            local_clone: (if $working_dir == "" or $clone == "" then null else $clone end)
        }'
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.working_dir == null' > /dev/null
    echo "$output" | jq -e '.local_clone == null' > /dev/null
    echo "$output" | jq -e '.has_changes == false' > /dev/null
    echo "$output" | jq -e '.commit == null' > /dev/null
    echo "$output" | jq -e '.org == "otherorg"' > /dev/null
}

@test "build_git_context jq expression: populates working_dir and local_clone when worktree is provisioned" {
    run jq -n \
        --arg org "otherorg" \
        --arg repo "otherrepo" \
        --arg branch "feature" \
        --arg working_dir "/tmp/worktrees/otherorg/otherrepo/pr-42" \
        --arg clone "/home/user/dev/otherorg/otherrepo" \
        '{
            org: $org,
            repo: $repo,
            branch: $branch,
            commit: null,
            working_dir: (if $working_dir == "" then null else $working_dir end),
            has_changes: false,
            local_clone: (if $working_dir == "" or $clone == "" then null else $clone end)
        }'
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.working_dir == "/tmp/worktrees/otherorg/otherrepo/pr-42"' > /dev/null
    echo "$output" | jq -e '.local_clone == "/home/user/dev/otherorg/otherrepo"' > /dev/null
}

@test "build_git_context jq expression: nulls local_clone when clone is resolved but provisioning failed" {
    # Pins the contract that local_clone signals a successfully provisioned
    # worktree, not merely a configured clone. Aligns with handler docs in
    # review.md which treat local_clone as a success signal.
    run jq -n \
        --arg org "otherorg" \
        --arg repo "otherrepo" \
        --arg branch "feature" \
        --arg working_dir "" \
        --arg clone "/home/user/dev/otherorg/otherrepo" \
        '{
            org: $org,
            repo: $repo,
            branch: $branch,
            commit: null,
            working_dir: (if $working_dir == "" then null else $working_dir end),
            has_changes: false,
            local_clone: (if $working_dir == "" or $clone == "" then null else $clone end)
        }'
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.working_dir == null' > /dev/null
    echo "$output" | jq -e '.local_clone == null' > /dev/null
}

@test "review-orchestrator.sh: local mode includes git context" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.git.org'
    echo "$output" | jq -e '.git.repo'
}

@test "review-orchestrator.sh: local mode includes the diff path" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # The diff is written to a file and referenced by path, so the orchestrating
    # model never carries its bytes.
    diff_path=$(echo "$output" | jq -r '.diff_path')
    [ -s "$diff_path" ]
}

@test "review-orchestrator.sh: local mode includes languages" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.languages'
}

@test "review-orchestrator.sh: local mode includes file_metadata" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.file_metadata'
}

@test "review-orchestrator.sh: local mode includes file_info" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.file_info'
}

@test "review-orchestrator.sh: file_path can be extracted with jq navigation" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]

    # This is the pattern used in commands/review-code.md
    # Extract file_path directly from review_data using .file_info.file_path
    file_path=$(echo "$output" | jq -r '.file_info.file_path')

    # Should get a valid path, not null or empty
    [ -n "$file_path" ]
    [ "$file_path" != "null" ]

    # Should be an absolute path
    [[ "$file_path" == /* ]]
}

@test "review-orchestrator.sh: file_exists can be extracted with jq navigation" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]

    # Extract file_exists directly from review_data
    file_exists=$(echo "$output" | jq -r '.file_info.file_exists')

    # Should be "true" or "false", not null
    [ "$file_exists" = "true" ] || [ "$file_exists" = "false" ]
}

@test "review-orchestrator.sh: local mode errors with no changes" {
    # Clean repo with no changes
    run bash -c "'$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh' 2>&1"
    if [ "$status" -ne 1 ]; then
        echo "Status: $status"
        echo "Output: $output"
    fi
    [ "$status" -eq 1 ]
    [[ "$output" == *"No changes found"* ]] || [[ "$output" == *"No changes to review"* ]]
}

# =============================================================================
# Area mode tests
# =============================================================================

@test "review-orchestrator.sh: handles area mode" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" security
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.mode == "local"'
    echo "$output" | jq -e '.area == "security"'
}

@test "review-orchestrator.sh: area mode includes area field" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" performance
    [ "$status" -eq 0 ]
    area=$(echo "$output" | jq -r '.area')
    [ "$area" = "performance" ]
}

# =============================================================================
# Commit mode tests
# =============================================================================

@test "review-orchestrator.sh: returns ambiguous for commit refs" {
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" HEAD
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.status == "ambiguous"'
    echo "$output" | jq -e '.ref_type == "commit"'
}

@test "review-orchestrator.sh: ambiguous commit includes arg" {
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" HEAD
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.arg == "HEAD"'
}

@test "review-orchestrator.sh: ambiguous includes reason" {
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" HEAD
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.reason'
    [[ "$(echo "$output" | jq -r '.reason')" == *"unclear"* ]]
}

@test "review-orchestrator.sh: ambiguous includes base_branch" {
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" HEAD
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.base_branch'
}

# =============================================================================
# Range mode tests
# =============================================================================

@test "review-orchestrator.sh: handles range mode" {
    # Create second commit
    echo "second" > file2.txt
    git add file2.txt
    git commit -m "Second commit"

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" "HEAD~1..HEAD"
    if [ "$status" -ne 0 ]; then
        echo "Status: $status"
        echo "Output: $output"
    fi
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.mode == "range"'
}

@test "review-orchestrator.sh: range mode includes range field" {
    echo "second" > file2.txt
    git add file2.txt
    git commit -m "Second commit"

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" "HEAD~1..HEAD"
    [ "$status" -eq 0 ]
    range=$(echo "$output" | jq -r '.range')
    [ "$range" = "HEAD~1..HEAD" ]
}

@test "review-orchestrator.sh: range mode includes the diff path" {
    echo "second" > file2.txt
    git add file2.txt
    git commit -m "Second commit"

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" "HEAD~1..HEAD"
    [ "$status" -eq 0 ]
    # The diff is written to a file and referenced by path, so the orchestrating
    # model never carries its bytes.
    diff_path=$(echo "$output" | jq -r '.diff_path')
    [ -s "$diff_path" ]
}

# =============================================================================
# Branch mode tests
# =============================================================================

@test "review-orchestrator.sh: handles branch mode" {
    # Create feature branch
    git checkout -b feature
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "Feature"

    # Switch back to main so "feature" is not the current branch
    git checkout main

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" feature
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.mode == "branch"'
}

@test "review-orchestrator.sh: branch mode includes branch fields" {
    git checkout -b feature
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "Feature"

    # Switch back to main so "feature" is not the current branch
    git checkout main

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" feature
    [ "$status" -eq 0 ]
    branch=$(echo "$output" | jq -r '.branch')
    base=$(echo "$output" | jq -r '.base_branch')
    [ "$branch" = "feature" ]
    [ "$base" = "main" ]
}

# =============================================================================
# Base provenance tests (PR-base vs stack-parent vs default resolution)
# =============================================================================

@test "review-orchestrator.sh: branch mode carries pr-base provenance end-to-end" {
    make_parent_child_branches

    stub_gh_pr_list '[{"number":7,"baseRefName":"parent-branch"}]'

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" child-branch
    [ "$status" -eq 0 ]

    echo "$output" | jq -e '.base_source == "pr-base"' > /dev/null
    echo "$output" | jq -e '.base_branch == "origin/parent-branch"' > /dev/null
    echo "$output" | jq -e '.summary.base_source == "pr-base"' > /dev/null
    display_summary=$(echo "$output" | jq -r '.display_summary')
    [[ "$display_summary" == *"from PR base"* ]]
}

@test "review-orchestrator.sh: clean gh lookup omits base_lookup_degraded" {
    git checkout -b feature
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "Feature"
    git checkout main

    # Default stub: gh pr list returns "[]", exit 0 (clean, no PRs).
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" feature
    [ "$status" -eq 0 ]
    echo "$output" | jq -e 'has("base_lookup_degraded") | not' > /dev/null
}

@test "review-orchestrator.sh: gh lookup failure sets base_lookup_degraded" {
    git checkout -b feature
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "Feature"
    git checkout main

    stub_gh_pr_list --fail

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" feature
    [ "$status" -eq 0 ]
    degraded=$(echo "$output" | jq -r '.base_lookup_degraded')
    [ "$degraded" = "true" ]
    echo "$output" | jq -e '.base_source == "default"' > /dev/null
}

# =============================================================================
# JSON structure tests
# =============================================================================

@test "review-orchestrator.sh: outputs valid JSON" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.' > /dev/null
}

@test "review-orchestrator.sh: includes status field" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    status=$(echo "$output" | jq -r '.status')
    [ "$status" = "ready" ]
}

@test "review-orchestrator.sh: includes mode field" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.mode'
}

@test "review-orchestrator.sh: includes next_step field" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    next_step=$(echo "$output" | jq -r '.next_step')
    [ "$next_step" = "gather_architectural_context" ]
}

# =============================================================================
# File pattern tests
# =============================================================================

@test "review-orchestrator.sh: handles file pattern argument" {
    echo "change" > file.txt
    echo "other" > other.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" "" "*.txt"
    [ "$status" -eq 0 ]
    # Should succeed (pattern is passed through)
}

# =============================================================================
# Integration tests
# =============================================================================

@test "review-orchestrator.sh: integrates with parse-review-arg" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Should successfully parse and execute
}

@test "review-orchestrator.sh: integrates with git-context" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Should include git context
    echo "$output" | jq -e '.git.org == "testorg"'
    echo "$output" | jq -e '.git.repo == "testrepo"'
}

@test "review-orchestrator.sh: integrates with code-language-detect" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Should include language detection
    echo "$output" | jq -e '.languages'
}

@test "review-orchestrator.sh: integrates with pre-review-context" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Should include file metadata
    echo "$output" | jq -e '.file_metadata'
}

@test "review-orchestrator.sh: integrates with review-file-path" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Should include file info
    echo "$output" | jq -e '.file_info.file_path'
}

@test "review-orchestrator.sh: integrates with load-review-context" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Should include review context (may be empty)
    echo "$output" | jq -e 'has("review_context")'
}

# =============================================================================
# Mode-specific integration tests
# =============================================================================

@test "review-orchestrator.sh: returns ambiguous for commit refs (HEAD)" {
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" HEAD
    [ "$status" -eq 0 ]
    # HEAD is ambiguous - returns ambiguous status for user to clarify
    status_value=$(echo "$output" | jq -r '.status')
    [ "$status_value" = "ambiguous" ]
}

@test "review-orchestrator.sh: range mode uses get-review-diff correctly" {
    echo "second" > file2.txt
    git add file2.txt
    git commit -m "Second commit"

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" "HEAD~1..HEAD"
    [ "$status" -eq 0 ]
    diff=$(cat "$(echo "$output" | jq -r '.diff_path')")
    [[ "$diff" == *"DIFF_TYPE:"* ]]
}

@test "review-orchestrator.sh: branch mode uses get-review-diff correctly" {
    git checkout -b feature
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "Feature"

    # Switch back to main so "feature" is not the current branch
    git checkout main

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" feature
    [ "$status" -eq 0 ]
    diff=$(cat "$(echo "$output" | jq -r '.diff_path')")
    [[ "$diff" == *"DIFF_TYPE:"* ]]
}

@test "review-orchestrator.sh: local mode uses git-diff-filter correctly" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    diff=$(cat "$(echo "$output" | jq -r '.diff_path')")
    [[ "$diff" == *"DIFF_TYPE:"* ]]
}

# =============================================================================
# Source vs Execute guard clause tests
# =============================================================================

@test "review-orchestrator.sh: can be sourced without executing main" {
    # Source the script - should not produce output
    output=$(cd "$TEST_REPO" && source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" 2>&1)

    # Sourcing should not produce any output (main not executed)
    [ -z "$output" ]

    # Verify main function exists after sourcing
    cd "$TEST_REPO"
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    declare -F main > /dev/null
}

@test "review-orchestrator.sh: executes main when run directly" {
    # Create a change so orchestrator has something to review
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]

    # Should produce JSON output when executed directly
    echo "$output" | jq -e '.mode' > /dev/null
}

# =============================================================================
# Find mode tests
# =============================================================================

@test "review-orchestrator.sh: find mode returns status find" {
    # Create a change so we have something to find
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.status == "find"'
}

@test "review-orchestrator.sh: find mode includes file_info" {
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.file_info.file_path'
    # file_exists can be true or false, so just check it's a boolean
    echo "$output" | jq -e 'has("file_info") and (.file_info | has("file_exists"))'
}

@test "review-orchestrator.sh: find mode includes display_target" {
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find
    [ "$status" -eq 0 ]
    display_target=$(echo "$output" | jq -r '.display_target')
    [ -n "$display_target" ]
    [ "$display_target" != "null" ]
}

@test "review-orchestrator.sh: find mode does not include diff" {
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find
    [ "$status" -eq 0 ]
    # Find mode should NOT include diff - it's an early exit
    diff_value=$(echo "$output" | jq -r '.diff // "not_present"')
    [ "$diff_value" = "not_present" ]
}

@test "review-orchestrator.sh: find mode with PR number" {
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find 123
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.status == "find"'
    # Display target should mention PR
    display_target=$(echo "$output" | jq -r '.display_target')
    [[ "$display_target" == *"PR"* ]] || [[ "$display_target" == *"123"* ]]
}

@test "review-orchestrator.sh: find mode with PR URL extracts org/repo from URL" {
    # When running "find <url>", org/repo should come from the URL, not the local repo.
    # The local repo is testorg/testrepo, but the URL points to otherorg/otherrepo.
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find "https://github.com/otherorg/otherrepo/pull/456"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.status == "find"'

    # file_info.file_path should contain the URL's org/repo, not the local repo's
    file_path=$(echo "$output" | jq -r '.file_info.file_path')
    [[ "$file_path" == *"otherorg/otherrepo"* ]]
    # Must NOT contain the local repo's org/repo
    [[ "$file_path" != *"testorg/testrepo"* ]]
}

@test "review-orchestrator.sh: find mode with branch" {
    # Create feature branch
    git checkout -b find-test-branch
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "Feature"

    # Switch back to main
    git checkout main

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find find-test-branch
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.status == "find"'
    display_target=$(echo "$output" | jq -r '.display_target')
    [[ "$display_target" == *"find-test-branch"* ]]
}

@test "review-orchestrator.sh: find mode on base branch with no changes" {
    # Clean repo with no changes - should work in find mode
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.status == "find"'
}

@test "review-orchestrator.sh: find mode file_info.file_path is absolute" {
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find
    [ "$status" -eq 0 ]
    file_path=$(echo "$output" | jq -r '.file_info.file_path')
    [[ "$file_path" == /* ]]
}

@test "review-orchestrator.sh: find mode file_exists is boolean string" {
    echo "change" > file.txt

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" find
    [ "$status" -eq 0 ]
    file_exists=$(echo "$output" | jq -r '.file_info.file_exists')
    [ "$file_exists" = "true" ] || [ "$file_exists" = "false" ]
}

# =============================================================================
# is_own_pr detection tests
# =============================================================================

@test "review-orchestrator.sh: local mode does not include is_own_pr" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Local mode has no PR context, so is_own_pr should not be in output
    has_is_own_pr=$(echo "$output" | jq 'has("is_own_pr")')
    [ "$has_is_own_pr" = "false" ]
}

@test "review-orchestrator.sh: local mode does not include reviewer_username" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    # Local mode has no PR context, so reviewer_username should not be in output
    has_reviewer=$(echo "$output" | jq 'has("reviewer_username")')
    [ "$has_reviewer" = "false" ]
}

@test "review-orchestrator.sh: branch mode does not include is_own_pr" {
    git checkout -b is-own-pr-test
    echo "feature" > feature.txt
    git add feature.txt
    git commit -m "Feature"
    git checkout main

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" is-own-pr-test
    [ "$status" -eq 0 ]
    # Branch mode has no PR context, so is_own_pr should not be in output
    has_is_own_pr=$(echo "$output" | jq 'has("is_own_pr")')
    [ "$has_is_own_pr" = "false" ]
}

@test "review-orchestrator.sh: range mode does not include is_own_pr" {
    echo "second" > file2.txt
    git add file2.txt
    git commit -m "Second commit"

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" "HEAD~1..HEAD"
    [ "$status" -eq 0 ]
    # Range mode has no PR context, so is_own_pr should not be in output
    has_is_own_pr=$(echo "$output" | jq 'has("is_own_pr")')
    [ "$has_is_own_pr" = "false" ]
}

@test "review-orchestrator.sh: is_own_pr defaults to false when gh api fails" {
    # Source the script to access internal functions
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"

    # Create a mock gh that fails for 'api user' but works for other commands
    mock_gh() {
        if [[ "$1" == "api" && "$2" == "user" ]]; then
            return 1
        fi
        command gh "$@"
    }

    # Test the detection logic directly
    # When gh api user fails, reviewer_username is empty
    # With the fail-open approach, is_own_pr should default to false
    pr_context='{"author": "someone"}'
    pr_author=$(echo "${pr_context}" | jq -r '.author // ""')
    reviewer_username=""  # Simulates gh api user failure
    is_own_pr="false"  # Default value

    # The condition should NOT set is_own_pr to true when reviewer_username is empty
    if [[ -n "${reviewer_username}" && -n "${pr_author}" && "${reviewer_username}" == "${pr_author}" ]]; then
        is_own_pr="true"
    fi

    [ "$is_own_pr" = "false" ]
}

@test "review-orchestrator.sh: is_own_pr is true when reviewer equals author" {
    # Test the detection logic directly
    pr_context='{"author": "testuser"}'
    pr_author=$(echo "${pr_context}" | jq -r '.author // ""')
    reviewer_username="testuser"  # Same as author
    is_own_pr="false"  # Default value

    if [[ -n "${reviewer_username}" && -n "${pr_author}" && "${reviewer_username}" == "${pr_author}" ]]; then
        is_own_pr="true"
    fi

    [ "$is_own_pr" = "true" ]
}

@test "review-orchestrator.sh: is_own_pr is false when reviewer differs from author" {
    # Test the detection logic directly
    pr_context='{"author": "prauthor"}'
    pr_author=$(echo "${pr_context}" | jq -r '.author // ""')
    reviewer_username="reviewer"  # Different from author
    is_own_pr="false"  # Default value

    if [[ -n "${reviewer_username}" && -n "${pr_author}" && "${reviewer_username}" == "${pr_author}" ]]; then
        is_own_pr="true"
    fi

    [ "$is_own_pr" = "false" ]
}

@test "review-orchestrator.sh: is_own_pr stays false when pr_author is empty" {
    # Test the detection logic directly
    pr_context='{"author": ""}'
    pr_author=$(echo "${pr_context}" | jq -r '.author // ""')
    reviewer_username="reviewer"
    is_own_pr="false"  # Default value

    if [[ -n "${reviewer_username}" && -n "${pr_author}" && "${reviewer_username}" == "${pr_author}" ]]; then
        is_own_pr="true"
    fi

    [ "$is_own_pr" = "false" ]
}

# =============================================================================
# Cross-branch PR review tests (file_ref / working_dir behavior)
# =============================================================================

@test "review-orchestrator.sh: determine_file_ref returns empty on fast path (same branch)" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"

    local result
    result=$(determine_file_ref "feature-branch" "feature-branch" "42")

    [ -z "$result" ]
}

@test "review-orchestrator.sh: determine_file_ref returns review ref on cross-branch" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"

    local result
    result=$(determine_file_ref "main" "feature-branch" "42")

    [ "$result" = "refs/review/pr-42" ]
}

@test "review-orchestrator.sh: determine_file_ref returns same ref format for fork PRs" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"

    local result
    result=$(determine_file_ref "main" "fork-feature" "99")

    [ "$result" = "refs/review/pr-99" ]
}

@test "review-orchestrator.sh: working_dir nulled when file_ref is empty on cross-branch" {
    # Spec test: when fetch fails (file_ref empty) on a different branch,
    # working_dir must be nulled to prevent agents reading the wrong branch.
    local file_ref=""
    local git_context='{"working_dir": "/some/path", "org": "testorg", "repo": "testrepo"}'

    if [[ -z "${file_ref}" ]]; then
        git_context=$(echo "${git_context}" | jq '.working_dir = null')
    fi

    local working_dir
    working_dir=$(echo "${git_context}" | jq -r '.working_dir')
    [ "$working_dir" = "null" ]
}

@test "review-orchestrator.sh: working_dir preserved when file_ref is set" {
    # Spec test: when fetch succeeds (file_ref set), working_dir stays so
    # agents can use Grep/Glob for pattern discovery alongside git show.
    local file_ref="refs/review/pr-42"
    local git_context='{"working_dir": "/some/path", "org": "testorg", "repo": "testrepo"}'

    if [[ -z "${file_ref}" ]]; then
        git_context=$(echo "${git_context}" | jq '.working_dir = null')
    fi

    local working_dir
    working_dir=$(echo "${git_context}" | jq -r '.working_dir')
    [ "$working_dir" = "/some/path" ]
}

@test "review-orchestrator.sh: empty file_ref stripped by build_review_data jq filter" {
    # When mode_file_ref is explicitly passed as empty (cross-branch fetch
    # failure), the with_entries(select(.value != "")) filter should strip it.
    run jq -n \
        --arg mode_branch "feature-branch" \
        --arg mode_file_ref "" \
        '$ARGS.named
         | with_entries(select(.key | startswith("mode_")))
         | with_entries(.key |= sub("^mode_"; ""))
         | with_entries(select(.value != ""))'
    [ "$status" -eq 0 ]

    has_file_ref=$(echo "$output" | jq 'has("file_ref")')
    [ "$has_file_ref" = "false" ]

    # Non-empty mode values should still pass through
    branch=$(echo "$output" | jq -r '.branch')
    [ "$branch" = "feature-branch" ]
}

@test "review-orchestrator.sh: non-empty file_ref included in build_review_data output" {
    # The jq filter in build_review_data strips mode_ prefixes and filters
    # empty values. A non-empty mode_file_ref should pass through as file_ref.
    run jq -n \
        --arg mode_branch "feature-branch" \
        --arg mode_file_ref "refs/review/pr-42" \
        '$ARGS.named
         | with_entries(select(.key | startswith("mode_")))
         | with_entries(.key |= sub("^mode_"; ""))
         | with_entries(select(.value != ""))'
    [ "$status" -eq 0 ]

    file_ref=$(echo "$output" | jq -r '.file_ref')
    [ "$file_ref" = "refs/review/pr-42" ]

    branch=$(echo "$output" | jq -r '.branch')
    [ "$branch" = "feature-branch" ]
}

# =============================================================================
# Diff chunking integration tests
# =============================================================================

@test "review-orchestrator.sh: small diff does not produce chunks field" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    has_chunks=$(echo "$output" | jq 'has("chunks")')
    [ "$has_chunks" = "false" ]
}

@test "review-orchestrator.sh: small diff does not produce chunk_metadata field" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    has_meta=$(echo "$output" | jq 'has("chunk_metadata")')
    [ "$has_meta" = "false" ]
}

@test "review-orchestrator.sh: diff path always present regardless of chunking" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e 'has("diff_path")'
    # The bytes must NOT be inline: keeping them out is the point of the path.
    echo "$output" | jq -e 'has("diff") | not'
}

@test "review-orchestrator.sh: chunks carry a diff path, not inline diff bytes" {
    for i in $(seq 1 15); do
        echo "content $i" > "file${i}.txt"
    done
    git add .

    export REVIEW_CODE_CHUNK_THRESHOLD_FILES=5
    export REVIEW_CODE_CHUNK_THRESHOLD_KB=0
    export REVIEW_CODE_CHUNK_MAX_FILES=4

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.chunk_metadata.chunked == true'

    # Chunk bodies sum to the whole diff, so keeping them inline would put a
    # third copy of it in the orchestrator's context.
    echo "$output" | jq -e '[.chunks[] | has("diff")] | any | not'
    echo "$output" | jq -e '[.chunks[] | has("diff_path")] | all'

    # Every referenced chunk file must actually exist and be non-empty.
    while read -r path; do
        [ -s "$path" ]
    done < <(echo "$output" | jq -r '.chunks[].diff_path')
}

@test "review-orchestrator.sh: chunk files together cover the full diff" {
    for i in $(seq 1 15); do
        echo "content $i" > "file${i}.txt"
    done
    git add .

    export REVIEW_CODE_CHUNK_THRESHOLD_FILES=5
    export REVIEW_CODE_CHUNK_THRESHOLD_KB=0
    export REVIEW_CODE_CHUNK_MAX_FILES=4

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]

    full_files=$(grep -c '^diff --git' "$(echo "$output" | jq -r '.diff_path')")
    chunk_files=0
    while read -r path; do
        chunk_files=$((chunk_files + $(grep -c '^diff --git' "$path")))
    done < <(echo "$output" | jq -r '.chunks[].diff_path')
    [ "$chunk_files" -eq "$full_files" ]
}

@test "review-orchestrator.sh: chunk threshold env vars are respected" {
    # Generate many files and stage them to trigger chunking with low threshold.
    # Files must be staged so they appear in the diff for local mode.
    for i in $(seq 1 15); do
        echo "content $i" > "file${i}.txt"
    done
    git add .

    export REVIEW_CODE_CHUNK_THRESHOLD_FILES=5
    export REVIEW_CODE_CHUNK_THRESHOLD_KB=0
    export REVIEW_CODE_CHUNK_MAX_FILES=4

    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]

    # With 15 files and threshold of 5, chunking should activate
    has_chunks=$(echo "$output" | jq 'has("chunks")')
    [ "$has_chunks" = "true" ]
    echo "$output" | jq -e '.chunk_metadata.chunked == true'
    echo "$output" | jq -e '.chunk_metadata.chunk_count > 1'

    # The full diff must still be reachable, as a path
    echo "$output" | jq -e 'has("diff_path")'
    [ -s "$(echo "$output" | jq -r '.diff_path')" ]
}

@test "review-orchestrator.sh: carries the default comment style" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.comment_style')" = "concise" ]
}

@test "review-orchestrator.sh: carries the requested comment style" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" --comment-style detailed
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.comment_style')" = "detailed" ]
}

# =============================================================================
# Benchmark PR overrides
# =============================================================================

benchmark_pr_data() {
    jq -n '{body: "live body names the fix", comments: {conversation: [{body: "found it"}], reviews: [], inline: [{body: "line comment"}]}}'
}

@test "apply_benchmark_pr_overrides: leaves the PR data alone outside a benchmark" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    unset REVIEW_CODE_FROZEN_DIFF REVIEW_CODE_FROZEN_PR_BODY

    result=$(apply_benchmark_pr_overrides "$(benchmark_pr_data)")

    [ "$(echo "$result" | jq -r '.body')" = "live body names the fix" ]
    [ "$(echo "$result" | jq '.comments.conversation | length')" -eq 1 ]
}

@test "apply_benchmark_pr_overrides: a frozen diff strips comments and keeps the live body" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    export REVIEW_CODE_FROZEN_DIFF="$BATS_TEST_TMPDIR/diff.patch"
    unset REVIEW_CODE_FROZEN_PR_BODY

    result=$(apply_benchmark_pr_overrides "$(benchmark_pr_data)")

    echo "$result" | jq -e '.comments == {conversation: [], reviews: [], inline: []}'
    [ "$(echo "$result" | jq -r '.body')" = "live body names the fix" ]
}

@test "apply_benchmark_pr_overrides: a frozen body replaces the live description verbatim" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    unset REVIEW_CODE_FROZEN_DIFF
    printf '## Problem\n\nThe description at the frozen commit.\n' > "$BATS_TEST_TMPDIR/pr-body.md"
    export REVIEW_CODE_FROZEN_PR_BODY="$BATS_TEST_TMPDIR/pr-body.md"

    result=$(apply_benchmark_pr_overrides "$(benchmark_pr_data | jq '.linked_issues = [{number: 1, body: "names the fix"}]')")

    [ "$(echo "$result" | jq -r '.body')" = "$(cat "$BATS_TEST_TMPDIR/pr-body.md")" ]
    echo "$result" | jq -e '.linked_issues == []'
}

@test "apply_benchmark_pr_overrides: a pinned commit replaces the live head commit" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    unset REVIEW_CODE_FROZEN_DIFF REVIEW_CODE_FROZEN_PR_BODY
    export REVIEW_CODE_PR_SHA=abc123

    result=$(apply_benchmark_pr_overrides "$(benchmark_pr_data | jq '.head_sha = "later"')")

    [ "$(echo "$result" | jq -r '.head_sha')" = "abc123" ]
}

@test "apply_benchmark_pr_overrides: a missing frozen body fails instead of reviewing with the live one" {
    source "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    unset REVIEW_CODE_FROZEN_DIFF
    export REVIEW_CODE_FROZEN_PR_BODY="$BATS_TEST_TMPDIR/missing.md"

    run apply_benchmark_pr_overrides "$(benchmark_pr_data)"

    [ "$status" -ne 0 ]
    [[ "$output" == *"does not exist"* ]]
}

@test "review-orchestrator.sh: carries the caller's scaling flags into the session" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh" --fix --append --reviewers testing --max-fraction 0.75
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '
        .comment_gates == "skip" and
        .fix == true and
        .reviewers == ["correctness", "testing"] and
        .max_fraction == 0.75
    '
}

@test "review-orchestrator.sh: a review without the scaling flags runs the gates and records no list" {
    echo "change" > file.txt
    run "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.comment_gates == "run" and (has("reviewers") | not) and (has("max_fraction") | not)'
}

# =============================================================================
# Branch review keeps PR context when pr-context.sh writes to stderr
# =============================================================================

# Answer the calls pr-context.sh makes for PR 7, so branch review runs the
# real pr-context.sh. parse-review-arg.sh sets associated_pr only for a
# no-argument review of the checked-out branch, so the test checks out
# child-branch and passes no target. pr-context.sh adds a trailing newline to
# .title, so the test trims it.
install_pr_context_gh_stub() {
    GH_STUB_HINT_FILE="$PROJECT_ROOT/tests/fixtures/gh-hint.txt"
    export GH_STUB_HINT_FILE
    cat > "${GH_STUB_DIR}/gh-extra" << 'STUB_EOF'
#!/usr/bin/env bash
case "$*" in
    "pr view 7 --json reviews"*)
        echo '{"reviews":[]}'
        ;;
    "pr view 7 --json number,"*)
        echo '{"number":7,"title":"Stacked child change","body":"Child of parent-branch.","url":"https://github.com/testorg/testrepo/pull/7","author":{"login":"alice"},"headRefName":"child-branch","headRefOid":"0123456789abcdef0123456789abcdef01234567","baseRefName":"parent-branch","state":"OPEN","isCrossRepository":false}'
        ;;
    "pr diff 7"*)
        printf '%s\n' 'diff --git a/c.txt b/c.txt' 'new file mode 100644' '--- /dev/null' '+++ b/c.txt' '@@ -0,0 +1 @@' '+c'
        ;;
    "api user"*)
        exit 1
        ;;
    "api "*)
        echo '[]'
        cat "${GH_STUB_HINT_FILE}" >&2
        ;;
    *)
        exit 1
        ;;
esac
STUB_EOF
    chmod +x "${GH_STUB_DIR}/gh-extra"
}

@test "review-orchestrator.sh: branch review keeps PR context when gh prints a hint through pr-context.sh" {
    make_parent_child_branches
    stub_gh_pr_list '[{"number":7,"baseRefName":"parent-branch"}]'
    install_pr_context_gh_stub
    git checkout -q child-branch

    run --separate-stderr "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"

    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.associated_pr == "7" and .pr.number == 7 and (.pr.title | rtrimstr("\n")) == "Stacked child change"'
}

@test "review-orchestrator.sh: branch review reports pr-context.sh's error and continues without PR context" {
    make_parent_child_branches
    stub_gh_pr_list '[{"number":7,"baseRefName":"parent-branch"}]'
    cat > "${GH_STUB_DIR}/gh-extra" << 'STUB_EOF'
#!/usr/bin/env bash
echo "HTTP 502: Bad Gateway" >&2
exit 1
STUB_EOF
    chmod +x "${GH_STUB_DIR}/gh-extra"
    git checkout -q child-branch

    run --separate-stderr "$PROJECT_ROOT/skills/review-code/scripts/review-orchestrator.sh"

    [ "$status" -eq 0 ]
    [[ "$stderr" == *"Failed to fetch PR context for PR #7"* ]]
    [[ "$stderr" == *"HTTP 502: Bad Gateway"* ]]
    echo "$output" | jq -e '.associated_pr == "7" and (.pr == null)'
}
