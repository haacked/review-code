#!/usr/bin/env bats
# label-findings.py on synthetic runs. The tests write their own fixture root,
# because the script changes answer keys.

load ../helpers/eval-harness
load ../helpers/stub-matcher

setup_file() {
    find_python
}

setup() {
    PATH="$PYTHON_DIR:$PATH"
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    ROOT="$BATS_TEST_TMPDIR/root"
    KEY="$ROOT/cases/healthy-01/answer-key.json"
    "$PROJECT_ROOT/tests/helpers/synthetic-eval.py" root "$ROOT" --healthy 2 --bugs 1 --hidden-healthy 1
    make_run skill-run skill
    make_run other-code-review code-review
    write_stub_matcher
}

# Args: $1 = run name, $2 = approach
make_run() {
    mkdir -p "$BATS_TEST_TMPDIR/$1"
    jq -n --arg root "$ROOT" --arg approach "$2" '{
        approach: $approach, reps: 1, fixtures_root: $root,
        benchmarks: ["healthy-01", "healthy-02", "bug-01", "hidden-healthy-01"]
    }' > "$BATS_TEST_TMPDIR/$1/manifest.json"
}

# Args: $1 = run name, $2 = fixture, remaining = finding texts. "!" makes a
#       finding important. The stub matcher reads the markers in a text.
add_findings() {
    local rep="$BATS_TEST_TMPDIR/$1/$2/rep-1"
    mkdir -p "$rep"
    shift 2
    jq -n '{findings: [$ARGS.positional | to_entries[] | {
        file: "a.py", line: (.key + 3), text: (.value | ltrimstr("!")),
        severity: (if .value | startswith("!") then "important" else "minor" end)
    }]}' --args "$@" > "$rep/findings.json"
    match_rep "$rep"
}

# Args: $1 = repetition directory
match_rep() {
    local fixture
    fixture=$(basename "$(dirname "$1")")
    "$PROJECT_ROOT/evals/scripts/match-findings.py" "$1" --answer-key "$ROOT/cases/$fixture/answer-key.json"
}

# Args: $1 = answers, one per line, remaining = run names
label() {
    local answers="$1" runs=() name
    shift
    for name in "$@"; do
        runs+=("$BATS_TEST_TMPDIR/$name")
    done
    run "$PROJECT_ROOT/evals/scripts/label-findings.py" "${runs[@]}" <<< "$answers"
}

@test "label: offers the important findings on healthy fixtures that match no known issue" {
    jq '.known_issues = [{id: "known", description: "Known."}]' "$KEY" > "$KEY.new" && mv "$KEY.new" "$KEY"
    add_findings skill-run healthy-01 "!alpha problem" "minor problem" "!K1 known problem"
    add_findings skill-run bug-01 "!bug side problem"
    label q skill-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"alpha problem"* ]]
    refute grep -qE 'minor problem|known problem|bug side' <<< "$output"
    [[ "$output" == *"1 finding(s) to label"* ]]
}

@test "label: hides which reviewer wrote a finding" {
    add_findings skill-run healthy-01 $'!`blocking`: first problem at [a.py:3](https://github.com/a/b/blob/c/a.py)\n\n*From: security (90% confidence)*'
    add_findings other-code-review healthy-01 $'!**important** : second problem'
    label $'n\nn' skill-run other-code-review
    [ "$status" -eq 0 ]
    [[ "$output" == *"first problem at a.py:3"* ]]
    [[ "$output" == *"second problem"* ]]
    refute grep -qiE 'blocking|important\b.*:|From:|confidence|skill|code-review|https|run' <<< "$output"
}

@test "label: the order says nothing about the reviewer" {
    add_findings skill-run healthy-01 "!s1" "!s2" "!s3" "!s4" "!s5" "!s6"
    add_findings other-code-review healthy-01 "!c1" "!c2" "!c3" "!c4" "!c5" "!c6"
    label "$(yes s | head -12)" skill-run other-code-review
    local order
    order=$(grep -oE '\b[sc][1-6]\b' <<< "$output" | tr -d '1-6\n')
    [ "${#order}" -eq 12 ]
    [ "$order" != ssssssccccccc ]
    refute grep -qE '^(s{6}c{6}|c{6}s{6}|(sc){6}|(cs){6})$' <<< "$order"

    local first="$output"
    label "$(yes s | head -12)" other-code-review skill-run
    [ "$output" = "$first" ]
}

@test "label: a real issue joins the answer key and leaves the noise of the next match" {
    add_findings skill-run healthy-01 "!K1 alpha problem"
    [ "$(jq -c .noise "$BATS_TEST_TMPDIR/skill-run/healthy-01/rep-1/match.json")" = '{"important":1,"minor":0}' ]
    label y skill-run
    [ "$status" -eq 0 ]
    jq -e '.known_issues | length == 1 and (.[0] | .description == "K1 alpha problem" and .file == "a.py"
        and .line_start == 3 and .line_end == 3 and (.id | length) > 0)' "$KEY"
    jq -e '.expected_findings == []' "$KEY"
    [[ "$output" == *"score-eval.sh"* ]]

    match_rep "$BATS_TEST_TMPDIR/skill-run/healthy-01/rep-1"
    [ "$(jq -c .noise "$BATS_TEST_TMPDIR/skill-run/healthy-01/rep-1/match.json")" = '{"important":0,"minor":0}' ]
}

@test "label: remembers both answers, and asks again about a skipped finding" {
    add_findings skill-run healthy-01 "!alpha" "!beta" "!gamma"
    label $'y\nn\ns' skill-run
    [ "$(jq '.known_issues | length' "$KEY")" -eq 1 ]
    label y skill-run
    [[ "$output" == *"1 finding(s) to label"* ]]
    [ "$(jq '.known_issues | length' "$KEY")" -eq 2 ]
    label "" skill-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Nothing to label"* ]]
}

@test "label: never shows a held-out fixture's findings" {
    add_findings skill-run healthy-01 "!alpha"
    add_findings skill-run hidden-healthy-01 "!secret problem"
    label $'y\ny' skill-run
    [ "$status" -eq 0 ]
    refute grep -qE 'hidden|secret' <<< "$output"
    [[ "$output" == *"1 held-out"* ]]
    jq -e 'has("known_issues") | not' "$ROOT/cases/hidden-healthy-01/answer-key.json"

    # Broken files must not name it either.
    echo "{broken" > "$BATS_TEST_TMPDIR/skill-run/hidden-healthy-01/rep-1/match.json"
    echo "{broken" > "$ROOT/cases/hidden-healthy-01/metadata.json"
    label q skill-run
    [ "$status" -eq 0 ]
    refute grep -qE 'hidden|secret' <<< "$output"
}

@test "label: refuses runs over different roots" {
    add_findings skill-run healthy-01 "!alpha"
    local manifest="$BATS_TEST_TMPDIR/other-code-review/manifest.json"
    jq '.fixtures_root = "/elsewhere"' "$manifest" > "$manifest.new" && mv "$manifest.new" "$manifest"
    label y skill-run other-code-review
    [ "$status" -ne 0 ]
    jq -e 'has("known_issues") | not' "$KEY"
}
