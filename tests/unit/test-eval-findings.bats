#!/usr/bin/env bats
# normalize-findings.py and match-findings.py, with a stub in place of claude.

load ../helpers/stub-matcher

setup_file() {
    find_python
}

setup() {
    PROJECT_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
    SAMPLES="$PROJECT_ROOT/tests/fixtures/eval-findings"
    KEY="$BATS_TEST_TMPDIR/answer-key.json"
    REP="$BATS_TEST_TMPDIR/rep-1"
    mkdir -p "$REP"
    write_stub_matcher
}

# Args: $1 = approach, $2 = a sample name, or nothing to read the review from
#       stdin, remaining = more arguments
normalize() {
    local approach="$1" sample="$2"
    shift 2
    if [[ -n "$sample" ]]; then
        cp "$SAMPLES/$sample" "$REP/review.md"
    else
        cat > "$REP/review.md"
    fi
    run "$PROJECT_ROOT/evals/scripts/normalize-findings.py" "$REP" --approach "$approach" "$@"
}

findings() {
    jq -e "$1" "$REP/findings.json"
}

@test "normalize: keeps review-code's Suggested Comments and drops the agent sections' copies" {
    normalize skill review-code-suggested.md
    [ "$status" -eq 0 ]
    findings '.source == "suggested_comments" and .fallback == false and (.findings | length) == 8'
    findings '[.findings[] | "\(.file):\(.line)"] | unique | length == 8'
    [ "$(matcher_calls)" -eq 0 ]
}

@test "normalize: maps only review-code's blocking to important" {
    normalize skill review-code-suggested.md
    findings '[.findings[] | select(.severity == "important") | .severity_raw] == ["blocking"]'
    findings '[.findings[] | select(.severity == "minor") | .severity_raw] | sort | unique == ["nit", "suggestion"]'
}

@test "normalize: takes the comment body without the label, attribution, or evidence" {
    normalize skill review-code-suggested.md
    findings '.findings | all(.text | test("^`?(blocking|suggestion|nit)|confidence|From:|```text") | not)'
    # The body's own code block survives the outer fence.
    findings '.findings[] | select(.line == 1053) | .text | contains("return Self::build_panic_fallback")'

    normalize skill review-code-agents-only.md
    findings '.findings | all(.text | contains("Confidence") or contains("Sketch") | not)'
}

@test "normalize: a comment keeps the block that its fence nests at the same length" {
    normalize skill "" << 'MD'
## Suggested Comments

#### `a.py:3`

```text
`nit`: Before the block.

```suggestion
x = 1
```

After the block.
```

*From: Testing (60% confidence)*
MD
    findings '.findings[0].text | contains("Before") and contains("x = 1") and endswith("After the block.")'
}

@test "normalize: falls back to the agent sections, deduplicated, and records it" {
    normalize skill review-code-agents-only.md
    [ "$status" -eq 0 ]
    findings '.source == "agent_sections" and .fallback == true'
    # Two reviewers reported line 1062 in the same words. Line 359 was withheld.
    findings '[.findings[].line] | sort == [52, 948, 1025, 1062]'
}

@test "normalize: deduplicates on file, line, and first sentence, and keeps the higher severity" {
    normalize skill "" << 'MD'
## Suggested Comments

#### `a.py:3`

```text
`nit`: Off by one here. Use `<`.
```

#### `a.py:3`

```text
`blocking`: Off by one here. The last row is skipped.
```

#### `a.py:3`

```text
`nit`: A different problem.
```
MD
    [ "$status" -eq 0 ]
    findings '[.findings[] | .severity_raw] == ["blocking", "nit"]'
}

@test "normalize: an empty Suggested Comments section is a review with no findings" {
    normalize skill "" << 'MD'
## Testing Review

#### `a.py:3`

```text
`nit`: An existing comment already covers this.
```

## Suggested Comments

### New Comments

None.

### Already Covered

- `a.py:3` - @sam's comment covers it

## Not verified
MD
    [ "$status" -eq 0 ]
    findings '.source == "suggested_comments" and .findings == []'
}

@test "normalize: leaves out findings that follow the Suggested Comments section" {
    normalize skill "" << 'MD'
## Suggested Comments

None.

## Notes

#### `a.py:3`

`nit`: Not a suggested comment.
MD
    [ "$status" -eq 0 ]
    findings '.findings == []'
}

@test "normalize: reads the severity from the heading when the body has no label" {
    normalize skill "" << 'MD'
## Security Review

### `blocking`: Shell injection in deploy

**File:** `deploy.sh:12`

User input reaches `eval`.
MD
    [ "$status" -eq 0 ]
    findings '.findings == [{agent: "security", file: "deploy.sh", line: 12, severity: "important", severity_raw: "blocking", text: "Shell injection in deploy\n\nUser input reaches `eval`."}]'
}

@test "normalize: counts and reports a finding with no severity" {
    normalize skill "" << 'MD'
## Security Review

#### `deploy.sh:12`

User input reaches `eval`.

Location: deploy.sh:12 | Confidence: 90%
MD
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 finding(s) have no known severity"* ]]
    findings '.without_severity == 1 and .findings[0].severity == "minor" and .findings[0].severity_raw == null'
    findings '.findings[0].text == "User input reaches `eval`."'
}

@test "normalize: reads the heading shapes that the parser skips" {
    normalize skill "" << 'MD'
## Testing Review

### suggestion: `a.py:3`

```text
`suggestion`: Labelled heading.
```

### Question: `b.py:4`

Is this bound right?

### The loop skips the last row

`c.py:5-7`

`blocking`: Titled heading.

#### `d.py:6`

```text
`nit`: Parsed heading.
```
MD
    [ "$status" -eq 0 ]
    findings '[.findings[] | [.file, .line, .severity_raw]] == [["a.py",3,"suggestion"],["b.py",4,"question"],["c.py",5,"blocking"],["d.py",6,"nit"]]'
    findings '.findings[1].text == "Is this bound right?" and (.findings[2].text | contains("Titled heading."))'
}

@test "normalize: leaves out a withdrawn finding" {
    normalize skill "" << 'MD'
## Testing Review

#### `a.py:3`

`blocking`: Argued down later.

*Withdrawn 2026-12-29: the caller checks it.*
MD
    [ "$status" -eq 0 ]
    findings '.findings == []'
}

@test "normalize: a section with a part that cannot be placed goes to the LLM" {
    local label='`blocking`: Runs as root.'
    local review reviews=(
        $'## Suggested Comments\n\n#### `deploy.sh`\n\n```text\n'"$label"$'\n```'
        $'## Suggested Comments\n\n### The loop skips the last row\n\n`c.py:5`\n\nNo label here.'
        $'## Suggested Comments\n\n#### [`a.py:3`](https://x/y)\n\nNo label here.'
        $'## Suggested Comments\n\n#### `a.py:3`\n\n```text\n`nit`: One.\n```\n\n```text\n'"$label"$'\n```'
        $'## Suggested Comments\n\n#### `a.py:3`\n\n`nit`: One.\n\n'"$label"
        $'## Suggested Comments\n\n'"$label"
        $'## Testing Review\n\nNone.\n\n## Nits\n\n'"$label"
    )
    for review in "${reviews[@]}"; do
        echo "review: $review"
        rm -rf "${MATCHER_LOG:?}"/* "$REP/extraction-call.json"
        normalize skill "" --no-llm <<< "$review"
        [ "$status" -ne 0 ]
        [ ! -e "$REP/findings.json" ]
        normalize skill "" <<< "$review"
        [ "$status" -eq 0 ]
        findings '.source == "llm" and .fallback == true'
        [ "$(matcher_calls)" -eq 1 ]
    done
}

@test "normalize: extracted review-code findings are deduplicated and name their section" {
    local item='{"file": "a.py", "line": 3, "severity": "nit", "text": "Same words."}'
    export STUB_REPLY='{"finished": true, "findings": ['"$item, $item"']}'
    normalize skill "" <<< $'## Testing Review\n\n### A title\n\nNo label or location.'
    findings '.section == "agent_sections" and (.findings | length) == 1'
    normalize skill "" <<< $'## Suggested Comments\n\n### A title\n\nNo label or location.'
    findings '.section == "suggested_comments" and (.findings | length) == 1'
}

@test "normalize: a proposed fix in its own fence is not a second comment" {
    normalize skill "" --no-llm << 'MD'
## Testing Review

#### `a.py:3`

```text
`nit`: Off by one.
```

Proposed fix:

```text
Use `<`.
```
MD
    [ "$status" -eq 0 ]
    findings '[.findings[].text] == ["Off by one."]'
}

@test "normalize: reads reviewer headings with more words, and labels with a qualifier" {
    normalize skill "" << 'MD'
## Infra Config Review (1 finding)

#### `a.tf:3`

**blocking (security)**: The bucket is public.

## Testing Review

No findings.
MD
    [ "$status" -eq 0 ]
    findings '[.findings[] | [.severity, .severity_raw, .text]] == [["important", "blocking", "The bucket is public."]]'
}

@test "normalize: an agent comment with a nested block does not hide Suggested Comments" {
    normalize skill "" << 'MD'
## Testing Review

#### `a.py:3`

```text
`nit`: Agent copy.

```suggestion
x = 1
```
```

## Suggested Comments

None.
MD
    [ "$status" -eq 0 ]
    findings '.source == "suggested_comments" and .findings == []'
}

@test "normalize: a review that says it did not finish is a failure" {
    normalize code-review "" <<< "I gave up: the diff would not load."
    [ "$status" -ne 0 ]
    [[ "$output" == *"did not finish"* ]]
    normalize code-review "" <<< $'I gave up: the diff would not load.\n\n```json\n[]\n```'
    [ "$status" -ne 0 ]
    [ ! -e "$REP/findings.json" ]
}

@test "normalize: each tool has its own word for important" {
    normalize code-review "" <<< '[{"file": "a.py", "line": 3, "summary": "x", "severity": "blocking"}]'
    findings '.findings[0].severity == "minor"'
}

@test "normalize: fails when a review-code review has none of its sections" {
    normalize skill "" <<< "I could not finish the review."
    [ "$status" -ne 0 ]
    [ ! -e "$REP/findings.json" ]
}

@test "normalize: reads /code-review's JSON array" {
    normalize code-review code-review-high.md
    [ "$status" -eq 0 ]
    findings '.source == "json" and .fallback == false and (.findings | length) == 6'
    findings '[.findings[].severity] == ["important", "minor", "important", "minor", "important", "important"]'
    findings '.findings[1].severity_raw == "nit" and .findings[1].agent == null'
    findings '.findings[1].text | contains("oneshot") and contains("after the collect")'
    [ "$(matcher_calls)" -eq 0 ]
}

@test "normalize: reads /code-review's line format, with continuation lines" {
    normalize code-review code-review-low.md
    [ "$status" -eq 0 ]
    findings '.source == "lines" and (.findings | length) == 2'
    findings '.findings[0] | .line == 365 and .severity == "important" and (.text | contains("still reports it"))'
    findings '.findings[1] | .severity == "minor" and (.text | contains("channel — the delta"))'
    [ "$(matcher_calls)" -eq 0 ]
}

@test "normalize: an empty array is a review with no findings, not a fallback" {
    normalize code-review "" <<< $'```json\n[]\n```'
    [ "$status" -eq 0 ]
    findings '.source == "json" and .fallback == false and .findings == []'
    normalize code-review "" <<< '[]'
    findings '.source == "json" and .findings == []'
    [ "$(matcher_calls)" -eq 0 ]
}

@test "normalize: accepts a finding about a whole file" {
    normalize code-review "" <<< '[{"file": "a.py", "line": null, "summary": "No license.", "severity": "nit"}]'
    findings '.findings[0] | .line == null and .text == "No license."'
}

@test "normalize: paths in the work directory become repo paths" {
    normalize code-review "" <<< '[{"file": "/private/tmp/review-eval.Ab1/repo/src/a.py", "line": 1, "severity": "nit",
        "summary": "See `/tmp/review-eval.Ab1/state/worktrees/o/r/pr-1/b.py`."}]'
    findings '.findings[0] | .file == "src/a.py" and .text == "See `b.py`."'
}

@test "normalize: a missing or blank review is a failure, not an empty one" {
    run "$PROJECT_ROOT/evals/scripts/normalize-findings.py" "$REP" --approach code-review
    [ "$status" -ne 0 ]
    normalize code-review "" <<< "  "
    [ "$status" -ne 0 ]
    [ ! -e "$REP/findings.json" ]
}

@test "normalize: sends every other format to one LLM extraction" {
    local review reviews=(
        "a.py line 3 is off by one."
        $'```json\n[{"file": "a.py", "line": 3\n```'
        '[{"file": "a.py", "line": 3, "summary": "No severity."}]'
        $'```json\n[]\n```\na.py:3 — important — Off by one.'
        $'a.py:3 — important — Off by one.\nb.py — nit — No line number.'
        $'a.py:3 — important — Off by one.\nb.py:4: important: Another shape.'
        $'a.py:3 — nit — Off by one.\n**b.py:9** (important): SQL injection.'
        $'c.py leaks a handle.\na.py:3 — important — Off by one.'
    )
    for review in "${reviews[@]}"; do
        rm -rf "${MATCHER_LOG:?}"/* "$REP/extraction-call.json"
        normalize code-review "" --model judge <<< "$review"
        [ "$status" -eq 0 ]
        findings '.source == "llm" and .fallback == true and .models == ["judge-resolved"] and .cost_usd == 0.02'
        findings '.findings == [{agent: null, file: "a.py", line: 3, severity: "important", severity_raw: "important", text: "Extracted."}]'
        [ "$(matcher_calls)" -eq 1 ]
    done
}

@test "normalize: counts and reports a severity word that neither tool uses" {
    export STUB_REPLY='{"finished": true, "findings": [{"file": "a.py", "line": 3, "severity": "High priority", "text": "x"}, {"file": "b.py", "line": 4, "severity": "nit", "text": "y"}]}'
    normalize code-review "" <<< "prose"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 finding(s) have no known severity"* ]]
    findings '.without_severity == 1 and .findings[0].severity_raw == "high priority"'
}

@test "normalize: --no-llm fails where the fallback is needed" {
    normalize code-review "" --no-llm <<< "a.py line 3 is off by one."
    [ "$status" -ne 0 ]
    [ ! -e "$REP/findings.json" ]
    [ "$(matcher_calls)" -eq 0 ]
}

@test "normalize: a saved extraction is reused, also under --no-llm" {
    normalize code-review "" <<< "a.py line 3 is off by one."
    normalize code-review "" --no-llm <<< "a.py line 3 is off by one."
    [ "$status" -eq 0 ]
    findings '.source == "llm" and (.findings | length) == 1'
    [ "$(matcher_calls)" -eq 1 ]
}

@test "normalize: a failed or malformed extraction leaves no findings" {
    STUB_REPLY='{"finished": true, "findings": [{"file": "a.py"}]}' normalize code-review "" <<< "prose"
    [ "$status" -ne 0 ]
    STUB_EXIT=1 normalize code-review "" <<< "prose"
    [ "$status" -ne 0 ]
    [ ! -e "$REP/findings.json" ]
}

@test "normalize: a failed run removes the findings of an earlier one" {
    normalize code-review "" <<< '[]'
    [ -e "$REP/findings.json" ]
    normalize code-review "" --no-llm <<< "prose"
    [ ! -e "$REP/findings.json" ]
}

@test "normalize: a baseline review uses the LLM, and the parser only under --no-llm" {
    local review=$'- **`a.py:3`**: Off by one.\n\n### SQL injection\n\nIn b.py line 9.'
    normalize baseline "" --no-llm <<< "$review"
    [ "$status" -eq 0 ]
    findings '.source == "parser" and .findings[0].text == "Off by one."'
    normalize baseline "" <<< "$review"
    findings '.source == "llm"'
    normalize baseline "" --no-llm <<< "Nothing the parser reads."
    [ "$status" -ne 0 ]
}

# Args: findings, one text per argument. A leading "!" makes one important.
write_findings() {
    jq -n '{source: "json", fallback: false, findings: [$ARGS.positional[] | {
        agent: "testing", file: "a.py", line: 3, text: ltrimstr("!"),
        severity: (if startswith("!") then "important" else "minor" end),
        severity_raw: (if startswith("!") then "blocking" else "nit" end)
    }]}' --args "$@" > "$REP/findings.json"
}

write_key() {
    jq -n '{
        expected_findings: [
            {id: "off-by-one", description: "The loop skips the last row.", file: "a.py", line_start: 2, line_end: 4, severity: "blocking", weight: 7, keywords: ["secret-keyword"]},
            {id: "no-test", description: "No test covers the loop.", file: "a.py", line_start: null, line_end: null, severity: "nit", weight: 1, keywords: ["secret-keyword"]}
        ],
        false_positive_traps: [{id: "fine-already", description: "The bound is right.", file: "a.py", line_start: 9, line_end: 9, trap_keywords: ["secret-keyword"]}],
        known_issues: [{id: "real-one", description: "The file handle leaks.", file: "a.py", line_start: 7, line_end: 7}]
    }' > "$KEY"
}

match() {
    [[ -f "$KEY" ]] || write_key
    run "$PROJECT_ROOT/evals/scripts/match-findings.py" "$REP" --answer-key "$KEY" "$@"
}

matched() {
    jq -e "$1" "$REP/match.json"
}

@test "match: records every match, its reason, and the model" {
    write_findings "nothing" "E1 minor" "!E1 important" "T1" "K1"
    match --model judge
    [ "$status" -eq 0 ]
    matched '.expected_findings[0] == {id: "off-by-one", area: null, findings: [2, 3], reason: "Stub reason.", caught: true, caught_important: true}'
    matched '.expected_findings[1] | .caught == false and .caught_important == false'
    matched '.false_positive_traps[0].findings == [4] and .known_issues[0].findings == [5]'
    matched '.unmatched_findings == [1]'
    matched '.model == "judge" and .models == ["judge-resolved"] and .cost_usd == 0.02'
}

@test "match: noise leaves out expected findings and known issues, and counts traps" {
    write_findings "!E1" "K1" "!K1" "!T1" "other" "!another"
    match
    matched '.noise == {important: 2, minor: 1} and .precision.traps_triggered == ["fine-already"]'
    # A finding that catches an expected one is not a trap hit.
    write_findings "!E1 and T1"
    match
    matched '.noise == {important: 0, minor: 0} and .precision.traps_triggered == []'
}

@test "match: a finding caught only as minor is not caught as important" {
    write_findings "E1"
    match
    matched '.expected_findings[0] | .caught and (.caught_important | not)'
}

@test "match: the matcher sees no sign of the tool, the severities, or the keywords" {
    write_findings '`blocking`: E1 see [the caller](https://github.com/o/r/blob/abc/a.py#L9)' '**nit:** fix it
```suggestion
x = 1
```' 'See [`rows[0]`](https://github.com/o/r/blob/abc/app/(g)/p.tsx#L9).

`blocking (security)`: second

*From: Security (90% confidence)*' 
    match
    [ "$status" -eq 0 ]
    local prompt="$MATCHER_LOG/1/prompt"
    [ "$(jq -c '[.findings[].text]' "$prompt")" = '["E1 see the caller","fix it x = 1","See `rows[0]`. second"]' ]
    [ "$(jq -c '.findings[0] | keys' "$prompt")" = '["file","line","number","text"]' ]
    [ "$(jq -c '.expected_findings[0] | keys' "$prompt")" = '["description","file","lines","number"]' ]
    run grep -riE 'review-code|code-review|secret-keyword|blocking|severity|weight|testing' "$MATCHER_LOG/1"
    [ "$status" -eq 1 ]
}

@test "match: runs without tools and outside the checkout" {
    write_findings "E1"
    match
    grep -A1 -x -- '--tools' "$MATCHER_LOG/1/args" | tail -1 | grep -qx ''
    refute_inside "$(cat "$MATCHER_LOG/1/cwd")"
    [ ! -e "$(cat "$MATCHER_LOG/1/cwd")" ]

    mkdir -p "$PROJECT_ROOT/.notes"
    rm "$REP/match-call.json"
    TMPDIR="$PROJECT_ROOT/.notes" match
    [ "$status" -ne 0 ]
    [[ "$output" == *"inside this checkout"* ]]
}

refute_inside() {
    [[ "$1/" != "$PROJECT_ROOT/"* ]]
}

@test "match: a reply that breaks the contract fails and leaves no match" {
    write_findings "one" "two"
    write_key
    local good='{"expected_findings": [{"number": 1, "findings": [1], "reason": "r"}, {"number": 2, "findings": [], "reason": "r"}],
        "false_positive_traps": [{"number": 1, "findings": [], "reason": "r"}],
        "known_issues": [{"number": 1, "findings": [], "reason": "r"}]}'
    STUB_REPLY="$good" match
    [ "$status" -eq 0 ]
    STUB_REPLY=$'```json\n'"$good"$'\n```' match --model other
    [ "$status" -eq 0 ]
    STUB_REPLY="$(jq -c '.expected_findings[0].findings = [3]' <<< "$good")" match --model third
    [ "$status" -ne 0 ]
    [[ "$output" == *"names findings [3], and 1 to 2 exist"* ]]
    [ ! -e "$REP/match.json" ]
    STUB_REPLY="Finding 1 matches." match
    [ "$status" -ne 0 ]
    [ ! -e "$REP/match.json" ]
}

@test "match: the contract check rejects every malformed verdict" {
    python3 - "$PROJECT_ROOT/evals/scripts/match-findings.py" << 'PY'
import copy
import importlib.util
import sys

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("matcher", sys.argv[1])
matcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(matcher)

data = {"expected_findings": [{}, {}], "false_positive_traps": [{}], "known_issues": [], "findings": [{}, {}]}


def verdict(number, findings=(), reason="r"):
    return {"number": number, "findings": list(findings), "reason": reason}


good = {"expected_findings": [verdict(1, [1, 2]), verdict(2)], "false_positive_traps": [verdict(1)], "known_issues": []}
matcher.check_reply(good, data)

first = {
    "findings": [[3], [0], [-1], [True], ["1"], [1.0], [1, 1], None, 1],
    "reason": ["", " ", None, 5],
    "number": [2, 0, 3, True, "1", None],
}
bad = [[good], None, {**good, "false_positive_traps": None}, {**good, "known_issues": [verdict(1)]}]
bad.append({name: value for name, value in good.items() if name != "known_issues"})
bad.append({**good, "expected_findings": good["expected_findings"][1:]})
bad.append({**good, "expected_findings": good["expected_findings"] * 2})
bad.append({**good, "expected_findings": [1, 2]})
for field, values in first.items():
    for value in values:
        broken = copy.deepcopy(good)
        broken["expected_findings"][0][field] = value
        bad.append(broken)
for reply in bad:
    try:
        matcher.check_reply(reply, data)
    except matcher.EvalError:
        continue
    raise SystemExit(f"accepted {reply}")
PY
}

@test "match: a call that fails or runs no model leaves no match" {
    write_findings "E1"
    STUB_EXIT=1 match
    [ "$status" -ne 0 ]
    STUB_ENVELOPE='{"is_error": true, "result": "limit reached", "modelUsage": {"m": {}}}' match
    [ "$status" -ne 0 ]
    STUB_ENVELOPE='{"is_error": false, "result": "{}", "modelUsage": {}}' match
    [ "$status" -ne 0 ]
    STUB_ENVELOPE='not json' match
    [ "$status" -ne 0 ]
    [ ! -e "$REP/match.json" ]
}

@test "match: a review with no findings needs no call" {
    write_findings
    match
    [ "$status" -eq 0 ]
    matched '(.expected_findings | map(.caught)) == [false, false] and .unmatched_findings == []'
    matched '.models == [] and .cost_usd == 0'
    [ "$(matcher_calls)" -eq 0 ]
}

@test "match: a key with nothing to match needs no call" {
    write_findings "one" "two"
    echo '{"expected_findings": []}' > "$KEY"
    match
    [ "$status" -eq 0 ]
    matched '.unmatched_findings == [1, 2]'
    [ "$(matcher_calls)" -eq 0 ]
}

@test "match: reuses a match only while the findings, the key, and the model stay the same" {
    write_findings "E1"
    match
    match
    [ "$status" -eq 0 ]
    [ "$(matcher_calls)" -eq 1 ]
    match --model other
    [ "$(matcher_calls)" -eq 2 ]
    write_findings "E2"
    match --model other
    [ "$(matcher_calls)" -eq 3 ]
    jq '.expected_findings[0].description = "Changed."' "$KEY" > "$KEY.new" && mv "$KEY.new" "$KEY"
    STUB_EXIT=1 match --model other
    [ "$status" -ne 0 ]
    [ ! -e "$REP/match.json" ]
}

@test "match: a changed severity is applied to a reused match" {
    write_findings "E1"
    match
    write_findings "!E1"
    match
    matched '.expected_findings[0].caught_important'
}
