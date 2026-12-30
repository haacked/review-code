#!/usr/bin/env bats
# score-eval.sh and report.sh read the rep-<k>/ layout that run-eval.sh writes.

load ../helpers/eval-harness
load ../helpers/stub-matcher

setup_file() {
    find_python
}

setup() {
    setup_eval_harness
    write_stub_matcher
    HISTORY="$HARNESS/evals/history/scores.jsonl"
}

teardown() {
    teardown_eval_harness
}

# Args: $1 = run id, $2 = approach, $3 = reps (none for a run from before
#       repetitions)
make_run() {
    mkdir -p "$RESULTS/$1/shell-script-issues"
    jq -n --arg approach "$2" --arg reps "${3:-}" '
        {approach: $approach, git_sha: "abc123", timestamp: "2026-12-29T00:00:00Z", benchmarks: ["shell-script-issues"]}
        + (if $reps == "" then {} else {reps: ($reps | tonumber)} end)' \
        > "$RESULTS/$1/manifest.json"
}

# Args: $1 = directory, $2 = "hit" for a review that catches eval-command-injection,
#       "miss" for one that catches nothing
write_review() {
    mkdir -p "$1"
    local line=23 text="eval on untrusted input"
    [[ "$2" == "hit" ]] || { line=900; text="nothing relevant"; }
    printf '## Security Review\n\n#### `scripts/deploy.sh:%s`\n\n%s\n\nLocation: scripts/deploy.sh:%s | Confidence: 90%%\n' \
        "$line" "$text" "$line" > "$1/review.md"
}

score() {
    run "$HARNESS/evals/scripts/score-eval.sh" "$@" --no-llm
}

@test "score-eval: scores every repetition on its own" {
    make_run run-a skill 2
    write_review "$RESULTS/run-a/shell-script-issues/rep-1" hit
    write_review "$RESULTS/run-a/shell-script-issues/rep-2" miss
    score run-a
    [ "$status" -eq 0 ]

    jq -e '.rep == 1 and (.pattern_matching.recall.findings_caught | index("eval-command-injection"))' \
        "$RESULTS/run-a/shell-script-issues/rep-1/score.json"
    jq -e '.rep == 2 and .pattern_matching.recall.findings_caught == []' \
        "$RESULTS/run-a/shell-script-issues/rep-2/score.json"
    [ "$(jq -s -c '[.[] | [.benchmark_id, .rep]]' "$HISTORY")" = '[["shell-script-issues",1],["shell-script-issues",2]]' ]
}

@test "score-eval: a repetition without a review is reported, left out, and fails the command" {
    make_run run-a skill 2
    mkdir -p "$RESULTS/run-a/shell-script-issues/rep-1"
    write_review "$RESULTS/run-a/shell-script-issues/rep-2" hit
    score run-a
    [ "$status" -ne 0 ]
    [[ "$output" == *"rep-1"* ]]
    [ "$(jq -s length "$HISTORY")" -eq 1 ]
}

@test "score-eval: fails for repetitions and benchmarks that never got a directory" {
    make_run run-a skill 3
    write_review "$RESULTS/run-a/shell-script-issues/rep-1" hit
    score run-a
    [ "$status" -ne 0 ]
    [[ "$output" == *"2 review(s) could not be scored"* ]]

    score run-a breaking-changes
    [ "$status" -ne 0 ]
    make_run run-old skill
    score run-old breaking-changes
    [ "$status" -ne 0 ]
}

@test "score-eval: still scores a run from before repetitions" {
    make_run run-old skill
    write_review "$RESULTS/run-old/shell-script-issues" hit
    score run-old shell-script-issues
    [ "$status" -eq 0 ]
    jq -e '.rep == 1' "$RESULTS/run-old/shell-script-issues/score.json"
}

# Args: $1 = directory, remaining = finding texts. The stub matcher matches a text
#       that holds "E<n>" to expected finding <n>. "!" makes a finding important.
write_code_review() {
    local dir="$1"
    shift
    mkdir -p "$dir"
    jq -n '[$ARGS.positional[] | {
        file: "scripts/deploy.sh", line: 23, summary: ltrimstr("!"), failure_scenario: "It breaks.",
        severity: (if startswith("!") then "important" else "nit" end)
    }]' --args "$@" > "$dir/review.md"
}

score_with_matcher() {
    run "$HARNESS/evals/scripts/score-eval.sh" "$@" --no-judges
}

REPS_DIR=evals/results/run-b/shell-script-issues

# Args: $1 = jq filter over the fixture's score
fixture_score() {
    jq -e "$1" "$HARNESS/$REPS_DIR/score.json"
}

@test "score-eval: scores a code-review run by keyword without the LLM" {
    make_run run-b code-review 1
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "eval on untrusted input"
    score run-b
    [ "$status" -eq 0 ]
    jq -e '.approach == "code-review" and .matching == null and .matcher_disagreements == null
        and (.pattern_matching.recall.findings_caught | index("eval-command-injection"))
        and .pattern_matching.clean_area_violations == null and .composite_score == null' \
        "$HARNESS/$REPS_DIR/rep-1/score.json"
    [ "$(matcher_calls)" -eq 0 ]
    [ ! -e "$HARNESS/$REPS_DIR/score.json" ]
}

@test "score-eval: the matcher's result is the score, and keyword disagreements are listed" {
    make_run run-b code-review 1
    # The keywords catch the first finding, and the stub matcher does not.
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "eval on untrusted input" "!E3 other words" "T1"
    score_with_matcher run-b --matcher-model judge
    [ "$status" -eq 0 ]
    local rep="$HARNESS/$REPS_DIR/rep-1/score.json" third
    third=$(jq -r '.expected_findings[2].id' "$PROJECT_ROOT/evals/benchmarks/crafted/shell-script-issues/answer-key.json")
    jq -e --arg third "$third" '
        .matching.recall.findings_caught == [$third]
        and .matching.recall.findings_caught_important == [$third]
        and (.matching.recall.findings_missed | length) == 4
        and .matching.precision == {true_positives: 1, false_positives: 1, traps_triggered: .matching.precision.traps_triggered, ratio: 0.5}
        and .matching.model == "judge" and .matching.cost_usd == 0.02
        and .findings == {source: "json", fallback: false, total: 3, important: 1, without_severity: 0, unmatched: 1}' "$rep"
    jq -e '.matcher_disagreements | any(.id == "eval-command-injection" and .keyword and (.matcher | not) and .reason == "Stub reason.")' "$rep"
    [ "$(matcher_calls)" -eq 1 ]
}

@test "score-eval: no judge reads a code-review run" {
    make_run run-b code-review 1
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1"
    run "$HARNESS/evals/scripts/score-eval.sh" run-b
    [ "$status" -eq 0 ]
    [ "$(call_count)" -eq 0 ]
    [ "$(matcher_calls)" -eq 1 ]
}

@test "score-eval: a matcher that breaks its contract scores nothing" {
    make_run run-b code-review 1
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1"
    score_with_matcher run-b
    [ "$status" -eq 0 ]
    [ "$(jq -s length "$HISTORY")" -eq 1 ]

    STUB_REPLY="Finding 1 matches." score_with_matcher run-b --matcher-model other
    [ "$status" -ne 0 ]
    [[ "$output" == *"1 review(s) could not be scored"* ]]
    [ ! -e "$HARNESS/$REPS_DIR/rep-1/score.json" ]
    [ "$(jq -s length "$HISTORY")" -eq 1 ]
    # No repetition was scored, so nothing says whether the finding was caught.
    fixture_score '.reps_scored == [] and .reps_missing == [1] and (.expected_findings | all(.caught == null))'
    fixture_score '.recall.any.weighted == null and .disagreement_rate.any == null'
}

@test "score-eval: majority vote with one repetition" {
    make_run run-b code-review 1
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1" "!E2"
    score_with_matcher run-b
    fixture_score '[.expected_findings[].caught] == [true, true, false, false, false]'
    fixture_score '[.expected_findings[].caught_important] == [false, true, false, false, false]'
    fixture_score '.disagreement_rate == {any: null, important: null}'
}

@test "score-eval: majority vote with two repetitions needs both" {
    make_run run-b code-review 2
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1" "!E2" "!E3"
    write_code_review "$HARNESS/$REPS_DIR/rep-2" "!E2" "E3"
    score_with_matcher run-b
    [ "$status" -eq 0 ]
    fixture_score '[.expected_findings[].caught] == [false, true, true, false, false]'
    fixture_score '[.expected_findings[].caught_important] == [false, true, false, false, false]'
    fixture_score '.expected_findings[0].reps_caught == [1] and .expected_findings[2].reps_caught_important == [1]'
    fixture_score '.disagreement_rate == {any: 0.2, important: 0.2}'
}

@test "score-eval: majority vote with three repetitions needs two" {
    make_run run-b code-review 3
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "!E1" "E2"
    write_code_review "$HARNESS/$REPS_DIR/rep-2" "!E1"
    write_code_review "$HARNESS/$REPS_DIR/rep-3"
    score_with_matcher run-b
    [ "$status" -eq 0 ]
    fixture_score '[.expected_findings[].caught] == [true, false, false, false, false]'
    fixture_score '.reps_expected == 3 and .reps_scored == [1, 2, 3] and .reps_missing == []'
    fixture_score '.disagreement_rate == {any: 0.4, important: 0.2}'
    local weights
    weights=$(jq '[.expected_findings[].weight // 1] | .[0] / add' "$PROJECT_ROOT/evals/benchmarks/crafted/shell-script-issues/answer-key.json")
    jq -e --argjson want "$weights" '.recall.any | (.weighted - $want | fabs) < 0.001 and (.caught | length) == 1' \
        "$HARNESS/$REPS_DIR/score.json"
}

@test "score-eval: a missing repetition is reported and is not a miss" {
    make_run run-b code-review 2
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1"
    score_with_matcher run-b
    [ "$status" -ne 0 ]
    [[ "$output" == *"rep-2"* ]]
    # One of one is a majority. One of two would not be.
    fixture_score '.expected_findings[0].caught == true and .reps_expected == 2 and .reps_scored == [1] and .reps_missing == [2]'
}

@test "score-eval: a repetition that stops scoring loses its earlier score" {
    make_run run-b code-review 2
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1"
    write_code_review "$HARNESS/$REPS_DIR/rep-2" "E1"
    score_with_matcher run-b
    rm "$HARNESS/$REPS_DIR/rep-2/review.md"
    score_with_matcher run-b
    [ "$status" -ne 0 ]
    fixture_score '.reps_scored == [1] and .reps_missing == [2]'
}

@test "score-eval: no result of an earlier score outlives a failed one" {
    make_run run-b code-review 1
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1"
    score_with_matcher run-b
    [ -e "$HARNESS/$REPS_DIR/rep-1/match.json" ]
    rm "$HARNESS/$REPS_DIR/rep-1/review.md"
    score_with_matcher run-b
    [ "$status" -ne 0 ]
    [ ! -e "$HARNESS/$REPS_DIR/rep-1/match.json" ]
    [ ! -e "$HARNESS/$REPS_DIR/rep-1/findings.json" ]
}

@test "score-eval: a judge that reads stdin does not swallow the next repetitions" {
    printf '#!/bin/bash\ncat > /dev/null\necho "{\\"result\\": \\"{}\\"}"\n' > "$TEST_TMP/bin/claude"
    make_run run-a skill 3
    local rep
    for rep in 1 2 3; do
        write_review "$RESULTS/run-a/shell-script-issues/rep-$rep" hit
    done
    run "$HARNESS/evals/scripts/score-eval.sh" run-a <<< "terminal input"
    [ "$status" -eq 0 ]
    jq -e '.reps_scored == [1, 2, 3]' "$RESULTS/run-a/shell-script-issues/score.json"
}

@test "score-eval: a review nothing can parse fails instead of scoring zero" {
    make_run run-a skill 1
    mkdir -p "$RESULTS/run-a/shell-script-issues/rep-1"
    echo "I stopped early." > "$RESULTS/run-a/shell-script-issues/rep-1/review.md"
    score run-a
    [ "$status" -ne 0 ]
    [ ! -e "$HISTORY" ]
}

@test "score-eval: fixture scores stay out of the history" {
    make_run run-b code-review 2
    write_code_review "$HARNESS/$REPS_DIR/rep-1" "E1"
    write_code_review "$HARNESS/$REPS_DIR/rep-2" "E1"
    score_with_matcher run-b
    [ "$(jq -s -c 'map(.rep)' "$HISTORY")" = "[1,2]" ]
    run "$HARNESS/evals/scripts/report.sh"
    [ "$status" -eq 0 ]
    refute grep -q 'null\|error' <<< "$output"
    # The matcher's recall, not the keyword matcher's zero.
    grep -qE 'shell-script-issues +1 +abc123 +0?\.[1-9]' <<< "$output"
}

# Args: $1 = run id, $2 = approach, $3 = rep, $4 = composite score
add_score() {
    jq -nc --arg run "$1" --arg approach "$2" --argjson rep "$3" --argjson score "$4" '{
        run_id: $run, approach: $approach, benchmark_id: "shell-script-issues", rep: $rep, git_sha: "abc123",
        pattern_matching: {recall: {weighted: $score}, precision: {ratio: $score}},
        llm_judge: {overall_quality: 0}, readability: {mean: 0, count: 0}, composite_score: $score
    }' >> "$HISTORY"
}

@test "report: lists each repetition" {
    add_score run-a skill 1 0.2
    add_score run-a skill 2 0.8
    run "$HARNESS/evals/scripts/report.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *" Rep "* ]]
    [ "$(grep -cE 'shell-script-issues +[12] ' <<< "$output")" -eq 2 ]
}

@test "report: --compare-approaches averages the latest run's repetitions" {
    add_score run-old skill 1 1.0
    add_score run-new skill 1 0.2
    # A second score of the same repetition replaces the first.
    add_score run-new skill 1 0.4
    add_score run-new skill 2 0.8
    add_score run-base baseline 1 0.1
    add_score run-base baseline 2 0.3
    run "$HARNESS/evals/scripts/report.sh" --compare-approaches
    [ "$status" -eq 0 ]

    local plain
    plain=$(sed $'s/\033\\[[0-9;]*m//g' <<< "$output")
    grep -qE 'shell-script-issues +skill +0?\.60? .* 0?\.60?$' <<< "$plain"
    grep -qE ' baseline +0?\.20? .* 0?\.20?$' <<< "$plain"
}
