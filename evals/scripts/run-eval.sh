#!/usr/bin/env bash
# shellcheck disable=SC2329  # run_for_fixture calls run_benchmark, which calls the others
# run-eval.sh - Run review benchmarks through Claude
#
# Usage:
#   run-eval.sh --benchmark <id>[,<id>...]
#                                    Run the named benchmarks
#   run-eval.sh --all                Run all benchmarks of the split
#   run-eval.sh --category <cat>     Run all benchmarks in a category
#   run-eval.sh --sample             Run one random benchmark
#
# Options:
#   --fixtures <root>                Directory that holds registry.json and the
#                                    fixtures (default: evals/benchmarks)
#   --split tune|holdout|all         Fixtures to run (default: tune). Held-out
#                                    ones run only with --all, because a run of
#                                    one would show its result.
#   --approach <list>                Comma-separated reviewers (default: skill)
#                                    skill = full /review-code skill
#                                    code-review = the bundled /code-review
#                                    baseline = bare Claude prompt with diff
#                                    When omitted with --sample, runs skill and
#                                    baseline
#   --reps <n>                       Reviews per fixture and approach (default: 3)
#   --model <model>                  Model for every approach
#                                    (default: claude-opus-5-5)
#   --review-args "<args>"           Extra /review-code arguments for skill runs,
#                                    split on whitespace and added after
#                                    `<target> --force` (e.g. "--fix" or
#                                    "--reviewers correctness,testing").
#
# Every approach reviews the same repo. A crafted benchmark gets a fresh repo
# whose main holds base.patch and whose branch adds diff.patch. A PR benchmark
# gets a clone whose history stops at the fixture's pins. No approach gets a PR
# description: /code-review reads flags such as --fix out of any text after its
# target.
#
# Each review runs in its own directory under $TMPDIR, which is deleted when the
# review ends. Each approach writes evals/results/<run-id>/, which holds
# manifest.json and one <benchmark-id>/rep-<k>/ per review:
#   envelope.json      What `claude --output-format json` printed: cost,
#                      session id, and the final message. Its duration_ms leaves
#                      out part of a review that ran background agents.
#   timing.json        How long the review took from start to finish
#   review.md          The review. Absent when the review failed.
#   claude-stderr.txt
#   transcripts/       Claude Code's session files, subagents included
#   state/             review-code's review files and session artifacts
#   changes.patch      What the reviewer changed in its repo, if anything
#
# Nothing printed names a held-out fixture. What the script prints about one goes
# to held-out.log in the first approach's run directory.
#
# Environment:
#   EVAL_BUDGET_USD    Per-review budget cap (default: no cap). A review killed
#                      by a cap counts as failed, so caps are opt-in.
#   EVAL_OBJECT_STORE  See helpers/eval-helpers.sh.

set -euo pipefail
# Bash 5.2+ expands each & in a ${var//pattern/replacement} replacement to the
# matched text. That turns && in a benchmark diff into {diff_content}{diff_content}.
# Older bash has no such option. The || true discards the shopt error there.
shopt -u patsub_replacement 2> /dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EVALS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${EVALS_DIR}/.." && pwd)"
RESULTS_DIR="${EVALS_DIR}/results"
BASELINE_PROMPT="${EVALS_DIR}/prompts/baseline.md"
CLAUDE_CONFIG="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
# The level /eval-builder measures /code-review at.
CODE_REVIEW_EFFORT="high"
SKILL_FLAGS="--force"
MODEL="claude-opus-5-5"
REPS=3
SPLIT="tune"

source "${SCRIPT_DIR}/helpers/eval-helpers.sh"

SCRATCH_DIR=""
SCRATCH_DIRS=()
# A reviewer can leave a read-only directory behind, which rm -rf cannot empty.
# Args: directories that this script created
# Returns: 1 when one of them is still there
remove_dirs() {
    rm -rf "$@" 2> /dev/null && return
    chmod -R u+rwX "$@" 2> /dev/null || true
    rm -rf "$@"
}
remove_scratch_dirs() {
    [[ ${#SCRATCH_DIRS[@]} -eq 0 ]] || remove_dirs "${SCRATCH_DIRS[@]}" || return 1
    SCRATCH_DIRS=()
}
# The rep dir of the review in progress, and empty between reviews.
ACTIVE_REP_DIR=""
clean_up() {
    [[ -z "${ACTIVE_REP_DIR}" ]] || collect_transcripts "${SCRATCH_DIR}" "${ACTIVE_REP_DIR}" || true
    remove_scratch_dirs
}
trap clean_up EXIT
# claude handles Ctrl-C itself and exits. Without this trap the script would go on
# to the next paid review.
trap 'exit 130' INT

# Create a directory for a repo under review. Inside this checkout a reviewer
# could read the answer keys in a parent directory, and Claude Code would load
# this repo's CLAUDE.md. The random name says nothing about the benchmark.
# Sets: SCRATCH_DIR, or empties it on failure
make_scratch_dir() {
    SCRATCH_DIR=""
    local tmp_root
    tmp_root=$(cd "${TMPDIR:-/tmp}" && pwd -P) || return 1
    if [[ "${tmp_root}/" == "$(cd "${REPO_ROOT}" && pwd -P)/"* || "${tmp_root}/" == "$(cd "${BENCHMARKS_DIR}" && pwd -P)/"* ]]; then
        echo "Error: TMPDIR ${tmp_root} is inside this checkout or the fixture root, where a reviewer can reach the answer keys" >&2
        return 1
    fi
    SCRATCH_DIR=$(mktemp -d "${tmp_root%/}/review-eval.XXXXXX") || return 1
    SCRATCH_DIRS+=("${SCRATCH_DIR}")
}

# Build the claude -p prompt that runs the review-code skill.
# `claude -p` does not register personal skills as slash commands (verified on
# claude 2.1.219: both `/review-code` and the Skill tool report unknown), so
# instruct the model to load the installed skill file and follow it directly.
# Print mode cannot answer AskUserQuestion prompts, so pin the answer the
# skill's current-branch disambiguation would ask for: review the branch
# against its base, never a substitute range (a range changes the review
# file's name and the harness then can't find the output).
# Args: $1 = the /review-code arguments (e.g. "my-branch --force")
skill_prompt() {
    echo "Read ${HOME}/.claude/skills/review-code/SKILL.md and follow its instructions exactly, as if the user ran: /review-code $1
This session cannot answer interactive prompts. If the skill asks what to review (uncommitted vs branch changes), review the branch changes vs the base branch, re-initializing the session with the branch argument if needed."
}

# Generate a unique run ID from timestamp + short git SHA
generate_run_id() {
    local timestamp sha
    timestamp=$(date +%Y%m%d-%H%M%S)
    sha=$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2> /dev/null || echo "unknown")
    echo "${timestamp}-${sha}"
}

# Check every fixture of the root and read what the manifest and the selection
# need.
# Sets: ALL_IDS in registry order, and CATEGORY_OF, SPLIT_OF, and SHA256_OF, keyed
#       by benchmark ID
# Returns: 1 when a fixture is invalid
declare -a ALL_IDS=()
declare -A CATEGORY_OF=() SPLIT_OF=() SHA256_OF=()
read_fixtures() {
    local listing id category split sha256
    listing=$("${SCRIPT_DIR}/helpers/fixtures.py" "${BENCHMARKS_DIR}" --list) || return 1
    while IFS=$'\t' read -r id category split sha256; do
        [[ -n "${id}" ]] || continue
        ALL_IDS+=("${id}")
        CATEGORY_OF["${id}"]="${category}"
        SPLIT_OF["${id}"]="${split}"
        SHA256_OF["${id}"]="${sha256}"
    done <<< "${listing}"
}

# List the benchmark IDs of the split, optionally filtered by category.
# Args: $1 = category or empty
list_benchmarks() {
    local id
    for id in "${ALL_IDS[@]}"; do
        [[ "${SPLIT}" == "all" || "${SPLIT_OF[${id}]}" == "${SPLIT}" ]] || continue
        [[ -z "${1:-}" || "${CATEGORY_OF[${id}]}" == "$1" ]] || continue
        echo "${id}"
    done
}

# Split and check a comma-separated --benchmark value.
# Args: $1 = the value
# Sets: benchmarks
parse_benchmarks() {
    local id seen=","
    IFS=',' read -r -a benchmarks <<< "$1"
    for id in "${benchmarks[@]}"; do
        if [[ -z "${id}" || -z "${SPLIT_OF[${id}]:-}" ]]; then
            echo "Error: benchmark '${id}' not found in registry" >&2
            return 1
        fi
        if [[ "${SPLIT_OF[${id}]}" != "tune" ]]; then
            echo "Error: --benchmark names a held-out fixture. Held-out fixtures run only with --all." >&2
            return 1
        fi
        if [[ "${seen}" == *",${id},"* ]]; then
            echo "Error: --benchmark names ${id} twice" >&2
            return 1
        fi
        seen+="${id},"
    done
}

# Args: benchmark IDs
# Outputs: the tune IDs, and a count of the held-out ones
name_benchmarks() {
    local id shown="" hidden=0
    for id in "$@"; do
        if [[ "${SPLIT_OF[${id}]}" == "tune" ]]; then
            shown+="${shown:+, }${id}"
        else
            hidden=$((hidden + 1))
        fi
    done
    [[ ${hidden} -eq 0 ]] || shown+="${shown:+ and }${hidden} held-out"
    echo "${shown}"
}

# Args: $1 = bench dir
# Outputs: the baseline prompt with the fixture's diff in it
build_baseline_prompt() {
    local diff_content template
    diff_content=$(cat "$1/diff.patch") || return 1
    template=$(cat "${BASELINE_PROMPT}")
    echo "${template//\{diff_content\}/<diff>
${diff_content}
</diff>}"
}

# Build the repo one review runs in, and the state directories review-code uses
# in place of the installed skill's. With the installed ones, a benchmark of a PR
# the user has reviewed would find, and then replace, the user's review.
# Args: $1 = bench dir, $2 = work dir, $3 = repo from build_pr_origin, or empty
#       for a crafted benchmark
# Sets: REVIEW_BASE, REVIEW_HEAD, SKILL_TARGET, and SKILL_ENV
prepare_work_dir() {
    local bench_dir="$1" work_dir="$2" pr_origin="$3"
    mkdir -p "${work_dir}/state/reviews" "${work_dir}/state/sessions" "${work_dir}/state/worktrees" \
        "${work_dir}/config" "${work_dir}/inputs" || return 1
    # An empty repos.conf keeps review-code from reading the user's.
    : > "${work_dir}/config/repos.conf"
    SKILL_ENV=(
        REVIEW_CODE_REVIEW_DIR="${work_dir}/state/reviews"
        CLAUDE_SESSION_DIR="${work_dir}/state/sessions"
        REVIEW_CODE_WORKTREE_DIR="${work_dir}/state/worktrees"
        REVIEW_CODE_CONFIG_DIR="${work_dir}/config"
    )

    if [[ -z "${pr_origin}" ]]; then
        build_crafted_repo "${bench_dir}" "${work_dir}" || return 1
        REVIEW_BASE=$(git -C "${work_dir}/repo" rev-parse main)
        REVIEW_HEAD=$(git -C "${work_dir}/repo" rev-parse HEAD)
        SKILL_TARGET="${CRAFTED_REVIEW_BRANCH}"
        # gh cannot look up an open PR for a repo whose origin is a local path.
        # The skill then marks the base degraded, and --fix applies no fixes.
        SKILL_ENV+=(REVIEW_CODE_SKIP_PR_LOOKUP=1)
        return
    fi

    clone_pr_origin "${pr_origin}" "${work_dir}" || return 1
    # shellcheck disable=SC2034  # read_pr_pins sets pr_number
    local source_url source_sha base_sha pr_org pr_repo pr_number
    read_pr_pins "${bench_dir}" || return 1
    echo "${pr_org}/${pr_repo}  ${work_dir}/repo" > "${work_dir}/config/repos.conf"

    # The fixture's own diff.patch sits next to its answer key. An empty body
    # replaces the live PR description.
    cp "${bench_dir}/diff.patch" "${work_dir}/inputs/diff.patch" || return 1
    : > "${work_dir}/inputs/pr-body.md"
    REVIEW_BASE="${base_sha}"
    REVIEW_HEAD="${source_sha}"
    SKILL_TARGET="${source_url}"
    SKILL_ENV+=(
        REVIEW_CODE_FROZEN_DIFF="${work_dir}/inputs/diff.patch"
        REVIEW_CODE_FROZEN_PR_BODY="${work_dir}/inputs/pr-body.md"
        REVIEW_CODE_PR_SHA="${source_sha}"
    )
}

# List the variables a reviewer must not inherit. EVAL_* leads to the
# answer keys and to clones that hold the fix. The user's own REVIEW_CODE_*
# settings would change the review. The CLAUDE* ones tie it to the Claude Code
# session that started this script.
hidden_variables() {
    compgen -e | grep -E '^(EVAL_.*|REVIEW_CODE_.*|CLAUDECODE|CLAUDE_EFFORT|CLAUDE_PID|CLAUDE_CODE_(ENTRYPOINT|EXECPATH|SESSION_.*|MESSAGING_.*|BRIDGE_.*|CHILD_.*|STARTER_.*))$' || true
}

# Run claude in a work directory's repo.
# Args: $1 = work dir, $2 = rep dir, $3 = prompt, remaining = NAME=value pairs
#       for the reviewer's environment
# Returns: 1 when claude fails or no model answered
run_claude() {
    local work_dir="$1" rep_dir="$2" prompt="$3"
    shift 3
    # The cd below exports OLDPWD even when this script did not inherit it.
    local env_args=(-u OLDPWD) name
    while IFS= read -r name; do
        env_args+=(-u "${name}")
    done < <(hidden_variables)
    local budget_args=()
    [[ -z "${EVAL_BUDGET_USD:-}" ]] || budget_args=(--max-budget-usd "${EVAL_BUDGET_USD}")

    # review-code checks out its own worktree of the repo, and git-lfs would ask
    # the local origin for files it does not have.
    local claude_exit=0 started=${SECONDS}
    (
        cd "${work_dir}/repo" && exec env "${env_args[@]}" "$@" GIT_LFS_SKIP_SMUDGE=1 \
            claude -p "${prompt}" --model "${MODEL}" --output-format json \
            --dangerously-skip-permissions "${budget_args[@]}"
    ) < /dev/null > "${rep_dir}/envelope.json" 2> "${rep_dir}/claude-stderr.txt" || claude_exit=$?
    echo "{\"wall_ms\": $(((SECONDS - started) * 1000))}" > "${rep_dir}/timing.json"

    # A CLI that does not know a slash command exits 0 without running a model.
    if [[ ${claude_exit} -ne 0 ]] \
        || ! jq -e '.is_error != true and (.modelUsage | length) > 0' "${rep_dir}/envelope.json" > /dev/null 2>&1; then
        echo "  Error: the review failed (claude exited with ${claude_exit}); see ${rep_dir}" >&2
        return 1
    fi
}

# Save what the reviewer changed in its repo, which --fix runs do.
# Args: $1 = work dir, $2 = commit under review, $3 = rep dir
save_repo_changes() {
    local repo="$1/repo" patch="$3/changes.patch"
    if ! git -C "${repo}" add --all 2> /dev/null \
        || ! git -C "${repo}" diff --cached --binary "$2" > "${patch}"; then
        echo "  Warning: could not save the reviewer's changes to ${repo}" >&2
    fi
    [[ -s "${patch}" ]] || rm -f "${patch}"
}

# Args: $1 = work dir, $2 = approach, $3 = rep dir
# Returns: 1 when there is no review
save_review() {
    local work_dir="$1" approach="$2" rep_dir="$3" review="$3/review.md"
    if [[ "${approach}" == "skill" ]]; then
        # Reviews sit at <org>/<repo>/<name>.md. The name can be a range instead
        # of the branch. Agent notes sit deeper, in <name>.md.artifacts.
        local review_file
        review_file=$(find "${work_dir}/state/reviews" -mindepth 3 -maxdepth 3 -name '*.md' -type f -print -quit)
        [[ -z "${review_file}" ]] || cp "${review_file}" "${review}"
    else
        jq -r '.result // ""' "${rep_dir}/envelope.json" > "${review}"
    fi
    if [[ ! -s "${review}" ]] || ! grep -q '[^[:space:]]' "${review}"; then
        rm -f "${review}"
        echo "  Error: claude finished without a review; see ${rep_dir}" >&2
        return 1
    fi
}

# Move a review's session files out of Claude Code's own directories, where a
# later repetition could find them. Claude Code names each directory after the
# reviewer's working directory, so the work dir's random name picks out this
# review's.
# Args: $1 = work dir, $2 = rep dir
# Creates: $2/transcripts
collect_transcripts() {
    local name parent dir
    name=$(basename "$1")
    mkdir -p "$2/transcripts" || return 1
    for parent in "${CLAUDE_CONFIG}/projects" "/tmp/claude-$(id -u)"; do
        [[ -d "${parent}" ]] || continue
        while IFS= read -r dir; do
            if [[ "${parent}" == */projects ]]; then
                mv "${dir}" "$2/transcripts/" || return 1
            else
                remove_dirs "${dir}" || return 1
            fi
        done < <(find "${parent}/" -mindepth 1 -maxdepth 1 -type d -iname "*-${name//./-}-*")
    done
}

# Review one fixture once.
# Args: $1 = bench dir, $2 = approach, $3 = rep dir, $4 = empty work dir,
#       $5 = repo from build_pr_origin, or empty for a crafted benchmark
# Returns: 1 when the review failed
run_rep() {
    local bench_dir="$1" approach="$2" rep_dir="$3" work_dir="$4" pr_origin="$5"
    mkdir -p "${rep_dir}"

    local REVIEW_BASE REVIEW_HEAD SKILL_TARGET SKILL_ENV=()
    if ! prepare_work_dir "${bench_dir}" "${work_dir}" "${pr_origin}"; then
        echo "  Error: could not build the review repo" >&2
        return 1
    fi

    local prompt reviewer_env=()
    case "${approach}" in
        skill)
            prompt=$(skill_prompt "${SKILL_TARGET} ${SKILL_FLAGS}")
            reviewer_env=("${SKILL_ENV[@]}")
            ;;
        code-review) prompt="/code-review ${CODE_REVIEW_EFFORT} ${REVIEW_BASE}...${REVIEW_HEAD}" ;;
        baseline) prompt=$(build_baseline_prompt "${bench_dir}") || return 1 ;;
        *) return 1 ;;
    esac

    local status=0
    run_claude "${work_dir}" "${rep_dir}" "${prompt}" "${reviewer_env[@]}" \
        && save_review "${work_dir}" "${approach}" "${rep_dir}" || status=1
    save_repo_changes "${work_dir}" "${REVIEW_HEAD}" "${rep_dir}"
    if [[ "${approach}" == "skill" ]]; then
        mkdir -p "${rep_dir}/state"
        mv "${work_dir}/state/reviews" "${work_dir}/state/sessions" "${rep_dir}/state/"
    fi
    return "${status}"
}

# Args: $1 = file
# Outputs: its SHA-256, or nothing when there is no such file
file_hash() {
    [[ ! -f "$1" ]] || shasum -a 256 "$1" | cut -d' ' -f1
}

# Record what an approach ran with. The models come from the envelopes, because
# --model can be an alias and review-code's agents run on other models too.
# Args: $1 = run ID, $2 = approach, remaining = benchmark IDs
write_manifest() {
    local run_id="$1" approach="$2"
    shift 2
    local run_dir="${RESULTS_DIR}/${run_id}" effort="" flags="" envelope
    case "${approach}" in
        skill) flags="${SKILL_FLAGS}" ;;
        code-review) effort="${CODE_REVIEW_EFFORT}" ;;
        *) ;;
    esac

    local models session_effort
    models=$(for envelope in "${run_dir}"/*/rep-*/envelope.json; do
        jq -c '.modelUsage // {} | keys' "${envelope}" 2> /dev/null || true
    done | jq -s 'add // [] | unique')
    session_effort="${CLAUDE_CODE_EFFORT_LEVEL:-$(jq -r '.effortLevel // ""' "${CLAUDE_CONFIG}/settings.json" 2> /dev/null || true)}"

    local id fixture_hashes
    fixture_hashes=$(for id in "$@"; do
        jq -n --arg id "${id}" --arg sha256 "${SHA256_OF[${id}]}" '{($id): $sha256}'
    done | jq -s 'add')

    # skill_install_sha256 identifies the review-code that ran. skill runs use
    # the installed copy, which can differ from the one at git_sha.
    jq -n \
        --arg run_id "${run_id}" \
        --arg approach "${approach}" \
        --arg effort "${effort}" \
        --arg session_effort "${session_effort}" \
        --arg flags "${flags}" \
        --arg requested_model "${MODEL}" \
        --argjson models "${models}" \
        --arg cli_version "$(claude --version 2> /dev/null || true)" \
        --argjson reps "${REPS}" \
        --arg split "${SPLIT}" \
        --arg fixtures_root "$(recorded_fixture_root)" \
        --argjson fixture_sha256 "${fixture_hashes}" \
        --arg user_claude_md "$(file_hash "${CLAUDE_CONFIG}/CLAUDE.md")" \
        --arg skill_install "$(file_hash "${HOME}/.claude/skills/review-code/.install-manifest")" \
        --arg sha "$(git -C "${REPO_ROOT}" rev-parse HEAD 2> /dev/null || echo "unknown")" \
        --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        'def or_null: if . == "" then null else . end;
        {
            run_id: $run_id,
            approach: $approach,
            effort: ($effort | or_null),
            session_effort: ($session_effort | or_null),
            flags: $flags,
            requested_model: $requested_model,
            models: $models,
            cli_version: ($cli_version | or_null),
            reps: $reps,
            split: $split,
            fixtures_root: $fixtures_root,
            user_claude_md_sha256: ($user_claude_md | or_null),
            skill_install_sha256: ($skill_install | or_null),
            git_sha: $sha,
            timestamp: $timestamp,
            benchmarks: $ARGS.positional,
            fixture_sha256: $fixture_sha256
        }' --args "$@" > "${run_dir}/manifest.json"
}

# Find a benchmark, and build the origin that its reviews clone if it is a PR
# fixture. The reviews share that origin, because copying a large history takes
# minutes and gigabytes.
# Args: $1 = benchmark ID
# Sets: bench_dir and pr_origin, which stays empty for a crafted benchmark
prepare_benchmark() {
    bench_dir=$(resolve_benchmark_dir "$1") || return 1
    [[ -n "$(jq -r '.source_url // ""' "${bench_dir}/metadata.json")" ]] || return 0
    echo "  Copying the PR's history up to its pins…"
    make_scratch_dir || return 1
    pr_origin="${SCRATCH_DIR}/origin.git"
    build_pr_origin "${bench_dir}" "${pr_origin}"
}

# Run every approach's repetitions of one benchmark.
# Args: $1 = benchmark ID, remaining = approaches
# Uses: run_ids and failed, both keyed by approach
run_benchmark() {
    local id="$1"
    shift
    local approach rep rep_dir bench_dir="" pr_origin=""
    echo "Running benchmark: ${id}"
    if ! prepare_benchmark "${id}"; then
        echo "  FAILED: ${id} was not reviewed" >&2
        for approach in "$@"; do
            failed["${approach}"]=$((failed["${approach}"] + REPS))
        done
        remove_scratch_dirs
        return
    fi

    for approach in "$@"; do
        for ((rep = 1; rep <= REPS; rep++)); do
            rep_dir="${RESULTS_DIR}/${run_ids[${approach}]}/${id}/rep-${rep}"
            echo "  ${approach}, rep ${rep} of ${REPS}…"
            if make_scratch_dir && ACTIVE_REP_DIR="${rep_dir}" && run_rep "${bench_dir}" "${approach}" "${rep_dir}" "${SCRATCH_DIR}" "${pr_origin}"; then
                jq -r --slurpfile timing "${rep_dir}/timing.json" '"    $\((.total_cost_usd // 0) * 100 | round / 100), \($timing[0].wall_ms / 1000) s"' "${rep_dir}/envelope.json"
            else
                failed["${approach}"]=$((failed["${approach}"] + 1))
            fi
            [[ -n "${SCRATCH_DIR}" ]] || continue
            if ! collect_transcripts "${SCRATCH_DIR}" "${rep_dir}" || ! remove_dirs "${SCRATCH_DIR}"; then
                # A held-out fixture's stderr goes to a log.
                echo "Error: could not clear ${SCRATCH_DIR}, and the next review could read this one. Stopping." >&3
                exit 1
            fi
            ACTIVE_REP_DIR=""
        done
    done
    remove_scratch_dirs
    echo ""
}

# Fail when this account has a saved /code-review --max-findings choice, which
# applies to every later review that does not pass the flag.
check_code_review_defaults() {
    local config="${HOME}/.claude.json" saved
    [[ -z "${CLAUDE_CONFIG_DIR:-}" ]] || config="${CLAUDE_CONFIG_DIR}/.claude.json"
    [[ -f "${config}" ]] || return 0
    saved=$(jq -r '.codeReviewLastMaxFindings // empty' "${config}") || return 1
    if [[ -n "${saved}" ]]; then
        echo "Error: ${config} has a saved --max-findings ${saved}, so /code-review would not run at its defaults." >&2
        echo "Run /code-review --max-findings default once, then try again." >&2
        return 1
    fi
}

# Split and check a comma-separated --approach value.
# Args: $1 = the value
# Sets: approaches
parse_approaches() {
    local approach seen=","
    IFS=',' read -r -a approaches <<< "$1"
    for approach in "${approaches[@]}"; do
        case "${approach}" in
            skill | code-review | baseline) ;;
            *)
                echo "Error: --approach takes skill, code-review, and baseline, not '${approach}'" >&2
                return 1
                ;;
        esac
        if [[ "${seen}" == *",${approach},"* ]]; then
            echo "Error: --approach names ${approach} twice" >&2
            return 1
        fi
        seen+="${approach},"
    done
}

usage() {
    echo "Usage: run-eval.sh --benchmark <id>[,<id>...] | --all | --category <cat> | --sample"
    echo "       [--fixtures <root>] [--split tune|holdout|all]"
    echo "       [--approach <skill,code-review,baseline>] [--reps <n>] [--model <model>]"
    echo "       [--review-args \"<args>\"]"
}

main() {
    local mode="" target="" approaches=()
    exec 3>&2

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --benchmark)
                mode="single"
                target="${2:?--benchmark requires an ID}"
                shift 2
                ;;
            --all)
                mode="all"
                shift
                ;;
            --category)
                mode="category"
                target="${2:?--category requires a name}"
                shift 2
                ;;
            --sample)
                mode="sample"
                shift
                ;;
            --approach)
                parse_approaches "${2:?--approach requires a value}" || exit 1
                shift 2
                ;;
            --fixtures)
                local root
                root=$(cd "${2:?--fixtures requires a directory}" && pwd -P) || exit 1
                use_fixture_root "${root}"
                shift 2
                ;;
            --split)
                SPLIT="${2:?--split requires a value}"
                if [[ ! "${SPLIT}" =~ ^(tune|holdout|all)$ ]]; then
                    echo "Error: --split takes tune, holdout, or all, not '${SPLIT}'" >&2
                    exit 1
                fi
                shift 2
                ;;
            --reps)
                REPS="${2:?--reps requires a number}"
                if ! [[ "${REPS}" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Error: --reps requires a positive integer, got '${REPS}'" >&2
                    exit 1
                fi
                shift 2
                ;;
            --model)
                MODEL="${2:?--model requires a value}"
                shift 2
                ;;
            --review-args)
                [[ $# -ge 2 ]] || { usage >&2 && exit 1; }
                SKILL_FLAGS="--force${2:+ $2}"
                shift 2
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                exit 1
                ;;
        esac
    done

    if [[ -z "${mode}" ]]; then
        usage >&2
        exit 1
    fi
    if [[ "${SPLIT}" != "tune" && "${mode}" != "all" ]]; then
        echo "Error: --split ${SPLIT} needs --all, because held-out fixtures run only as a whole set" >&2
        exit 1
    fi

    # Validate prerequisites
    if ! command -v claude > /dev/null 2>&1; then
        echo "Error: claude CLI not found" >&2
        exit 1
    fi

    if ! command -v jq > /dev/null 2>&1; then
        echo "Error: jq not found" >&2
        exit 1
    fi

    if [[ ! -f "${REGISTRY}" ]]; then
        echo "Error: registry not found at ${REGISTRY}" >&2
        exit 1
    fi
    read_fixtures || exit 1

    # Collect benchmark IDs to run
    local benchmarks=()
    case "${mode}" in
        single)
            parse_benchmarks "${target}" || exit 1
            ;;
        all | category)
            mapfile -t benchmarks < <(list_benchmarks "${target}")
            ;;
        sample)
            local all_ids=()
            mapfile -t all_ids < <(list_benchmarks)
            if [[ ${#all_ids[@]} -eq 0 ]]; then
                echo "No benchmarks found" >&2
                exit 1
            fi
            local idx=$((RANDOM % ${#all_ids[@]}))
            benchmarks=("${all_ids[${idx}]}")
            echo "Sampled benchmark: ${benchmarks[0]}"
            echo ""
            ;;
        *)
            echo "Error: unhandled mode '${mode}'." >&2
            exit 1
            ;;
    esac

    if [[ ${#benchmarks[@]} -eq 0 ]]; then
        echo "No benchmarks found" >&2
        exit 1
    fi

    if [[ ${#approaches[@]} -eq 0 ]]; then
        approaches=("skill")
        # A sample is a quick look at what the skill adds to a bare prompt.
        [[ "${mode}" != "sample" ]] || approaches+=("baseline")
    fi
    if [[ " ${approaches[*]} " == *" code-review "* ]]; then
        check_code_review_defaults || exit 1
    fi

    local -A run_ids=() failed=()
    local run_id approach id
    run_id=$(generate_run_id)
    local reviews_each=$((${#benchmarks[@]} * REPS))
    echo "Reviews: $((reviews_each * ${#approaches[@]})) (${#benchmarks[@]} benchmark(s) × ${REPS} rep(s) × ${#approaches[@]} approach(es))"
    for approach in "${approaches[@]}"; do
        run_ids["${approach}"]="${run_id}"
        [[ "${approach}" == "skill" ]] || run_ids["${approach}"]+="-${approach}"
        failed["${approach}"]=0
        mkdir -p "${RESULTS_DIR}/${run_ids[${approach}]}"
        # An interrupted run keeps this manifest. A finished run replaces it
        # with one that lists the models that ran.
        write_manifest "${run_ids[${approach}]}" "${approach}" "${benchmarks[@]}"
        echo "Starting eval run: ${run_ids[${approach}]} (approach: ${approach})"
    done
    echo "Benchmarks: $(name_benchmarks "${benchmarks[@]}")"
    echo ""

    local hidden_log="${RESULTS_DIR}/${run_ids[${approaches[0]}]}/held-out.log"
    for id in "${benchmarks[@]}"; do
        run_for_fixture "${id}" "${hidden_log}" "Running" run_benchmark "${id}" "${approaches[@]}"
    done

    local any_failed=0
    for approach in "${approaches[@]}"; do
        write_manifest "${run_ids[${approach}]}" "${approach}" "${benchmarks[@]}"
        echo "Run complete: ${run_ids[${approach}]}"
        echo "Results: ${RESULTS_DIR}/${run_ids[${approach}]}/"
        if [[ ${failed[${approach}]} -gt 0 ]]; then
            echo "${approach}: ${failed[${approach}]} of ${reviews_each} review(s) failed" >&2
            any_failed=1
        fi
    done
    if [[ ${any_failed} -ne 0 && ${HELD_OUT_COUNT} -gt 0 ]]; then
        echo "${hidden_log} says what happened to the held-out fixtures" >&2
    fi
    exit "${any_failed}"
}

main "$@"
