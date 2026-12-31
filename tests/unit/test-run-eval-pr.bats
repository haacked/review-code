#!/usr/bin/env bats
# A PR fixture is reviewed in a clone whose history stops at the fixture's pins.
# A local bare repo stands in for GitHub. Its history goes on past the pins: a
# PR commit after source_sha, and a fix for the PR's bug on main.

load ../helpers/eval-harness

setup_file() {
    FILE_DIR="$(cd "$(mktemp -d)" && pwd -P)"
    UPSTREAM="$FILE_DIR/upstream.git"
    STORE="$FILE_DIR/full-clone"
    BENCHMARKS="$FILE_DIR/benchmarks"

    git init --quiet --bare -b main "$UPSTREAM"
    git -C "$UPSTREAM" config uploadpack.allowAnySHA1InWant true
    git init --quiet -b main "$STORE"
    git -C "$STORE" config commit.gpgsign false
    git -C "$STORE" config user.email "test@example.com"
    git -C "$STORE" config user.name "Test User"
    git -C "$STORE" remote add origin "$UPSTREAM"

    commit() {
        printf '%s\n' "$2" > "$STORE/$1"
        git -C "$STORE" add -A
        git -C "$STORE" commit --quiet -m "$2"
        git -C "$STORE" rev-parse HEAD
    }
    commit README.md "first" > /dev/null
    BASE=$(commit README.md "base")
    git -C "$STORE" checkout --quiet -b pr
    SOURCE=$(commit calc.py "the bug")
    AFTER=$(commit calc.py "address review")
    git -C "$STORE" push --quiet origin "HEAD:refs/pull/7/head"
    git -C "$STORE" checkout --quiet main
    git -C "$STORE" merge --quiet --squash pr 2> /dev/null
    git -C "$STORE" commit --quiet -m "merge the PR (#7)"
    FIX=$(commit calc.py "fix the bug from #7")
    git -C "$STORE" tag v1
    git -C "$STORE" push --quiet origin main v1

    mkdir -p "$BENCHMARKS/acme/pinned"
    git -C "$STORE" diff "$BASE" "$SOURCE" > "$BENCHMARKS/acme/pinned/diff.patch"
    echo "This PR adds the bug." > "$BENCHMARKS/acme/pinned/pr-body.md"
    echo '{"expected_findings": []}' > "$BENCHMARKS/acme/pinned/answer-key.json"
    jq -n --arg source "$SOURCE" --arg base "$BASE" '{
        id: "pinned", name: "Names the bug", source_url: "https://github.com/Acme/Widgets/pull/7",
        frozen_diff: true, source_sha: $source, base_sha: $base,
        kind: "healthy", origin: "handwritten", split: "tune"
    }' > "$BENCHMARKS/acme/pinned/metadata.json"
    jq -n '{version: 1, benchmarks: [{id: "pinned", category: "acme"}]}' > "$BENCHMARKS/registry.json"

    export FILE_DIR UPSTREAM STORE BENCHMARKS BASE SOURCE AFTER FIX
}

teardown_file() {
    rm -rf "$FILE_DIR"
}

setup() {
    setup_eval_harness
    export EVAL_BENCHMARKS_DIR="$TEST_TMP/benchmarks"
    cp -R "$BENCHMARKS" "$EVAL_BENCHMARKS_DIR"
    export EVAL_PIN_CACHE="$TEST_TMP/pin-cache"
    export EVAL_PIN_REMOTE="$UPSTREAM"
    export EVAL_OBJECT_STORE="$STORE"
}

teardown() {
    teardown_eval_harness
}

# Fails when the repo has any commit, ref, or object source that leads past the
# pins. A search that needs no SHA reads every object, so refs are not enough.
# Args: $1 = repo
assert_history_stops_at_pins() {
    local repo="$1" sha
    [ "$(git -C "$repo" cat-file --batch-all-objects --batch-check='%(objecttype) %(objectname)' | sed -n 's/^commit //p' | sort)" \
        = "$(git -C "$repo" rev-list "$BASE" "$SOURCE" | sort)" ]
    [ "$(git -C "$repo" for-each-ref --format='%(objectname)' | sort -u)" = "$(printf '%s\n' "$BASE" "$SOURCE" | sort)" ]
    for sha in "$AFTER" "$FIX"; do
        refute git -C "$repo" cat-file -e "$sha" 2> /dev/null
        refute grep -q "$sha" <<< "$(git -C "$repo" rev-list --all --reflog)"
    done
    [ -z "$(git -C "$repo" fsck --lost-found 2> /dev/null)" ]
    [ ! -e "$(git -C "$repo" rev-parse --absolute-git-dir)/objects/info/alternates" ]
}

@test "run-eval pr: the clone and its origin hold nothing past the pins" {
    run_eval --benchmark pinned --approach skill,code-review --reps 1
    [ "$status" -eq 0 ]

    local call
    for call in 1 2; do
        assert_history_stops_at_pins "$STUB_LOG/$call/work/repo"
        assert_history_stops_at_pins "$STUB_LOG/$call/work/origin.git"
        [ "$(git -C "$STUB_LOG/$call/work/origin.git" for-each-ref --format='%(refname) %(objectname)')" \
            = "refs/heads/master $BASE"$'\n'"refs/pull/7/head $SOURCE" ]
        [ "$(git -C "$STUB_LOG/$call/work/repo" rev-parse HEAD)" = "$SOURCE" ]
        [ "$(git -C "$STUB_LOG/$call/work/repo" rev-parse origin/HEAD)" = "$BASE" ]
    done
}

@test "run-eval pr: the clone is the same without an object store" {
    unset EVAL_OBJECT_STORE
    run_eval --benchmark pinned --approach code-review --reps 1
    [ "$status" -eq 0 ]
    assert_history_stops_at_pins "$STUB_LOG/1/work/repo"
}

@test "run-eval pr: a fetch of everything origin has brings in nothing past the pins" {
    run_eval --benchmark pinned --approach skill --reps 1
    local work="$STUB_LOG/1/work"
    git -C "$work/repo" remote set-url origin "$work/origin.git"
    git -C "$work/repo" fetch --quiet --tags origin '+refs/*:refs/everything/*'
    assert_history_stops_at_pins "$work/repo"
}

@test "run-eval pr: the reviewer runs in the clone, outside the checkout, with no answer key in reach" {
    run_eval --benchmark pinned --approach skill,code-review --reps 1
    [ "$status" -eq 0 ]

    local call
    for call in 1 2; do
        [[ "$(cat "$STUB_LOG/$call/cwd")" == "$TMPDIR/review-eval."*/repo ]]
        [ -z "$(find "$STUB_LOG/$call/work" -name answer-key.json)" ]
        # This test file's own variables name the paths the search looks for.
        sed -i.bak -E '/^(FILE_DIR|UPSTREAM|STORE|BENCHMARKS)=/d' "$STUB_LOG/$call/env"
        # No path in the environment, the prompt, or any file leads back to the
        # fixture, the full clone, or the pin cache.
        refute grep -rqF -e "$EVAL_BENCHMARKS_DIR" -e "$STORE" -e "$EVAL_PIN_CACHE" -e "$UPSTREAM" \
            "$STUB_LOG/$call/work" "$STUB_LOG/$call/env" "$STUB_LOG/$call/args"
    done
}

@test "run-eval pr: both reviewers get the pinned change" {
    run_eval --benchmark pinned --approach skill,code-review --reps 1
    [ "$status" -eq 0 ]

    grep -qE "/review-code https://github.com/Acme/Widgets/pull/7 --force$" "$STUB_LOG/1/args"
    grep -qxF "REVIEW_CODE_PR_SHA=$SOURCE" "$STUB_LOG/1/env"
    local frozen
    frozen=$(sed -n 's/^REVIEW_CODE_FROZEN_DIFF=//p' "$STUB_LOG/1/env")
    cmp "$STUB_LOG/1/work/${frozen#"$(dirname "$(cat "$STUB_LOG/1/cwd")")/"}" "$EVAL_BENCHMARKS_DIR/acme/pinned/diff.patch"

    [ "$(sed -n 2p "$STUB_LOG/2/args")" = "/code-review high $BASE...$SOURCE" ]
}

@test "run-eval pr: no reviewer gets the PR description" {
    run_eval --benchmark pinned --approach skill,code-review,baseline --reps 1
    [ "$status" -eq 0 ]

    local body
    body=$(sed -n 's/^REVIEW_CODE_FROZEN_PR_BODY=//p' "$STUB_LOG/1/env")
    body="$STUB_LOG/1/work/${body#"$(dirname "$(cat "$STUB_LOG/1/cwd")")/"}"
    [ -f "$body" ]
    [ ! -s "$body" ]
    refute grep -rqF -e "This PR adds the bug" -e "Names the bug" "$STUB_LOG"/*/args "$STUB_LOG"/*/work
}

@test "run-eval pr: review-code provisions its worktree from the clone and gains nothing past the pins" {
    run_eval --benchmark pinned --approach skill --reps 1
    [ "$status" -eq 0 ]

    # The harness deleted the real work directory, so point the copy at itself.
    local original work="$STUB_LOG/1/work"
    original=$(dirname "$(cat "$STUB_LOG/1/cwd")")
    git -C "$work/repo" remote set-url origin "$work/origin.git"
    sed -i.bak "s|$original|$work|" "$work/config/repos.conf"

    local clone
    clone=$(REVIEW_CODE_CONFIG_DIR="$work/config" bash -c \
        "source '$PROJECT_ROOT/skills/review-code/scripts/helpers/repos-config.sh'; resolve_local_clone acme widgets")
    [ "$clone" = "$work/repo" ]

    export REVIEW_CODE_WORKTREE_DIR="$work/state/worktrees" REVIEW_CODE_PR_SHA="$SOURCE"
    local json
    json=$("$PROJECT_ROOT/skills/review-code/scripts/pr-worktree.sh" provision acme widgets 7 "$clone" 2> /dev/null)
    [ "$(git -C "$(jq -r .worktree_path <<< "$json")" rev-parse HEAD)" = "$SOURCE" ]
    assert_history_stops_at_pins "$work/repo"
}

@test "run-eval pr: a fixture without both pins or a diff is refused before any review runs" {
    local meta="$EVAL_BENCHMARKS_DIR/acme/pinned/metadata.json" field
    for field in source_sha base_sha; do
        jq "del(.$field)" "$BENCHMARKS/acme/pinned/metadata.json" > "$meta"
        run_eval --benchmark pinned --approach skill --reps 1
        [ "$status" -ne 0 ]
        [[ "$output" == *"needs source_sha, base_sha, and diff.patch"* ]]
    done
    cp "$BENCHMARKS/acme/pinned/metadata.json" "$meta"
    rm "$EVAL_BENCHMARKS_DIR/acme/pinned/diff.patch"
    run_eval --benchmark pinned --approach skill --reps 1
    [ "$status" -ne 0 ]
    [ "$(call_count)" -eq 0 ]
}

@test "run-eval pr: a pin that cannot be fetched is refused before any review runs" {
    local meta="$EVAL_BENCHMARKS_DIR/acme/pinned/metadata.json"
    jq '.source_sha = "1111111111111111111111111111111111111111"' "$BENCHMARKS/acme/pinned/metadata.json" > "$meta"
    run_eval --benchmark pinned --approach skill,code-review --reps 2
    [ "$status" -ne 0 ]
    [ "$(call_count)" -eq 0 ]
    [ -z "$(ls -A "$TMPDIR")" ]
}
