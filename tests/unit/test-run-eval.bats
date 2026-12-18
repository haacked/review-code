#!/usr/bin/env bats
# run-eval.sh drives real `claude -p` reviews. A stub claude on PATH writes the
# review where the skill would, so these tests check the harness's file handling
# without paying for a review.

setup() {
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    TEST_TMP="$(mktemp -d)"
    export HOME="$TEST_TMP/home"
    USER_REVIEW="$HOME/.agents/skills/review-code/.reviews/posthog/posthog/pr-116693.md"
    mkdir -p "$(dirname "$USER_REVIEW")" "$TEST_TMP/bin"
    echo "the user's own review" > "$USER_REVIEW"

    # The fallbacks are the skill's own defaults, so a harness that sets no
    # roots sends the stub's writes into the user's install.
    cat > "$TEST_TMP/bin/claude" << 'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
    echo "stub"
    exit 0
fi
env > "${STUB_ENV_LOG}"
printf '%s\n' "$@" > "${STUB_ARGS_LOG}"
pwd > "${STUB_CWD_LOG}"
if [[ -n "${STUB_EDIT_TREE:-}" ]]; then
    echo "fixed" >> scripts/deploy.sh
    echo "new" > untracked-fix.txt
fi
reviews="${REVIEW_CODE_REVIEW_DIR:-${HOME}/.agents/skills/review-code/.reviews}"
mkdir -p "${reviews}/posthog/posthog"
if [[ -n "${STUB_RANGE_REVIEW:-}" ]]; then
    artifacts="${reviews}/posthog/posthog/range-main-to-HEAD.md.artifacts/review-code-1/investigations"
    mkdir -p "${artifacts}"
    echo "investigation notes" > "${artifacts}/code-reviewer-correctness.md"
    echo "range review" > "${reviews}/posthog/posthog/range-main-to-HEAD.md"
    exit 0
fi
echo "stub review" > "${reviews}/posthog/posthog/pr-116693.md"
if [[ -n "${STUB_LEAVE_WORKTREE:-}" ]]; then
    mkdir -p "${REVIEW_CODE_WORKTREE_DIR:-${HOME}/.agents/skills/review-code/.worktrees}/posthog/posthog/pr-116693"
fi
EOF
    chmod +x "$TEST_TMP/bin/claude"
    export PATH="$TEST_TMP/bin:$PATH"
    export STUB_ENV_LOG="$TEST_TMP/env.log"
    export STUB_ARGS_LOG="$TEST_TMP/args.log"
    export STUB_CWD_LOG="$TEST_TMP/cwd.log"
    export TMPDIR="$TEST_TMP/tmp"
    mkdir -p "$TMPDIR"
}

teardown() {
    [[ -z "${RUN_ID:-}" ]] || rm -rf "$PROJECT_ROOT/evals/results/$RUN_ID"
    rm -rf "$TEST_TMP"
}

# Runs one benchmark and sets RUN_ID, RESULT_DIR, and REVIEW_REPO, the
# directory the reviewer ran in.
run_benchmark_eval() {
    local id="$1"
    shift
    run "$PROJECT_ROOT/evals/scripts/run-eval.sh" --benchmark "$id" --approach skill "$@"
    RUN_ID=$(sed -n 's/^Starting eval run: \([^ ]*\).*/\1/p' <<< "$output")
    RESULT_DIR="$PROJECT_ROOT/evals/results/$RUN_ID/$id"
    REVIEW_REPO=$(cat "$STUB_CWD_LOG" 2> /dev/null || true)
}

run_pr_benchmark_eval() {
    run_benchmark_eval hogql-group-prefilter-joined-where "$@"
}

@test "run-eval: a PR benchmark leaves the user's review of the PR alone" {
    run_pr_benchmark_eval
    [ "$status" -eq 0 ]
    [ -n "$RUN_ID" ]

    [ "$(cat "$USER_REVIEW")" = "the user's own review" ]
    [ "$(cat "$RESULT_DIR/review.md")" = "stub review" ]
}

@test "run-eval: a PR benchmark keeps review, session, and worktree state under its run directory" {
    run_pr_benchmark_eval
    [ "$status" -eq 0 ]

    local state
    state="$(cat "$RESULT_DIR/work-dir")/state"
    [[ "$state" == "$TMPDIR/"* ]]
    [[ "$state" != *hogql-group-prefilter-joined-where* ]]
    grep -qxF "REVIEW_CODE_REVIEW_DIR=$state/reviews" "$STUB_ENV_LOG"
    grep -qxF "CLAUDE_SESSION_DIR=$state/sessions" "$STUB_ENV_LOG"
    grep -qxF "REVIEW_CODE_WORKTREE_DIR=$state/worktrees" "$STUB_ENV_LOG"
}

@test "run-eval: a PR benchmark with a pr-body.md reviews against that description" {
    run_pr_benchmark_eval
    [ "$status" -eq 0 ]

    grep -qxF "REVIEW_CODE_FROZEN_PR_BODY=$PROJECT_ROOT/evals/benchmarks/posthog/hogql-group-prefilter-joined-where/pr-body.md" "$STUB_ENV_LOG"
}

@test "run-eval: a PR benchmark warns about a worktree the review left behind" {
    export STUB_LEAVE_WORKTREE=1
    run_pr_benchmark_eval
    [ "$status" -eq 0 ]

    local worktrees
    worktrees=$(sed -n 's/^REVIEW_CODE_WORKTREE_DIR=//p' "$STUB_ENV_LOG")
    [[ "$output" == *"review left a worktree at $worktrees/posthog/posthog/pr-116693"* ]]
}

@test "run-eval: --review-args reaches the review prompt and the run manifest" {
    run_pr_benchmark_eval --review-args "--fix --reviewers correctness,testing"
    [ "$status" -eq 0 ]

    grep -qF "/review-code https://github.com/PostHog/posthog/pull/116693 --force --fix --reviewers correctness,testing" "$STUB_ARGS_LOG"
    jq -e '.review_args == "--fix --reviewers correctness,testing"' "$PROJECT_ROOT/evals/results/$RUN_ID/manifest.json"
}

@test "run-eval: without --review-args the prompt ends at --force" {
    run_pr_benchmark_eval
    [ "$status" -eq 0 ]

    grep -qE "/review-code https://github.com/PostHog/posthog/pull/116693 --force$" "$STUB_ARGS_LOG"
    jq -e '.review_args == ""' "$PROJECT_ROOT/evals/results/$RUN_ID/manifest.json"
}

@test "run-eval: a frozen PR fixture without source_sha is refused before any review runs" {
    local source="$PROJECT_ROOT/evals/benchmarks/posthog/hogql-group-prefilter-joined-where"
    local root="$TEST_TMP/benchmarks"
    mkdir -p "$root/posthog/unpinned"
    cp "$source/diff.patch" "$source/answer-key.json" "$root/posthog/unpinned/"
    jq '.id = "unpinned" | del(.source_sha)' "$source/metadata.json" > "$root/posthog/unpinned/metadata.json"
    jq -n '{version: 1, benchmarks: [{id: "unpinned", category: "posthog"}]}' > "$root/registry.json"
    export EVAL_BENCHMARKS_DIR="$root"

    run_benchmark_eval unpinned

    [ "$status" -ne 0 ]
    [[ "$output" == *"frozen_diff is true but metadata.json has no source_sha"* ]]
    [ ! -f "$STUB_ARGS_LOG" ]
}

make_crafted_target() {
    local target="$TEST_TMP/target"
    git init -q -b main "$target"
    git -C "$target" config user.email test@example.com
    git -C "$target" config user.name Test
    echo base > "$target/README.md"
    git -C "$target" add README.md
    git -C "$target" commit -qm base --no-gpg-sign
    export EVAL_TARGET_REPO="$target"
}

@test "run-eval: a crafted benchmark is reviewed in its own repo, outside this checkout" {
    run_benchmark_eval breaking-changes
    [ "$status" -eq 0 ]
    [ -n "$REVIEW_REPO" ]

    local work_dir
    work_dir=$(cat "$RESULT_DIR/work-dir")
    [ "$REVIEW_REPO" = "$work_dir/repo" ]
    [ "$(git -C "$REVIEW_REPO" rev-parse --show-toplevel)" = "$(cd "$REVIEW_REPO" && pwd -P)" ]
    [ -z "$(find "$work_dir" -name answer-key.json)" ]

    # Claude Code reads CLAUDE.md from every parent of its working directory.
    local dir="$work_dir"
    while [[ "$dir" != / ]]; do
        [ "$dir" != "$PROJECT_ROOT" ]
        [ ! -e "$dir/CLAUDE.md" ]
        [ ! -d "$dir/evals/benchmarks" ]
        dir=$(dirname "$dir")
    done
}

@test "run-eval: a crafted benchmark's repo, branch, and commits never name the benchmark" {
    run_benchmark_eval breaking-changes
    [ "$status" -eq 0 ]

    [[ "$REVIEW_REPO" != *breaking-changes* ]]
    [ -z "$(grep breaking-changes "$STUB_ARGS_LOG")" ]
    [ -z "$(git -C "$REVIEW_REPO" log --all --format='%B' | grep breaking-changes)" ]
    [ -z "$(git -C "$REVIEW_REPO" for-each-ref --format='%(refname)' | grep breaking-changes)" ]
}

@test "run-eval: a crafted benchmark's main holds base.patch and is what origin serves" {
    local bench="$PROJECT_ROOT/evals/benchmarks/crafted/breaking-changes"
    run_benchmark_eval breaking-changes
    [ "$status" -eq 0 ]

    [ "$(git -C "$REVIEW_REPO" ls-tree -r --name-only main | sort)" = "$(sed -n 's|^+++ b/||p' "$bench/base.patch" | sort)" ]
    [ "$(git -C "$REVIEW_REPO" rev-list --count main)" -eq 1 ]
    [ "$(git -C "$REVIEW_REPO" symbolic-ref refs/remotes/origin/HEAD)" = "refs/remotes/origin/main" ]

    local origin
    origin=$(git -C "$REVIEW_REPO" remote get-url origin)
    [ -d "$origin" ]
    [ "$(git -C "$origin" rev-parse main)" = "$(git -C "$REVIEW_REPO" rev-parse main)" ]
}

@test "run-eval: a crafted benchmark without base.patch starts from one empty commit on main" {
    run_benchmark_eval shell-script-issues
    [ "$status" -eq 0 ]

    [ "$(git -C "$REVIEW_REPO" rev-list --count main)" -eq 1 ]
    [ -z "$(git -C "$REVIEW_REPO" ls-tree -r main)" ]
}

@test "run-eval: a crafted benchmark's branch adds exactly diff.patch on top of main" {
    local bench="$PROJECT_ROOT/evals/benchmarks/crafted/breaking-changes"
    run_benchmark_eval breaking-changes
    [ "$status" -eq 0 ]

    [ "$(git -C "$REVIEW_REPO" rev-list --count main..HEAD)" -eq 1 ]
    [ "$(git -C "$REVIEW_REPO" diff main HEAD | git patch-id --stable | cut -d' ' -f1)" \
        = "$(git patch-id --stable < "$bench/diff.patch" | cut -d' ' -f1)" ]
}

@test "run-eval: a crafted review resolves its base to origin/main without a degraded-base flag" {
    # The review repo's origin is a local path, so gh cannot look up an open PR
    # for the branch. A failed lookup marks the base degraded. With a degraded
    # base, --fix applies no fixes.
    run_benchmark_eval breaking-changes
    [ "$status" -eq 0 ]
    grep -qxF "REVIEW_CODE_SKIP_PR_LOOKUP=1" "$STUB_ENV_LOG"

    local parsed
    parsed=$(cd "$REVIEW_REPO" && REVIEW_CODE_SKIP_PR_LOOKUP=1 \
        "$PROJECT_ROOT/skills/review-code/scripts/parse-review-arg.sh" feature --force --fix 2> /dev/null)
    [ "$(jq -r '.base_branch' <<< "$parsed")" = "origin/main" ]
    [ "$(jq -r '.base_lookup_degraded // "absent"' <<< "$parsed")" = "absent" ]
}

@test "run-eval: a crafted benchmark saved under a range name copies the review, not its artifacts" {
    export STUB_RANGE_REVIEW=1

    run_benchmark_eval shell-script-issues
    [ "$status" -eq 0 ]

    [ "$(cat "$RESULT_DIR/review.md")" = "range review" ]
}

@test "run-eval: a crafted --fix run leaves EVAL_TARGET_REPO and this checkout unchanged" {
    make_crafted_target
    local target="$EVAL_TARGET_REPO"
    snapshot() {
        git -C "$1" rev-parse HEAD
        git -C "$1" for-each-ref --format='%(refname)' refs/heads
        git -C "$1" status --porcelain
    }
    local target_before root_before
    target_before=$(snapshot "$target")
    root_before=$(snapshot "$PROJECT_ROOT")
    export STUB_EDIT_TREE=1

    run_benchmark_eval shell-script-issues --review-args "--fix"
    [ "$status" -eq 0 ]

    [ "$(snapshot "$target")" = "$target_before" ]
    [ "$(snapshot "$PROJECT_ROOT")" = "$root_before" ]
    [ "$(cat "$RESULT_DIR/review.md")" = "stub review" ]
    [ "$(cat "$REVIEW_REPO/untracked-fix.txt")" = "new" ]
}
