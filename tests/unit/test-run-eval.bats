#!/usr/bin/env bats
# run-eval.sh drives real `claude -p` reviews. A stub claude stands in for them,
# so these tests check the harness without paying for a review.

load ../helpers/eval-harness

setup() {
    setup_eval_harness
}

teardown() {
    teardown_eval_harness
}

@test "run-eval: the skill approach asks for review-code with an explicit model and a JSON envelope" {
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]

    grep -qxF -- "-p" "$STUB_LOG/1/args"
    grep -qE "as if the user ran: /review-code feature --force$" "$STUB_LOG/1/args"
    [ "$(grep -A1 -xF -- "--model" "$STUB_LOG/1/args" | tail -1)" = "claude-opus-5-5" ]
    [ "$(grep -A1 -xF -- "--output-format" "$STUB_LOG/1/args" | tail -1)" = "json" ]
}

@test "run-eval: the code-review approach reviews the pinned range at high with an explicit model" {
    run_eval --benchmark breaking-changes --approach code-review --reps 1
    [ "$status" -eq 0 ]

    local repo="$STUB_LOG/1/work/repo"
    [ "$(sed -n 2p "$STUB_LOG/1/args")" = "/code-review high $(git -C "$repo" rev-parse main)...$(git -C "$repo" rev-parse feature)" ]
    [ "$(grep -A1 -xF -- "--model" "$STUB_LOG/1/args" | tail -1)" = "claude-opus-5-5" ]
    [ "$(grep -A1 -xF -- "--output-format" "$STUB_LOG/1/args" | tail -1)" = "json" ]
    [ "$(cat "$RESULTS/$RUN_ID/breaking-changes/rep-1/review.md")" = "stub finding 1" ]
}

@test "run-eval: the baseline approach gets the diff and nothing that describes the fixture" {
    run_eval --benchmark shell-script-issues --approach baseline --reps 1
    [ "$status" -eq 0 ]

    grep -qF "scripts/deploy.sh" "$STUB_LOG/1/args"
    refute grep -qF "Shell Script Issues" "$STUB_LOG/1/args"
    refute grep -qF "TOCTOU" "$STUB_LOG/1/args"
    [ "$(cat "$RESULTS/$RUN_ID/shell-script-issues/rep-1/review.md")" = "stub baseline 1" ]
}

@test "run-eval: --model reaches every approach" {
    run_eval --benchmark breaking-changes --approach skill,code-review,baseline --reps 1 --model some-model
    [ "$status" -eq 0 ]

    local call
    for call in 1 2 3; do
        [ "$(grep -A1 -xF -- "--model" "$STUB_LOG/$call/args" | tail -1)" = "some-model" ]
    done
}

@test "run-eval: two approaches print two run ids and keep every repetition's envelope and review" {
    run_eval --benchmark breaking-changes --approach skill,code-review --reps 2
    [ "$status" -eq 0 ]
    [ "${#RUN_IDS[@]}" -eq 2 ]
    [[ "$output" == *"Reviews: 4 "* ]]
    [ "${RUN_IDS[0]}" != "${RUN_IDS[1]}" ]
    [[ "${RUN_IDS[1]}" == *-code-review ]]

    local run rep dir
    for run in "${RUN_IDS[@]}"; do
        for rep in 1 2; do
            dir="$RESULTS/$run/breaking-changes/rep-$rep"
            jq -e '.total_cost_usd == 1.25 and .duration_ms == 61000' "$dir/envelope.json"
            [ -s "$dir/review.md" ]
        done
        [ ! -e "$RESULTS/$run/breaking-changes/rep-3" ]
    done
    refute cmp -s "$RESULTS/$RUN_ID/breaking-changes/rep-1/review.md" "$RESULTS/$RUN_ID/breaking-changes/rep-2/review.md"
}

@test "run-eval: records how long a review took, whatever its envelope says" {
    STUB_SLEEP=2 run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]
    local dir="$RESULTS/$RUN_ID/breaking-changes/rep-1"
    jq -e '.duration_ms == 61000' "$dir/envelope.json"
    jq -e '.wall_ms >= 1000 and .wall_ms < 61000' "$dir/timing.json"
    refute grep -qF ", 61 s" <<< "$output"
}

@test "run-eval: runs three repetitions by default and says how many reviews that is" {
    run_eval --benchmark breaking-changes --approach code-review
    [ "$status" -eq 0 ]
    [ "$(call_count)" -eq 3 ]
    [[ "$output" == *"Reviews: 3 "* ]]
}

@test "run-eval: refuses a bad --reps, an unknown approach, and a repeated approach" {
    local args
    for args in "--reps 0" "--reps two" "--approach skill,other" "--approach skill,skill" "--approach ,"; do
        # shellcheck disable=SC2086
        run_eval --benchmark breaking-changes $args
        [ "$status" -ne 0 ]
        [[ "$output" == *Error:* ]]
    done
    [ "$(call_count)" -eq 0 ]
}

@test "run-eval: the manifest records what each reviewer ran with" {
    export CLAUDE_CONFIG_DIR="$TEST_TMP/config"
    mkdir -p "$CLAUDE_CONFIG_DIR" "$HOME/.claude"
    echo "rules in use" > "$CLAUDE_CONFIG_DIR/CLAUDE.md"
    echo '{"effortLevel": "xhigh"}' > "$CLAUDE_CONFIG_DIR/settings.json"
    echo "another account's rules" > "$HOME/.claude/CLAUDE.md"

    run_eval --benchmark breaking-changes --approach skill,code-review --reps 2 --model opus --review-args "--fix --reviewers testing"
    [ "$status" -eq 0 ]

    local hash
    hash=$(shasum -a 256 "$CLAUDE_CONFIG_DIR/CLAUDE.md" | cut -d' ' -f1)
    jq -e --arg hash "$hash" '
        .approach == "skill" and .effort == null and .flags == "--force --fix --reviewers testing"
        and .requested_model == "opus" and .models == ["claude-helper", "opus-resolved"]
        and .cli_version == "9.9.9 (Claude Code)" and .reps == 2 and .split == "tune"
        and .session_effort == "xhigh" and .user_claude_md_sha256 == $hash
        and .benchmarks == ["breaking-changes"]' "$RESULTS/${RUN_IDS[0]}/manifest.json"
    jq -e '.approach == "code-review" and .effort == "high" and .flags == ""' "$RESULTS/${RUN_IDS[1]}/manifest.json"
}

@test "run-eval: the manifest hashes the default config directory's CLAUDE.md, or records null" {
    run_eval --benchmark breaking-changes --approach skill --reps 1
    jq -e '.user_claude_md_sha256 == null' "$RESULTS/$RUN_ID/manifest.json"

    mkdir -p "$HOME/.claude"
    echo "default rules" > "$HOME/.claude/CLAUDE.md"
    run_eval --benchmark breaking-changes --approach baseline --reps 1
    [ "$(jq -r .user_claude_md_sha256 "$RESULTS/$RUN_ID/manifest.json")" = "$(shasum -a 256 "$HOME/.claude/CLAUDE.md" | cut -d' ' -f1)" ]
}

@test "run-eval: refuses code-review while a saved --max-findings choice is in force" {
    export CLAUDE_CONFIG_DIR="$TEST_TMP/config"
    mkdir -p "$CLAUDE_CONFIG_DIR"
    echo '{"codeReviewLastMaxFindings": 1}' > "$CLAUDE_CONFIG_DIR/.claude.json"

    run_eval --benchmark breaking-changes --approach skill,code-review --reps 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"--max-findings default"* ]]
    [ "$(call_count)" -eq 0 ]

    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]
}

@test "run-eval: a repetition cannot find an earlier repetition's review" {
    run_eval --benchmark breaking-changes --approach skill,code-review --reps 2
    [ "$status" -eq 0 ]

    local call
    for call in 1 2 3 4; do
        [ ! -s "$STUB_LOG/$call/earlier-reviews" ]
        [ ! -s "$STUB_LOG/$call/earlier-transcripts" ]
    done
    [ "$(sort -u "$STUB_LOG"/*/cwd | wc -l)" -eq 4 ]
    # Both repetitions of /code-review got the same range.
    cmp "$STUB_LOG/3/args" "$STUB_LOG/4/args"
    [ -z "$(ls -A "$TMPDIR")" ]
    [ -n "$(find "$RESULTS/$RUN_ID/breaking-changes/rep-1/transcripts" -name stub-session.jsonl)" ]
}

@test "run-eval: leaves other projects' transcripts where they are" {
    mkdir -p "$HOME/.claude/projects/-Users-someone-review-eval-notes"
    run_eval --benchmark breaking-changes --approach code-review --reps 1
    [ "$status" -eq 0 ]
    [ "$(ls "$HOME/.claude/projects")" = "-Users-someone-review-eval-notes" ]
}

@test "run-eval: a read-only directory left by one review does not stop the next" {
    export STUB_READ_ONLY_DIR=1
    run_eval --benchmark breaking-changes --approach skill --reps 2
    [ "$status" -eq 0 ]
    [ "$(call_count)" -eq 2 ]
    [ -z "$(ls -A "$TMPDIR")" ]
}

@test "run-eval: an interrupt stops the run and clears its work directories and transcripts" {
    export STUB_INTERRUPT=1
    # bash cannot trap a signal that was ignored when it started, and SIGINT is
    # ignored when bats runs in the background.
    run python3 -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])' "$HARNESS/evals/scripts/run-eval.sh" --benchmark breaking-changes --approach code-review --reps 3
    [ "$status" -eq 130 ]
    [ "$(call_count)" -eq 1 ]
    [ -z "$(ls -A "$TMPDIR")" ]
    [ -z "$(ls -A "$HOME/.claude/projects")" ]
}

@test "run-eval: a failed review keeps its envelope, gets no review.md, and fails the run" {
    export STUB_FAIL_CALL=1
    run_eval --benchmark breaking-changes --approach skill,code-review --reps 2
    [ "$status" -ne 0 ]
    [ "$(call_count)" -eq 4 ]
    [ "${#RUN_IDS[@]}" -eq 2 ]

    local dir="$RESULTS/$RUN_ID/breaking-changes"
    [ -s "$dir/rep-1/envelope.json" ]
    [ ! -e "$dir/rep-1/review.md" ]
    [ -s "$dir/rep-2/review.md" ]
    [[ "$output" == *"1 of 2 review(s) failed"* ]]
    [ -z "$(ls -A "$TMPDIR")" ]
}

@test "run-eval: an envelope that no model answered is a failure" {
    export STUB_NO_MODEL=1
    run_eval --benchmark breaking-changes --approach code-review --reps 1
    [ "$status" -ne 0 ]
    [ ! -e "$RESULTS/$RUN_ID/breaking-changes/rep-1/review.md" ]
}

@test "run-eval: a skill run that saves no review is a failure" {
    export STUB_NO_REVIEW=1
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -ne 0 ]
    [ ! -e "$RESULTS/$RUN_ID/breaking-changes/rep-1/review.md" ]
}

@test "run-eval: a run leaves the installed skill's reviews alone and keeps its own review state" {
    local user_review="$HOME/.agents/skills/review-code/.reviews/acme/widgets/pr-7.md"
    mkdir -p "$(dirname "$user_review")"
    echo "the user's own review" > "$user_review"

    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]

    [ "$(cat "$user_review")" = "the user's own review" ]
    [ -f "$RESULTS/$RUN_ID/breaking-changes/rep-1/state/reviews/acme/widgets/pr-7.md" ]
    local name
    for name in REVIEW_CODE_REVIEW_DIR CLAUDE_SESSION_DIR REVIEW_CODE_WORKTREE_DIR REVIEW_CODE_CONFIG_DIR; do
        grep -qE "^$name=$TMPDIR/review-eval\." "$STUB_LOG/1/env"
    done
}

@test "run-eval: the reviewer inherits no eval settings and no parent session" {
    export EVAL_BUDGET_USD=5 EVAL_OBJECT_STORE="$TEST_TMP/store" EVAL_SOMETHING=1 REVIEW_CODE_LOCK_TIMEOUT=1
    export CLAUDECODE=1 CLAUDE_EFFORT=medium CLAUDE_CODE_SESSION_ID=parent CLAUDE_CODE_MESSAGING_TOKEN=parent
    export CLAUDE_CODE_OAUTH_TOKEN=login CLAUDE_CONFIG_DIR="$TEST_TMP/config" OLDPWD="$PROJECT_ROOT"
    mkdir -p "$CLAUDE_CONFIG_DIR"

    run_eval --benchmark breaking-changes --approach code-review --reps 1
    [ "$status" -eq 0 ]

    # A shell that has not changed directory exports no OLDPWD.
    unset OLDPWD
    run_eval --benchmark breaking-changes --approach code-review --reps 1
    refute grep -q '^OLDPWD=' "$STUB_LOG/2/env"

    refute grep -qE '^(EVAL_|REVIEW_CODE_|CLAUDECODE=|CLAUDE_EFFORT=|CLAUDE_CODE_SESSION_ID=|CLAUDE_CODE_MESSAGING_TOKEN=|OLDPWD=)' "$STUB_LOG/1/env"
    grep -qxF "CLAUDE_CODE_OAUTH_TOKEN=login" "$STUB_LOG/1/env"
    grep -qxF "CLAUDE_CONFIG_DIR=$TEST_TMP/config" "$STUB_LOG/1/env"
    [ "$(grep -A1 -xF -- "--max-budget-usd" "$STUB_LOG/1/args" | tail -1)" = "5" ]
}

@test "run-eval: a crafted benchmark is reviewed in its own repo, outside the checkout" {
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]

    local cwd
    cwd=$(cat "$STUB_LOG/1/cwd")
    [[ "$cwd" == "$TMPDIR/review-eval."*/repo ]]
    [ -z "$(find "$STUB_LOG/1/work" -name answer-key.json)" ]

    # Claude Code reads CLAUDE.md from every parent of its working directory.
    local dir="$cwd"
    while [[ "$dir" != / ]]; do
        [ "$dir" != "$PROJECT_ROOT" ]
        [ "$dir" != "$HARNESS" ]
        [ ! -e "$dir/CLAUDE.md" ]
        dir=$(dirname "$dir")
    done
}

@test "run-eval: refuses a TMPDIR inside the checkout" {
    mkdir -p "$HARNESS/tmp"
    export TMPDIR="$HARNESS/tmp"
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"inside this checkout"* ]]
    [ "$(call_count)" -eq 0 ]
}

@test "run-eval: a crafted benchmark's repo, branch, and commits never name the benchmark" {
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]

    refute grep -qr breaking-changes "$STUB_LOG/1/args" "$STUB_LOG/1/cwd" "$STUB_LOG/1/env"
    [ -z "$(git -C "$STUB_LOG/1/work/repo" log --all --format='%B' | grep breaking-changes)" ]
    [ -z "$(git -C "$STUB_LOG/1/work/repo" for-each-ref --format='%(refname)' | grep breaking-changes)" ]
}

@test "run-eval: a crafted benchmark's main holds base.patch and is what origin serves" {
    local bench="$PROJECT_ROOT/evals/benchmarks/crafted/breaking-changes"
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]

    local repo="$STUB_LOG/1/work/repo"
    [ "$(git -C "$repo" ls-tree -r --name-only main | sort)" = "$(sed -n 's|^+++ b/||p' "$bench/base.patch" | sort)" ]
    [ "$(git -C "$repo" rev-list --count main)" -eq 1 ]
    [ "$(git -C "$repo" symbolic-ref refs/remotes/origin/HEAD)" = "refs/remotes/origin/main" ]
    [ "$(git -C "$repo" remote get-url origin)" = "$(dirname "$(cat "$STUB_LOG/1/cwd")")/origin.git" ]
    [ "$(git -C "$STUB_LOG/1/work/origin.git" rev-parse main)" = "$(git -C "$repo" rev-parse main)" ]
}

@test "run-eval: a crafted benchmark without base.patch starts from one empty commit on main" {
    run_eval --benchmark shell-script-issues --approach skill --reps 1
    [ "$status" -eq 0 ]

    [ "$(git -C "$STUB_LOG/1/work/repo" rev-list --count main)" -eq 1 ]
    [ -z "$(git -C "$STUB_LOG/1/work/repo" ls-tree -r main)" ]
}

@test "run-eval: a crafted benchmark's branch adds exactly diff.patch on top of main" {
    local bench="$PROJECT_ROOT/evals/benchmarks/crafted/breaking-changes"
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]

    local repo="$STUB_LOG/1/work/repo"
    [ "$(git -C "$repo" rev-list --count main..HEAD)" -eq 1 ]
    [ "$(git -C "$repo" diff main HEAD | git patch-id --stable | cut -d' ' -f1)" \
        = "$(git patch-id --stable < "$bench/diff.patch" | cut -d' ' -f1)" ]
}

@test "run-eval: a crafted review resolves its base to origin/main without a degraded-base flag" {
    # The review repo's origin is a local path, so gh cannot look up an open PR
    # for the branch. A failed lookup marks the base degraded. With a degraded
    # base, --fix applies no fixes.
    run_eval --benchmark breaking-changes --approach skill --reps 1
    [ "$status" -eq 0 ]
    grep -qxF "REVIEW_CODE_SKIP_PR_LOOKUP=1" "$STUB_LOG/1/env"

    local parsed
    parsed=$(cd "$STUB_LOG/1/work/repo" && REVIEW_CODE_SKIP_PR_LOOKUP=1 \
        "$PROJECT_ROOT/skills/review-code/scripts/parse-review-arg.sh" feature --force --fix 2> /dev/null)
    [ "$(jq -r '.base_branch' <<< "$parsed")" = "origin/main" ]
    [ "$(jq -r '.base_lookup_degraded // "absent"' <<< "$parsed")" = "absent" ]
}

@test "run-eval: a review saved under a range name is found, and its artifacts are not mistaken for it" {
    export STUB_REVIEW_NAME=range-main-to-HEAD
    run_eval --benchmark shell-script-issues --approach skill --reps 1
    [ "$status" -eq 0 ]
    [ "$(cat "$RESULTS/$RUN_ID/shell-script-issues/rep-1/review.md")" = "stub review 1" ]
}

@test "run-eval: --review-args reaches the skill prompt and only the skill prompt" {
    run_eval --benchmark breaking-changes --approach skill,code-review --reps 1 --review-args "--fix --reviewers correctness,testing"
    [ "$status" -eq 0 ]
    grep -qE "/review-code feature --force --fix --reviewers correctness,testing$" "$STUB_LOG/1/args"
    refute grep -qF -- "--reviewers" "$STUB_LOG/2/args"
}

@test "run-eval: a --fix run's edits are saved as changes.patch before its repo is deleted" {
    export STUB_EDIT_TREE=1
    run_eval --benchmark shell-script-issues --approach skill --reps 1 --review-args "--fix"
    [ "$status" -eq 0 ]
    grep -qF "+++ b/untracked-fix.txt" "$RESULTS/$RUN_ID/shell-script-issues/rep-1/changes.patch"

    unset STUB_EDIT_TREE
    run_eval --benchmark shell-script-issues --approach baseline --reps 1
    [ ! -e "$RESULTS/$RUN_ID/shell-script-issues/rep-1/changes.patch" ]
}

# Copy a root that has 2 tune fixtures, crafted-01 and crafted-02, and 2 held-out
# ones, hidden-bug-01 and hidden-bug-02.
# Sets: ROOT
make_split_root() {
    ROOT="$TEST_TMP/private root"
    "$PROJECT_ROOT/tests/helpers/synthetic-eval.py" root "$ROOT" --crafted 2 --hidden-bugs 2
}

@test "run-eval: --fixtures reads fixtures and the registry from another root" {
    make_split_root
    run_eval --fixtures "$ROOT" --all --approach code-review --reps 1
    [ "$status" -eq 0 ]
    [ "$(call_count)" -eq 2 ]
    jq -e --arg root "$ROOT" '.fixtures_root == $root and .split == "tune"
        and .benchmarks == ["crafted-01", "crafted-02"]
        and (.fixture_sha256 | keys) == .benchmarks' "$RESULTS/$RUN_ID/manifest.json"

    run_eval --benchmark breaking-changes --approach code-review --reps 1
    jq -e '.fixtures_root == "evals/benchmarks" and (.fixture_sha256["breaking-changes"] | length) == 64' \
        "$RESULTS/$RUN_ID/manifest.json"

    run_eval --fixtures "$TEST_TMP/nowhere" --all
    [ "$status" -ne 0 ]
}

@test "run-eval: a relative --fixtures root is recorded as an absolute path" {
    make_split_root
    cd "$TEST_TMP"
    run_eval --fixtures "private root" --benchmark crafted-01 --approach code-review --reps 1
    [ "$status" -eq 0 ]
    [ "$(jq -r .fixtures_root "$RESULTS/$RUN_ID/manifest.json")" = "$ROOT" ]
}

@test "run-eval: refuses a TMPDIR inside the fixture root" {
    make_split_root
    mkdir -p "$ROOT/tmp"
    TMPDIR="$ROOT/tmp" run_eval --fixtures "$ROOT" --all --approach code-review --reps 1
    [ "$status" -ne 0 ]
    [ "$(call_count)" -eq 0 ]
}

@test "run-eval: --benchmark takes a list" {
    run_eval --benchmark breaking-changes,unsafe-api --approach code-review --reps 1
    [ "$status" -eq 0 ]
    jq -e '.benchmarks == ["breaking-changes", "unsafe-api"]' "$RESULTS/$RUN_ID/manifest.json"

    local list
    for list in "unsafe-api,unsafe-api" "unsafe-api,no-such-fixture"; do
        run_eval --benchmark "$list" --approach code-review --reps 1
        [ "$status" -ne 0 ]
    done
    [ "$(call_count)" -eq 2 ]
}

@test "run-eval: --split picks the fixtures, and no output names a held-out one" {
    make_split_root
    export STUB_FAIL_CALL=1
    run_eval --fixtures "$ROOT" --all --split holdout --approach code-review --reps 1
    [ "$status" -ne 0 ]
    [ "$(call_count)" -eq 2 ]
    refute grep -q hidden <<< "$output"
    [[ "$output" == *"1 of 2 review(s) failed"* ]]
    jq -e '.split == "holdout" and .benchmarks == ["hidden-bug-01", "hidden-bug-02"]' "$RESULTS/$RUN_ID/manifest.json"
    grep -q "hidden-bug-01" "$RESULTS/$RUN_ID/held-out.log"

    unset STUB_FAIL_CALL
    run_eval --fixtures "$ROOT" --all --split all --approach code-review --reps 1
    [ "$status" -eq 0 ]
    [ "$(call_count)" -eq 6 ]
    refute grep -q hidden <<< "$output"
    [[ "$output" == *"Benchmarks: crafted-01, crafted-02 and 2 held-out"* ]]
}

@test "run-eval: a held-out fixture cannot be run on its own" {
    make_split_root
    local args
    for args in "--benchmark hidden-bug-01" "--benchmark hidden-bug-01 --split all" "--category cases --split holdout" "--sample --split all" "--all --split other"; do
        # shellcheck disable=SC2086
        run_eval --fixtures "$ROOT" $args --approach code-review --reps 1
        [ "$status" -ne 0 ]
        refute grep -q hidden <<< "$output"
    done
    [ "$(call_count)" -eq 0 ]
}

@test "run-eval: refuses a root with an invalid fixture without naming a held-out one" {
    make_split_root
    jq '.kind = "healthy"' "$ROOT/cases/hidden-bug-01/metadata.json" > "$TEST_TMP/m" && cp "$TEST_TMP/m" "$ROOT/cases/hidden-bug-01/metadata.json"
    jq 'del(.origin)' "$ROOT/cases/crafted-01/metadata.json" > "$TEST_TMP/m" && cp "$TEST_TMP/m" "$ROOT/cases/crafted-01/metadata.json"
    echo "{broken" > "$ROOT/cases/hidden-bug-02/metadata.json"
    run_eval --fixtures "$ROOT" --all --approach code-review --reps 1
    [ "$status" -ne 0 ]
    [ "$(call_count)" -eq 0 ]
    [[ "$output" == *"crafted-01"*"origin"* ]]
    [ "$(grep -c "a held-out fixture: a bug fixture needs expected findings" <<< "$output")" -eq 1 ]
    [ "$(grep -c "a held-out fixture: kind is not one of" <<< "$output")" -eq 1 ]
    refute grep -q hidden <<< "$output"
}
