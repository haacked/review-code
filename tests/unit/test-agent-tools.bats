#!/usr/bin/env bats
# Tests for the `tools:` list in each agents/*.md definition

setup() {
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    export PROJECT_ROOT
}

declared_tools() {
    awk '/^---$/ { fence++; next } fence == 1 && sub(/^tools: */, "")' "$1" | tr -d ' '
}

@test "agent tools: every agent declares only the tools its output contract needs" {
    local file agent expected actual
    for file in "$PROJECT_ROOT"/agents/*.md; do
        agent=$(basename "$file" .md)
        case "$agent" in
            comprehension-gate) expected="Read" ;;
            # These two answer in their final message.
            code-reviewer-comment | finding-validator) expected="Bash,Read,Grep,Glob" ;;
            # The rest write a report or summary file. Without Write, the whole
            # report comes back through the orchestrator.
            *) expected="Bash,Read,Write,Edit,Grep,Glob" ;;
        esac
        actual=$(declared_tools "$file")
        if [ "$actual" != "$expected" ]; then
            echo "$agent: expected '$expected', got '$actual'"
            return 1
        fi
    done
}
