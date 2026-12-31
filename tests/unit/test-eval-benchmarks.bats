#!/usr/bin/env bats
# Structural checks on evals/benchmarks: every registry entry resolves to a
# benchmark directory, and each benchmark's metadata agrees with its answer key.
#
# Nothing in evals/scripts reads expected_finding_count or false_positive_trap_count,
# so without these checks the two fields drift from the answer key unnoticed and the
# only way to find a malformed benchmark is to pay for an eval run.

setup() {
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    export PROJECT_ROOT

    BENCHMARKS_DIR="$PROJECT_ROOT/evals/benchmarks"
    export BENCHMARKS_DIR

    REGISTRY="$BENCHMARKS_DIR/registry.json"
    export REGISTRY

    # Every loop below walks this list, and a `while read` over an empty list
    # runs zero times and passes without asserting anything. Resolve it once
    # here so an unreadable or empty registry fails every test in the file
    # instead of leaving six of them reporting ok on nothing.
    BENCH_PATHS=$(jq -r '.benchmarks[] | "\(.category)/\(.id)"' "$REGISTRY") || {
        echo "setup: cannot read the benchmark list from $REGISTRY" >&2
        return 1
    }
    if [[ -z "$BENCH_PATHS" ]]; then
        echo "setup: the benchmark list from $REGISTRY is empty" >&2
        return 1
    fi
    export BENCH_PATHS
}

@test "eval benchmarks: registry.json is valid JSON with a benchmarks array" {
    run jq -e '.benchmarks | type == "array" and length > 0' "$REGISTRY"
    [ "$status" -eq 0 ]
}

@test "eval benchmarks: registry ids are unique" {
    local total unique
    total=$(jq '.benchmarks | length' "$REGISTRY")
    unique=$(jq '[.benchmarks[].id] | unique | length' "$REGISTRY")
    [ "$total" -eq "$unique" ]
}

@test "eval benchmarks: every registry entry resolves to a directory with the required files" {
    local problems=""
    while read -r bench; do
        local dir="$BENCHMARKS_DIR/$bench"
        if [[ ! -d "$dir" ]]; then
            problems+="$bench: directory not found"$'\n'
            continue
        fi
        local required
        for required in metadata.json answer-key.json diff.patch; do
            [[ -f "$dir/$required" ]] || problems+="$bench: missing $required"$'\n'
        done
    done <<< "$BENCH_PATHS"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: metadata.json and answer-key.json parse" {
    local problems=""
    while read -r bench; do
        local file
        for file in metadata.json answer-key.json; do
            local path="$BENCHMARKS_DIR/$bench/$file"
            [[ -f "$path" ]] || continue
            jq empty "$path" 2> /dev/null || problems+="$bench: $file is not valid JSON"$'\n'
        done
    done <<< "$BENCH_PATHS"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: metadata id matches the registry id" {
    local problems=""
    while read -r bench; do
        local path="$BENCHMARKS_DIR/$bench/metadata.json"
        [[ -f "$path" ]] || continue
        local registry_id metadata_id
        registry_id="${bench##*/}"
        metadata_id=$(jq -r '.id // ""' "$path")
        [[ "$metadata_id" == "$registry_id" ]] ||
            problems+="$bench: metadata id is '$metadata_id'"$'\n'
    done <<< "$BENCH_PATHS"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: metadata counts match the answer key's list lengths" {
    local problems=""
    while read -r bench; do
        local meta="$BENCHMARKS_DIR/$bench/metadata.json"
        local key="$BENCHMARKS_DIR/$bench/answer-key.json"
        [[ -f "$meta" && -f "$key" ]] || continue

        local declared_findings actual_findings declared_traps actual_traps
        declared_findings=$(jq -r '.expected_finding_count // "unset"' "$meta")
        actual_findings=$(jq '.expected_findings | length' "$key")
        declared_traps=$(jq -r '.false_positive_trap_count // "unset"' "$meta")
        actual_traps=$(jq '.false_positive_traps | length' "$key")

        [[ "$declared_findings" == "$actual_findings" ]] ||
            problems+="$bench: expected_finding_count is $declared_findings, answer key has $actual_findings"$'\n'
        [[ "$declared_traps" == "$actual_traps" ]] ||
            problems+="$bench: false_positive_trap_count is $declared_traps, answer key has $actual_traps"$'\n'
    done <<< "$BENCH_PATHS"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: expected findings and traps carry the fields the scorer reads" {
    local problems=""
    while read -r bench; do
        local key="$BENCHMARKS_DIR/$bench/answer-key.json"
        [[ -f "$key" ]] || continue

        local bad
        bad=$(jq -r '
            [ (.expected_findings[]? | select(
                  (.id? // "") == "" or (.file? // "") == "" or
                  (.line_start? | type) != "number" or (.line_end? | type) != "number" or
                  ((.keywords? // []) | length) == 0
              ) | "expected finding \(.id // "<no id>")"),
              (.false_positive_traps[]? | select(
                  (.id? // "") == "" or (.file? // "") == "" or
                  (.line_start? | type) != "number" or (.line_end? | type) != "number" or
                  ((.trap_keywords? // []) | length) == 0
              ) | "trap \(.id // "<no id>")")
            ] | join(", ")
        ' "$key")
        [[ -z "$bad" ]] || problems+="$bench: incomplete entries: $bad"$'\n'
    done <<< "$BENCH_PATHS"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: answer key line ranges run forwards" {
    local problems=""
    while read -r bench; do
        local key="$BENCHMARKS_DIR/$bench/answer-key.json"
        [[ -f "$key" ]] || continue

        local bad
        bad=$(jq -r '
            [ (.expected_findings[]?, .false_positive_traps[]?)
              | select((.line_start? | type) == "number" and (.line_end? | type) == "number")
              | select(.line_start > .line_end)
              | "\(.id): \(.line_start)-\(.line_end)"
            ] | join(", ")
        ' "$key")
        [[ -z "$bad" ]] || problems+="$bench: reversed ranges: $bad"$'\n'
    done <<< "$BENCH_PATHS"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: every PR fixture pins a full source_sha and base_sha" {
    # run-eval.sh refuses a frozen fixture without source_sha when a run starts.
    # This check reports the missing pin before anyone pays for a run. base_sha
    # is the other end of the frozen diff. It lets /code-review review the same
    # range. verify-fixture-pins.sh checks that the pair matches diff.patch.
    local problems=""
    while read -r bench; do
        local meta="$BENCHMARKS_DIR/$bench/metadata.json"
        [[ -f "$meta" ]] || continue
        jq -e 'has("source_url")' "$meta" > /dev/null || continue

        local field
        for field in source_sha base_sha; do
            jq -e --arg f "$field" '.[$f] // "" | test("^[0-9a-f]{40}$")' "$meta" > /dev/null ||
                problems+="$bench: $field is missing or not a full commit sha"$'\n'
        done
    done <<< "$BENCH_PATHS"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: no benchmark directory is missing from the registry" {
    local problems=""
    local registered
    registered="$BENCH_PATHS"

    local dir
    while read -r dir; do
        local bench="${dir#"$BENCHMARKS_DIR"/}"
        grep -qxF "$bench" <<< "$registered" ||
            problems+="$bench: on disk but not in registry.json"$'\n'
    done < <(find "$BENCHMARKS_DIR" -mindepth 2 -maxdepth 2 -type d | sort)

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: every crafted fixture builds its review repo" {
    # A run reviews each crafted fixture in a repo whose main holds base.patch
    # and whose branch adds diff.patch. A diff that no longer applies on its base
    # otherwise surfaces only after an eval run starts.
    EVALS_DIR="$PROJECT_ROOT/evals"
    source "$PROJECT_ROOT/evals/scripts/helpers/eval-helpers.sh"
    local work
    work=$(mktemp -d)
    local problems=""
    while read -r bench; do
        [[ "$bench" == crafted/* ]] || continue
        build_crafted_repo "$BENCHMARKS_DIR/$bench" "$work/${bench#crafted/}" > /dev/null 2>&1 ||
            problems+="$bench: base.patch and diff.patch do not build a review repo"$'\n'
    done <<< "$BENCH_PATHS"
    rm -rf "$work"

    [[ -z "$problems" ]] || echo "$problems" >&2
    [ -z "$problems" ]
}

@test "eval benchmarks: every fixture has a valid kind, origin, split, and public source_url" {
    run "$PROJECT_ROOT/evals/scripts/helpers/fixtures.py" "$BENCHMARKS_DIR" --public --list
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(wc -l <<< "$output")" -eq "$(jq '.benchmarks | length' "$REGISTRY")" ]
    # The checked-in fixtures were all tuned against before the split existed.
    [ "$(cut -f3 <<< "$output" | sort -u)" = tune ]
}

@test "eval benchmarks: the fixture check names no held-out fixture" {
    local root="$BATS_TEST_TMPDIR/root" check="$PROJECT_ROOT/evals/scripts/helpers/fixtures.py"
    "$PROJECT_ROOT/tests/helpers/synthetic-eval.py" root "$root" --bugs 1 --hidden-bugs 2
    run "$check" "$root"
    [ "$status" -eq 0 ]
    [ "$output" = "Valid: 1 tune and 2 held-out fixtures" ]

    rm "$root/cases/hidden-bug-01/diff.patch"
    mkdir "$root/cases/hidden-bug-01/diff.patch"
    run "$check" "$root" --list
    [ "$status" -ne 0 ]
    [[ "$output" == "Error: a held-out fixture: "*"diff.patch cannot be read" ]]
}

@test "eval benchmarks: the fixture check reports each kind of invalid fixture" {
    local root="$BATS_TEST_TMPDIR/root" change problem
    while IFS='|' read -r change problem; do
        rm -rf "$root"
        "$PROJECT_ROOT/tests/helpers/synthetic-eval.py" root "$root" --crafted 1
        jq "$change" "$root/cases/crafted-01/metadata.json" > "$root/new"
        mv "$root/new" "$root/cases/crafted-01/metadata.json"
        run "$PROJECT_ROOT/evals/scripts/helpers/fixtures.py" "$root" --public
        [ "$status" -ne 0 ]
        [[ "$output" == *"$problem"* ]]
    done << 'CASES'
.kind = "buggy"|kind
.kind = "healthy"|expected findings
del(.origin)|origin
.split = "test"|split
.origin = "imported"|source_url
.source_url = "https://github.com/PostHog/posthog-lookalike/pull/1"|source_url
.source_url = "https://github.com/PostHog/posthog/pull/1/../../../other/repo/pull/2"|source_url
.source_url = "https://example.com/github.com/PostHog/posthog/pull/1"|source_url
CASES
}
