#!/usr/bin/env bats
# score-eval.sh and report.sh read the rep-<k>/ layout that run-eval.sh writes.

load ../helpers/eval-harness

setup() {
    setup_eval_harness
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

@test "score-eval: refuses a code-review run, whose findings it cannot parse" {
    make_run run-b code-review 1
    write_review "$RESULTS/run-b/shell-script-issues/rep-1" hit
    score run-b
    [ "$status" -ne 0 ]
    [[ "$output" == *"code-review"* ]]
    [ ! -e "$HISTORY" ]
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
