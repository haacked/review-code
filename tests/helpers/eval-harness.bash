#!/usr/bin/env bash
# shellcheck disable=SC2154  # BATS_TEST_DIRNAME and output come from bats
# Shared setup for the tests that drive the eval scripts.
#
# The scripts run from a copy of evals/ in a temp directory, so results and
# score history never land in this checkout. A stub claude on PATH writes the
# review where the real one would and records what the reviewer could see.

setup_eval_harness() {
    PROJECT_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
    TEST_TMP="$(cd "$(mktemp -d)" && pwd -P)"
    HARNESS="${TEST_TMP}/checkout"
    RESULTS="${HARNESS}/evals/results"
    mkdir -p "${HARNESS}/evals/history" "${RESULTS}" "${TEST_TMP}/bin" "${TEST_TMP}/tmp"
    cp -R "${PROJECT_ROOT}/evals/scripts" "${PROJECT_ROOT}/evals/prompts" "${HARNESS}/evals/"
    ln -s "${PROJECT_ROOT}/evals/benchmarks" "${HARNESS}/evals/benchmarks"
    ln -s "${PROJECT_ROOT}/skills" "${HARNESS}/skills"

    export HOME="${TEST_TMP}/home"
    export TMPDIR="${TEST_TMP}/tmp"
    export STUB_LOG="${TEST_TMP}/calls"
    mkdir -p "${HOME}" "${STUB_LOG}"
    unset CLAUDE_CONFIG_DIR EVAL_BENCHMARKS_DIR EVAL_OBJECT_STORE EVAL_BUDGET_USD
    write_stub_claude
    export PATH="${TEST_TMP}/bin:${PATH}"
}

teardown_eval_harness() {
    rm -rf "${TEST_TMP}"
}

# Each call logs to ${STUB_LOG}/<n>: env, args (one per line), cwd, a copy of
# the work directory in work/, and the reviews that already existed in $TMPDIR.
# Each call also leaves a note about its review outside the repo, and a session
# transcript in the Claude config directory. STUB_READ_ONLY_DIR leaves a
# directory that rm -rf cannot empty. STUB_INTERRUPT sends run-eval.sh a SIGINT.
# STUB_FAIL_CALL=<n> makes call n report an error after it writes its review.
# STUB_NO_MODEL makes the envelope report that no model ran.
write_stub_claude() {
    cat > "${TEST_TMP}/bin/claude" << 'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
    echo "9.9.9 (Claude Code)"
    exit 0
fi
n=$(($(find "${STUB_LOG}" -mindepth 1 -maxdepth 1 | wc -l) + 1))
log="${STUB_LOG}/${n}"
mkdir "${log}"
env > "${log}/env"
printf '%s\n' "$@" > "${log}/args"
pwd > "${log}/cwd"
grep -rlE 'stub (review|finding)' "${TMPDIR}" > "${log}/earlier-reviews"
cp -R "$(dirname "${PWD}")" "${log}/work"
echo "stub review ${n}" > ../leftover-notes.txt
slug=$(sed 's/[^a-zA-Z0-9]/-/g' <<< "${PWD}")
projects="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}/projects"
ls "${projects}" > "${log}/earlier-transcripts" 2> /dev/null
mkdir -p "${projects}/${slug}/subagents"
echo "stub review ${n}" > "${projects}/${slug}/stub-session.jsonl"
if [[ -n "${STUB_READ_ONLY_DIR:-}" ]]; then
    mkdir -p ../locked/child && chmod 555 ../locked
fi
if [[ -n "${STUB_INTERRUPT:-}" ]]; then
    kill -INT "${PPID}"
fi

model="" prompt="$2"
while [[ $# -gt 0 ]]; do
    [[ "$1" == "--model" ]] && model="$2"
    shift
done
if [[ -n "${STUB_EDIT_TREE:-}" ]]; then
    echo "fixed" > untracked-fix.txt
fi

case "${prompt}" in
    /code-review*) result="stub finding ${n}" ;;
    *"ran: /review-code "*)
        result="Review saved."
        reviews="${REVIEW_CODE_REVIEW_DIR:-${HOME}/.agents/skills/review-code/.reviews}/acme/widgets"
        name="${STUB_REVIEW_NAME:-pr-7}"
        mkdir -p "${reviews}/${name}.md.artifacts/investigations"
        echo "investigation notes" > "${reviews}/${name}.md.artifacts/investigations/correctness.md"
        [[ -n "${STUB_NO_REVIEW:-}" ]] || echo "stub review ${n}" > "${reviews}/${name}.md"
        ;;
    *) result="stub baseline ${n}" ;;
esac

sleep "${STUB_SLEEP:-0}"
error=false
[[ "${STUB_FAIL_CALL:-}" != "${n}" ]] || error=true
echo "a warning on stderr" >&2
jq -n --arg result "${result}" --arg model "${model}" --argjson error "${error}" --arg none "${STUB_NO_MODEL:-}" '{
    type: "result", is_error: $error, result: $result, session_id: "stub-session",
    total_cost_usd: 1.25, duration_ms: 61000,
    modelUsage: (if $none == "" then {"\($model)-resolved": {}, "claude-helper": {}} else {} end)
}'
[[ "${error}" == false ]]
STUB
    chmod +x "${TEST_TMP}/bin/claude"
}

# Args: run-eval.sh arguments
# Sets: RUN_IDS (one per approach, in the order they were given) and RUN_ID,
#       the first of them
run_eval() {
    run "${HARNESS}/evals/scripts/run-eval.sh" "$@"
    mapfile -t RUN_IDS < <(sed -n 's/^Run complete: //p' <<< "${output}")
    # shellcheck disable=SC2034  # the tests that load this file read RUN_ID
    RUN_ID="${RUN_IDS[0]:-}"
}

call_count() {
    find "${STUB_LOG}" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '
}

# bats ignores the failure of a `! command` line unless it is the test's last.
refute() {
    if "$@"; then
        echo "expected to fail: $*" >&2
        return 1
    fi
}
