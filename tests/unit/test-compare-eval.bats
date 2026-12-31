#!/usr/bin/env bats
# compare-eval.py and calibrate-compare.py on synthetic scores. No test here
# makes a model call or a review.

load ../helpers/eval-harness
load ../helpers/stub-matcher

setup_file() {
    find_python
    export PATH="$PYTHON_DIR:$PATH"
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    export PROJECT_ROOT
    export SETS="$BATS_FILE_TMPDIR"
    synthetic root "$SETS/root" --bugs 13 --healthy 12 --crafted 8 --hidden-bugs 7 --hidden-healthy 8
    synthetic run "$SETS/middling" --root "$SETS/root"
    synthetic run "$SETS/strong" --root "$SETS/root" --skill strong
    synthetic run "$SETS/weak" --root "$SETS/root" --skill weak
}

setup() {
    ROOT="$BATS_TEST_TMPDIR/root"
    A="$BATS_TEST_TMPDIR/run-a"
    B="$BATS_TEST_TMPDIR/run-b"
}

synthetic() {
    "$PROJECT_ROOT/tests/helpers/synthetic-eval.py" "$@"
}

# Copy the root and two runs, so that a test can change them.
# Args: $1 = run A's skill, $2 = run B's skill
copy_runs() {
    cp -R "$SETS/root" "$ROOT"
    cp -R "$SETS/$1" "$A"
    cp -R "$SETS/$2" "$B"
    local dir
    for dir in "$A" "$B"; do
        edit "$dir/manifest.json" --arg root "$ROOT" '.fixtures_root = $root'
    done
}

# Args: $1 = JSON file, remaining = jq arguments
edit() {
    local file="$1"
    shift
    jq "$@" "$file" > "$file.new" && mv "$file.new" "$file"
}

# Every run of compare checks that no held-out id is in its output.
compare() {
    run "$PROJECT_ROOT/evals/scripts/compare-eval.py" "$@" --resamples 1000
    refute grep -qi hidden <<< "$output"
}

# Args: $1 = the split's heading, $2 = metric label
# Outputs: the metric's verdict
verdict() {
    awk -v heading="$1" -v label="$2" '
        /^(Tune|Held-out) fixtures/ { inside = index($0, heading) == 1 }
        inside && index($0, label "  ") == 1' <<< "$output" | grep -oE '(better|worse|within noise|withheld)$'
}

# Args: $1 = the split's heading
# Outputs: how many metrics got each verdict
verdicts() {
    awk -v heading="$1" '/^(Tune|Held-out) fixtures/ { inside = index($0, heading) == 1 } inside' <<< "$output" \
        | grep -oE '(better|worse|within noise|withheld)$' | sort | uniq -c | sed 's/^ *//'
}

@test "compare: identical runs are within noise on every metric" {
    compare "$SETS/middling" "$SETS/middling"
    [ "$status" -eq 0 ]
    [ "$(verdicts Tune)" = "13 within noise" ]
    [[ "$(verdicts Held-out)" == *" within noise" ]]
    [[ "$output" == *"cannot tell"* ]]
}

@test "compare: a large difference is better, and the swapped runs are worse" {
    compare "$SETS/weak" "$SETS/strong"
    [ "$status" -eq 0 ]
    [ "$(verdicts Tune)" = "13 better" ]
    [ "$(verdict Held-out "Bug recall, important")" = better ]

    compare "$SETS/strong" "$SETS/weak"
    [ "$status" -eq 0 ]
    [ "$(verdicts Tune)" = "13 worse" ]
    [ "$(verdict Held-out "Healthy noise, important")" = worse ]
}

@test "compare: prints the same report twice, and a different seed changes the interval" {
    compare "$SETS/middling" "$SETS/strong"
    local first="$output"
    compare "$SETS/middling" "$SETS/strong"
    [ "$output" = "$first" ]
    compare "$SETS/middling" "$SETS/strong" --seed 99
    [ "$output" != "$first" ]
}

# Replace every repetition's caught findings on the tune bug fixtures.
# Args: $1 = run, $2 = jq expression for whether rep $rep of fixture $n catches
set_catches() {
    local n rep dir
    for n in $(seq 1 13); do
        for rep in 1 2 3; do
            dir="$1/bug-$(printf %02d "$n")/rep-$rep"
            edit "$dir/score.json" --argjson n "$n" --argjson rep "$rep" "
                (if $2 then [\"finding-0\"] else [] end) as \$caught
                | .matching.recall = {findings_caught: \$caught, findings_caught_important: \$caught}"
        done
    done
}

@test "compare: within noise when the bootstrap and the sign test disagree" {
    # B gains 5 fixtures and loses none, in every repetition. The bootstrap
    # interval excludes 0. The sign test's p is 0.0625.
    copy_runs middling middling
    set_catches "$A" 'false'
    set_catches "$B" '$n <= 5'
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    [ "$(verdict Tune "Bug recall, important")" = "within noise" ]
    grep -E '^Bug recall, important  .* 0\.062 ' <<< "$output" | grep -qE '\+[0-9]+% to \+[0-9]+%'

    # A sixth fixture brings p to 0.031.
    set_catches "$B" '$n <= 6'
    compare "$A" "$B"
    [ "$(verdict Tune "Bug recall, important")" = better ]
}

@test "compare: resampled votes alone do not make a verdict" {
    # Both sides catch every finding by majority. Resampling loses the majority
    # only on the side that misses once.
    copy_runs middling middling
    set_catches "$A" 'true'
    set_catches "$B" '$rep > 1'
    compare "$A" "$B"
    [ "$(verdict Tune "Bug recall, important")" = "within noise" ]
    grep -qE '^Bug recall, important  .* 100% .* 100% .* 0 of 13' <<< "$output"
}

@test "compare: fewer than six fixtures never get a verdict" {
    local name dir
    for name in five six; do
        dir="$BATS_TEST_TMPDIR/$name"
        synthetic root "$dir/root" --healthy "$([[ "$name" == five ]] && echo 5 || echo 6)"
        synthetic run "$dir/weak" --root "$dir/root" --skill weak
        synthetic run "$dir/strong" --root "$dir/root" --skill strong
    done
    compare "$BATS_TEST_TMPDIR/five/weak" "$BATS_TEST_TMPDIR/five/strong"
    [ "$status" -eq 0 ]
    [ "$(verdict Tune "Healthy noise, important")" = "within noise" ]
    [[ "$output" == *"fewer than 6 fixtures"* ]]
    # There is no bug fixture, so recall is not a zero.
    grep -qE '^Bug recall, important +no fixtures$' <<< "$output"

    compare "$BATS_TEST_TMPDIR/six/weak" "$BATS_TEST_TMPDIR/six/strong"
    [ "$(verdict Tune "Healthy noise, important")" = better ]
}

@test "compare: an unpaired fixture is dropped and listed, and a held-out one is counted" {
    copy_runs middling strong
    edit "$B/manifest.json" '.benchmarks -= ["bug-03", "hidden-bug-02", "hidden-healthy-01"]'
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Only in run A: bug-03 and 2 held-out"* ]]
    [[ "$output" == *"Only in run B: none"* ]]
    grep -qE '^Bug recall, important +12 ' <<< "$output"
}

@test "compare: a missing repetition drops the fixture from both sides and is not a miss" {
    copy_runs strong strong
    local rep
    for rep in 1 2; do
        rm "$B/bug-05/rep-$rep/score.json" "$B/hidden-bug-03/rep-$rep/score.json"
    done
    rm "$A/healthy-01/rep-2/score.json"
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Dropped, 3 fixtures: bug-05, healthy-01 and 1 held-out"* ]]
    [[ "$output" == *"run A has no score for 1 of its "*"run B for 4 of its "* ]]
    grep -qE '^Bug recall, important +12 +100% +100% ' <<< "$output"
}

@test "compare: a fixture that changed between the runs is dropped and listed" {
    copy_runs middling middling
    edit "$B/manifest.json" '.fixture_sha256["bug-01"] = "other" | .fixture_sha256["hidden-bug-01"] = "other"'
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Changed between the runs: bug-01 and 1 held-out"* ]]
    grep -qE '^Bug recall, important +12 ' <<< "$output"
}

@test "compare: a fixture with no readable split is held out" {
    copy_runs middling middling
    echo "{broken" > "$ROOT/cases/bug-01/metadata.json"
    edit "$ROOT/cases/bug-02/metadata.json" 'del(.split)'
    edit "$ROOT/registry.json" '.benchmarks |= map(select(.id != "bug-04"))'
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    refute grep -qE 'bug-0[124]' <<< "$output"
    [[ "$output" == *"Not usable in the fixture root: 3 held-out"* ]]
}

@test "compare: shows the settings that differ between the runs" {
    compare "$SETS/middling" "$SETS/strong"
    [[ "$output" == *"Reviewer settings: the same in both runs"* ]]
    refute grep -q "reviewers differ" <<< "$output"

    copy_runs middling middling
    edit "$B/manifest.json" '.session_effort = "xhigh" | .models = ["reviewer", "helper"]'
    compare "$A" "$B"
    grep -qE 'session_effort +high +xhigh' <<< "$output"
    grep -qE 'models +reviewer +helper, reviewer' <<< "$output"
    refute grep -q 'cli_version' <<< "$output"
    [[ "$output" == *"The reviewers differ."* ]]

    # The checkout can differ while the installed reviewer is the same.
    edit "$B/manifest.json" '.session_effort = "high" | .models = ["reviewer"] | .git_sha = "def"'
    compare "$A" "$B"
    grep -qE 'git_sha +abc +def' <<< "$output"
    refute grep -q "reviewers differ" <<< "$output"
}

@test "compare: refuses runs that differ in root, repetitions, or matcher" {
    local file change message
    copy_runs middling middling
    while IFS='|' read -r file change message; do
        cp "$B/$file" "$BATS_TEST_TMPDIR/original"
        edit "$B/$file" "$change"
        compare "$A" "$B"
        [ "$status" -ne 0 ]
        [[ "$output" == *"$message"* ]]
        refute grep -q 'within noise' <<< "$output"
        cp "$BATS_TEST_TMPDIR/original" "$B/$file"
    done << 'CASES'
manifest.json|.fixtures_root = "/elsewhere"|different fixture roots
manifest.json|.reps = 2|different repetition counts
manifest.json|del(.fixtures_root)|does not record fixtures_root
manifest.json|del(.fixture_sha256)|does not record fixture_sha256
bug-02/rep-1/score.json|.matching.model = "other"|matcher model
bug-02/rep-1/score.json|.matching.models = ["judge-2"]|Delete every match-call.json
hidden-bug-02/rep-1/score.json|.matching.scorer_sha256 = "other"|matcher prompt or the scoring code
bug-02/rep-1/score.json|.matching = null|scored without the matcher
hidden-bug-02/rep-1/score.json|.matching.answer_key_sha256 = "other"|answer key
CASES
}

@test "compare: refuses findings that different models extracted" {
    copy_runs middling middling
    edit "$A/healthy-01/rep-1/score.json" '.findings.extraction_models = ["judge-1"]'
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    edit "$B/healthy-01/rep-1/score.json" '.findings.extraction_models = ["judge-2"]'
    compare "$A" "$B"
    [ "$status" -ne 0 ]
    [[ "$output" == *"extraction-call.json"* ]]
}

@test "compare: refuses too few resamples for an interval" {
    run "$PROJECT_ROOT/evals/scripts/compare-eval.py" "$SETS/middling" "$SETS/strong" --resamples 0
    [ "$status" -ne 0 ]
    [[ "$output" == *"at least 100"* ]]
}

@test "compare: refuses scores from before an answer key changed" {
    copy_runs middling middling
    local id
    for id in bug-02 hidden-bug-02; do
        edit "$ROOT/cases/$id/answer-key.json" '.known_issues = [{id: "k", description: "Real."}]'
    done
    compare "$A" "$B"
    [ "$status" -ne 0 ]
    [[ "$output" == *"answer key"*"bug-02 and 1 held-out"* ]]
    [[ "$output" == *"score-eval.sh"* ]]
}

@test "compare: no error names a held-out fixture" {
    copy_runs middling middling
    echo "{broken" > "$A/hidden-bug-01/rep-1/score.json"
    compare "$A" "$B"
    [ "$status" -ne 0 ]

    cp "$SETS/middling/hidden-bug-01/rep-1/score.json" "$A/hidden-bug-01/rep-1/score.json"
    echo "[]" > "$B/hidden-bug-01/rep-1/score.json"
    compare "$A" "$B"
    [ "$status" -ne 0 ]

    echo '{"matching": {}}' > "$B/hidden-bug-01/rep-1/score.json"
    compare "$A" "$B"
    [ "$status" -ne 0 ]

    rm -rf "$B/hidden-bug-01/rep-1/score.json"
    mkdir "$B/hidden-bug-01/rep-1/score.json"
    compare "$A" "$B"
    [ "$status" -ne 0 ]

    # A broken answer key makes the fixture unusable.
    rm -rf "$ROOT" "$A" "$B"
    copy_runs middling middling
    echo "{broken" > "$ROOT/cases/hidden-bug-01/answer-key.json"
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Not usable in the fixture root: 1 held-out"* ]]
}

@test "compare: withholds held-out totals when the set has fewer than 20 bug fixtures" {
    local dir="$BATS_TEST_TMPDIR/small"
    synthetic root "$dir/root" --bugs 12 --hidden-bugs 7 --hidden-healthy 7
    synthetic run "$dir/a" --root "$dir/root" --skill weak
    synthetic run "$dir/b" --root "$dir/root" --skill strong
    compare "$dir/a" "$dir/b"
    [ "$status" -eq 0 ]
    [[ "$output" == *"withheld: the set has 19 bug fixtures, and 20 are needed"* ]]
    [ -z "$(verdict Held-out "Bug recall, important")" ]
    [ -z "$(verdict Held-out "Healthy noise, important")" ]
}

@test "compare: withholds a held-out total over fewer than six fixtures" {
    copy_runs middling strong
    edit "$A/manifest.json" '.benchmarks -= ["hidden-bug-01", "hidden-bug-02"]'
    compare "$A" "$B"
    [ "$status" -eq 0 ]
    [ "$(verdict Held-out "Bug recall, important")" = withheld ]
    refute grep -qE '^Bug recall, important +5 ' <<< "$output"
    [ -n "$(verdict Held-out "Healthy noise, important")" ]
}

@test "compare: takes run ids, and names a run that does not exist" {
    setup_eval_harness
    cp -R "$SETS/middling" "$RESULTS/run-a"
    run "$HARNESS/evals/scripts/compare-eval.py" run-a run-a --resamples 100
    [ "$status" -eq 0 ]
    run "$HARNESS/evals/scripts/compare-eval.py" run-a run-z
    [ "$status" -ne 0 ]
    [[ "$output" == *"no run run-z"* ]]
    teardown_eval_harness
}

@test "compare: reads what run-eval and score-eval write" {
    setup_eval_harness
    write_stub_matcher
    sed -i.bak 's/result="stub finding ${n}"/result='"'"'[{"file":"a.sh","line":1,"summary":"E1","failure_scenario":"x","severity":"important"},{"file":"b.sh","line":1,"summary":"T1 other","failure_scenario":"x","severity":"nit"}]'"'"'/' "$TEST_TMP/bin/claude"
    run_eval --benchmark breaking-changes,shell-script-issues --approach code-review --reps 1
    [ "$status" -eq 0 ]
    local first="$RUN_ID"
    mv "$RESULTS/$first" "$RESULTS/first"
    run_eval --benchmark breaking-changes,shell-script-issues --approach code-review --reps 1
    [ "$status" -eq 0 ]
    local id
    for id in first "$RUN_ID"; do
        run "$HARNESS/evals/scripts/score-eval.sh" "$id"
        [ "$status" -eq 0 ]
    done
    run "$HARNESS/evals/scripts/compare-eval.py" first "$RUN_ID"
    [ "$status" -eq 0 ]
    grep -qE '^Hand-written recall, any severity +2 +2[0-9]% ' <<< "$output"
    grep -qE '^Cost +2 +\$1\.25 +\$1\.25 ' <<< "$output"
    grep -qE '^Trap hits +[12] +1\.00 ' <<< "$output"
    grep -qE '^Unmatched findings +2 +1\.00 ' <<< "$output"
    teardown_eval_harness
}

@test "calibrate: identical simulated reviewers rarely get a verdict" {
    # 5% is the method's nominal rate. 150 pairs put the 99.9% limit near 11%.
    run "$PROJECT_ROOT/evals/scripts/calibrate-compare.py" --pairs 150 --resamples 300 --sizes 7
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -cE '[0-9.]+%' <<< "$output")" -ge 8 ]
}
