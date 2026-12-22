#!/usr/bin/env bats
# Tests for the `tools:` list in each agents/*.md definition

setup() {
    PROJECT_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    export PROJECT_ROOT
}

# Prints the tools an agent declares, one per line.
declared_tools() {
    awk '/^---$/ { fence++; next } fence == 1 && sub(/^tools: */, "")' "$1" | tr ',' '\n' | tr -d ' '
}

assert_tools() {
    local agent="$1" expected="$2" actual
    actual=$(declared_tools "$PROJECT_ROOT/agents/$agent.md" | paste -sd, -)
    if [ "$actual" != "$expected" ]; then
        echo "$agent: expected '$expected', got '$actual'"
        return 1
    fi
}

@test "agent tools: every agent declares a tool list" {
    # An agent without one inherits every tool, plus the skill and agent listings.
    for file in "$PROJECT_ROOT"/agents/*.md; do
        if [ -z "$(declared_tools "$file")" ]; then
            echo "$file declares no tools"
            return 1
        fi
    done
}

@test "agent tools: agents that write a report or summary file can write and correct it" {
    for file in "$PROJECT_ROOT"/agents/code-reviewer-*.md; do
        agent=$(basename "$file" .md)
        [ "$agent" = "code-reviewer-comment" ] && continue
        assert_tools "$agent" "Bash,Read,Write,Edit,Grep,Glob"
    done
    assert_tools code-review-context-explorer "Bash,Read,Write,Edit,Grep,Glob"
}

@test "agent tools: agents that answer in their final message get no file-writing tools" {
    assert_tools code-reviewer-comment "Bash,Read,Grep,Glob"
    assert_tools finding-validator "Bash,Read,Grep,Glob"
    assert_tools comprehension-gate "Read"
}
