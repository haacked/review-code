#!/usr/bin/env bash
# run-eval.sh - Run review-code benchmarks through Claude
#
# Usage:
#   run-eval.sh --benchmark <id>     Run a single benchmark
#   run-eval.sh --all                Run all benchmarks
#   run-eval.sh --category <cat>     Run all benchmarks in a category
#   run-eval.sh --sample             Run one random benchmark
#
# Options:
#   --approach <skill|baseline>      Review approach (default: skill)
#                                    skill = full /review-code skill
#                                    baseline = bare Claude prompt with diff
#                                    When omitted with --sample, runs both
#   --review-args "<args>"           Extra /review-code arguments for skill runs,
#                                    split on whitespace and added after
#                                    `<target> --force` (e.g. "--fix" or
#                                    "--reviewers correctness,testing").
#
# Crafted benchmarks: builds a fresh repo whose main holds base.patch and whose
# branch adds diff.patch, and reviews that branch via `claude -p`.
# Real-world PR benchmarks: reviews via PR URL directly (no patch needed)
# Results are saved to evals/results/<run-id>/<benchmark-id>/. Each skill run
# keeps its review files, session state, PR worktrees, and crafted review repo in
# a new directory under $TMPDIR, so a run never reads or replaces the installed
# skill's reviews of the same PR. The result directory's work-dir file names it.
# The system's temp cleaner removes it, so copy anything worth keeping.
#
# Environment:
#   EVAL_BUDGET_USD    Per-benchmark budget cap, overriding each benchmark's
#                      metadata (default: no cap). A benchmark killed mid-review
#                      by a cap produces an unscoreable partial result, so caps
#                      are opt-in.

set -euo pipefail
# Bash 5.2+ expands each & in a ${var//pattern/replacement} replacement to the
# matched text. That turns && in a benchmark diff into {diff_content}{diff_content}.
# Older bash has no such option. The || true discards the shopt error there.
shopt -u patsub_replacement 2> /dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EVALS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${EVALS_DIR}/.." && pwd)"
RESULTS_DIR="${EVALS_DIR}/results"
REVIEW_ARGS=""
BASELINE_PROMPT="${EVALS_DIR}/prompts/baseline.md"

source "${SCRIPT_DIR}/helpers/eval-helpers.sh"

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

# List benchmark IDs, optionally filtered by category
list_benchmarks() {
    local category="${1:-}"
    if [[ -n "${category}" ]]; then
        jq -r --arg cat "${category}" '.benchmarks[] | select(.category == $cat) | .id' "${REGISTRY}"
    else
        jq -r '.benchmarks[].id' "${REGISTRY}"
    fi
}

# Build the baseline prompt by reading the diff and inserting it into the template.
# For PR benchmarks, also includes PR title/description if available.
# Args: $1 = bench dir, $2 = diff content
# Outputs: prompt string on stdout
build_baseline_prompt() {
    local bench_dir="$1"
    local diff_content="$2"

    local template
    template=$(cat "${BASELINE_PROMPT}")

    # Replace the {diff_content} placeholder with an actual diff block
    local prompt="${template//\{diff_content\}/<diff>
${diff_content}
</diff>}"

    # For PR benchmarks, prepend title/description for context
    local pr_title pr_description
    pr_title=$(jq -r '.name // empty' "${bench_dir}/metadata.json" 2> /dev/null)
    # The metadata description can name the bug the answer key expects.
    # pr-body.md is the description the skill approach sees.
    if [[ -f "${bench_dir}/pr-body.md" ]]; then
        pr_description=$(cat "${bench_dir}/pr-body.md")
    else
        pr_description=$(jq -r '.description // empty' "${bench_dir}/metadata.json" 2> /dev/null)
    fi

    if [[ -n "${pr_title}" ]] || [[ -n "${pr_description}" ]]; then
        local context=""
        [[ -n "${pr_title}" ]] && context+="PR Title: ${pr_title}"$'\n'
        [[ -n "${pr_description}" ]] && context+="PR Description: ${pr_description}"$'\n'
        prompt="${context}"$'\n'"${prompt}"
    fi

    echo "${prompt}"
}

# Run a baseline review: pass the diff directly to Claude with a bare prompt.
# Args: $1 = benchmark ID, $2 = bench dir, $3 = result dir, $4 = budget
run_baseline_benchmark() {
    local id="$1"
    local bench_dir="$2"
    local result_dir="$3"
    local budget="${4:-}"

    local diff_content
    diff_content=$(read_benchmark_diff "${bench_dir}") || return 1

    local prompt
    prompt=$(build_baseline_prompt "${bench_dir}" "${diff_content}")

    echo "  Running baseline review (bare prompt)..."
    echo "  Budget: ${budget:+\$}${budget:-none}"

    local budget_args=()
    [[ -z "${budget}" ]] || budget_args=(--max-budget-usd "${budget}")

    local claude_exit=0
    env -u CLAUDECODE claude -p "${prompt}" \
        --dangerously-skip-permissions \
        "${budget_args[@]}" \
        > "${result_dir}/claude-output.txt" 2>&1 || claude_exit=$?

    if [[ ${claude_exit} -ne 0 ]]; then
        echo "  Warning: claude exited with code ${claude_exit}" >&2
    fi

    # The baseline output is the review itself
    # Extract everything after any system preamble
    cp "${result_dir}/claude-output.txt" "${result_dir}/review.md"
    echo "  Review saved to ${result_dir}/review.md"
    echo "  Done with ${id} (baseline)"
}

# Run a single benchmark and save the review output.
# Dispatches between crafted (review a branch in a fresh repo) and real-world PR
# (review via PR URL) modes based on whether the metadata has a source field.
# Args: $1 = benchmark ID, $2 = run ID, $3 = approach (skill or baseline)
run_benchmark() {
    local id="$1"
    local run_id="$2"
    local approach="${3:-skill}"

    local bench_dir
    bench_dir=$(resolve_benchmark_dir "${id}") || return 1

    local result_dir="${RESULTS_DIR}/${run_id}/${id}"
    mkdir -p "${result_dir}"

    # Budget cap: EVAL_BUDGET_USD or none. Benchmark metadata budget_usd is
    # ignored; a cap that kills a run mid-review leaves a partial result that
    # scores as a false regression.
    local budget="${EVAL_BUDGET_USD:-}"

    if [[ "${approach}" == "baseline" ]]; then
        run_baseline_benchmark "${id}" "${bench_dir}" "${result_dir}" "${budget}"
        return
    fi

    # The crafted repo is the reviewer's working directory, and agent prompts
    # name files in the session directory. Under this checkout, a reviewer could
    # read every answer key in a parent directory. Claude Code would also load
    # this repo's CLAUDE.md into the reviewer's context. A random name outside
    # the checkout tells the reviewer nothing about the benchmark.
    local tmp_root="${TMPDIR:-/tmp}"
    local work_dir
    work_dir=$(mktemp -d "${tmp_root%/}/review-eval.XXXXXX")
    echo "${work_dir}" > "${result_dir}/work-dir"

    # With the installed skill's roots, a benchmark of a PR the user has already
    # reviewed finds the user's pr-<N>.md. The skill then asks whether to
    # overwrite or append to it. Overwriting deletes the user's review, and
    # appending turns the benchmark into a re-review of that file. Separate
    # roots per benchmark also keep concurrent runs out of each other's sessions.
    local state_dir="${work_dir}/state"
    mkdir -p "${state_dir}/reviews" "${state_dir}/sessions" "${state_dir}/worktrees"
    export REVIEW_CODE_REVIEW_DIR="${state_dir}/reviews"
    export CLAUDE_SESSION_DIR="${state_dir}/sessions"
    export REVIEW_CODE_WORKTREE_DIR="${state_dir}/worktrees"

    # Check if this is a real-world PR benchmark (has source_url in metadata)
    local source_url
    source_url=$(jq -r '.source_url // empty' "${bench_dir}/metadata.json" 2> /dev/null)

    if [[ -n "${source_url}" ]]; then
        run_pr_benchmark "${id}" "${bench_dir}" "${result_dir}" "${source_url}" "${budget}"
    else
        run_crafted_benchmark "${id}" "${bench_dir}" "${result_dir}" "${work_dir}" "${budget}"
    fi
}

# Run a real-world PR benchmark by reviewing the PR URL directly
# Args: $1 = benchmark ID, $2 = bench dir, $3 = result dir, $4 = PR URL, $5 = budget
run_pr_benchmark() {
    local id="$1"
    local bench_dir="$2"
    local result_dir="$3"
    local pr_url="$4"
    local budget="${5:-}"

    local pr_org pr_repo pr_number
    if ! parse_benchmark_pr_url "${pr_url}"; then
        echo "  Error: ${pr_url} is not a GitHub PR URL" >&2
        return 1
    fi

    echo "  Reviewing PR ${pr_url}…"

    # If the benchmark has a frozen diff, tell the reviewer to use it instead of
    # fetching the latest diff from GitHub. This lets us evaluate against the
    # original (pre-fix) code even after the PR author pushes corrections.
    local frozen_diff source_sha
    frozen_diff=$(jq -r '.frozen_diff // false' "${bench_dir}/metadata.json" 2> /dev/null)
    source_sha=$(jq -r '.source_sha // ""' "${bench_dir}/metadata.json" 2> /dev/null)

    # A frozen diff alone leaves the checkout on the PR's current head. Agents
    # verify every line by reading the file there. On an open PR that means they
    # read the author's later corrections and drop the findings the answer key
    # expects. source_sha pins the checkout to the commit the diff came from, so
    # this function refuses a frozen fixture without one.
    local frozen_env=()
    if [[ "${frozen_diff}" == "true" ]]; then
        if [[ -z "${source_sha}" ]]; then
            echo "  Error: frozen_diff is true but metadata.json has no source_sha" >&2
            return 1
        fi
        if [[ ! -f "${bench_dir}/diff.patch" ]]; then
            echo "  Error: frozen_diff is true but ${bench_dir}/diff.patch not found" >&2
            return 1
        fi
        frozen_env=(REVIEW_CODE_FROZEN_DIFF="${bench_dir}/diff.patch")
        echo "  Using frozen diff from ${bench_dir}/diff.patch"
    fi
    if [[ -n "${source_sha}" ]]; then
        frozen_env+=(REVIEW_CODE_PR_SHA="${source_sha}")
        echo "  Pinning checkout to ${source_sha}"
    fi

    # The live PR description can describe fixes made after source_sha.
    # pr-body.md holds the description as it read at source_sha.
    if [[ -f "${bench_dir}/pr-body.md" ]]; then
        frozen_env+=(REVIEW_CODE_FROZEN_PR_BODY="${bench_dir}/pr-body.md")
        echo "  Using frozen PR description from ${bench_dir}/pr-body.md"
    fi

    # Run the review via claude -p using the PR URL.
    # Unset CLAUDECODE to allow running inside an existing Claude Code session.
    echo "  Budget: ${budget:+\$}${budget:-none}"
    local budget_args=()
    [[ -z "${budget}" ]] || budget_args=(--max-budget-usd "${budget}")
    local claude_exit=0
    env -u CLAUDECODE "${frozen_env[@]}" claude -p "$(skill_prompt "${pr_url} --force${REVIEW_ARGS:+ ${REVIEW_ARGS}}")" \
        --dangerously-skip-permissions \
        "${budget_args[@]}" \
        > "${result_dir}/claude-output.txt" 2>&1 || claude_exit=$?

    if [[ ${claude_exit} -ne 0 ]]; then
        echo "  Warning: claude exited with code ${claude_exit}" >&2
    fi

    # The skill removes its PR worktree when the review finishes. A run that
    # dies first leaves the checkout behind and registered in the local clone,
    # where the installed skill's stale-worktree cleanup never looks.
    local leftover
    while IFS= read -r leftover; do
        echo "  Warning: review left a worktree at ${leftover}; remove it with git worktree remove" >&2
    done < <(find "${REVIEW_CODE_WORKTREE_DIR}" -mindepth 3 -maxdepth 3 -type d 2> /dev/null)

    # The review file is saved under the PR's org/repo
    local review_file="${REVIEW_CODE_REVIEW_DIR}/${pr_org}/${pr_repo}/pr-${pr_number}.md"
    if [[ -f "${review_file}" ]]; then
        cp "${review_file}" "${result_dir}/review.md"
        echo "  Review saved to ${result_dir}/review.md"
    else
        echo "  Warning: review file not found at ${review_file}" >&2
        # Fallback: search for any file matching the PR number
        local found
        found=$(find "${REVIEW_CODE_REVIEW_DIR}/${pr_org}/${pr_repo}" -name "*${pr_number}*" -type f 2> /dev/null | head -1)
        if [[ -n "${found}" ]]; then
            cp "${found}" "${result_dir}/review.md"
            echo "  Found review at ${found}"
        else
            echo "  No review output found" >&2
        fi
    fi

    echo "  Done with ${id}"
}

# Run a crafted benchmark in a fresh repo built by build_crafted_repo. The repo
# holds only the fixture's code. The base code is on main, so the reviewer
# treats it as already shipped.
# Args: $1 = benchmark ID, $2 = bench dir, $3 = result dir, $4 = work dir,
#       $5 = budget
run_crafted_benchmark() {
    local id="$1"
    local bench_dir="$2"
    local result_dir="$3"
    local work_dir="$4"
    local budget="${5:-}"

    echo "  Building the review repo for ${id} in ${work_dir}…"
    if ! build_crafted_repo "${bench_dir}" "${work_dir}"; then
        echo "  Error: base.patch and diff.patch for ${id} do not build a review repo" >&2
        return 1
    fi

    echo "  Running review on ${CRAFTED_REVIEW_BRANCH} (${id})…"

    # Unset CLAUDECODE to allow running inside an existing Claude Code session.
    # gh cannot look up an open PR for a repo whose origin is a local path. The
    # skill then marks the base degraded. With a degraded base, --fix applies no
    # fixes.
    echo "  Budget: ${budget:+\$}${budget:-none}"
    local budget_args=()
    [[ -z "${budget}" ]] || budget_args=(--max-budget-usd "${budget}")
    local claude_exit=0
    (
        cd "${work_dir}/repo" \
            && env -u CLAUDECODE REVIEW_CODE_SKIP_PR_LOOKUP=1 claude -p "$(skill_prompt "${CRAFTED_REVIEW_BRANCH} --force${REVIEW_ARGS:+ ${REVIEW_ARGS}}")" \
                --dangerously-skip-permissions \
                "${budget_args[@]}"
    ) > "${result_dir}/claude-output.txt" 2>&1 || claude_exit=$?

    if [[ ${claude_exit} -ne 0 ]]; then
        echo "  Warning: claude exited with code ${claude_exit}" >&2
    fi

    # Only this run writes to the review directory, so its one review is this
    # run's. The skill files the review under unknown/unknown because origin is a
    # local path. It may also name the review after a range instead of the
    # branch. Reviews sit at <org>/<repo>/<name>.md. Agent notes sit one level
    # deeper, in <name>.md.artifacts.
    local review_file
    review_file=$(find "${REVIEW_CODE_REVIEW_DIR}" -mindepth 3 -maxdepth 3 -name '*.md' -type f -print -quit 2> /dev/null)

    if [[ -n "${review_file}" ]]; then
        cp "${review_file}" "${result_dir}/review.md"
        echo "  Review saved to ${result_dir}/review.md"
    else
        echo "  Warning: no review output found for ${id}" >&2
    fi

    echo "  Done with ${id}"
}

# Write a run manifest with metadata
# Args: $1 = run ID, $2 = approach, remaining = benchmark IDs
write_manifest() {
    local run_id="$1"
    local approach="$2"
    shift 2
    local benchmarks=("$@")

    local manifest="${RESULTS_DIR}/${run_id}/manifest.json"
    local sha model timestamp
    sha=$(git -C "${REPO_ROOT}" rev-parse HEAD 2> /dev/null || echo "unknown")
    model=$(claude --version 2> /dev/null || echo "unknown")
    timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    local benchmark_json="[]"
    for b in "${benchmarks[@]}"; do
        benchmark_json=$(echo "${benchmark_json}" | jq --arg id "${b}" '. + [$id]')
    done

    jq -n \
        --arg run_id "${run_id}" \
        --arg approach "${approach}" \
        --arg sha "${sha}" \
        --arg model "${model}" \
        --arg timestamp "${timestamp}" \
        --arg review_args "${REVIEW_ARGS}" \
        --argjson benchmarks "${benchmark_json}" \
        '{
            run_id: $run_id,
            approach: $approach,
            review_args: $review_args,
            git_sha: $sha,
            model: $model,
            timestamp: $timestamp,
            benchmarks: $benchmarks
        }' > "${manifest}"
}

# Run a set of benchmarks with a given approach and return the run ID.
# Args: $1 = approach, remaining = benchmark IDs
# Outputs: run ID on stdout (after all status messages on stderr)
run_with_approach() {
    local approach="$1"
    shift
    local benchmarks=("$@")

    local run_id
    run_id=$(generate_run_id)
    # Add approach suffix to distinguish parallel runs
    if [[ "${approach}" != "skill" ]]; then
        run_id="${run_id}-${approach}"
    fi

    echo "Starting eval run: ${run_id} (approach: ${approach}${REVIEW_ARGS:+, review args: ${REVIEW_ARGS}})"
    echo "Benchmarks: ${benchmarks[*]}"
    echo ""

    local failed=0
    for id in "${benchmarks[@]}"; do
        echo "Running benchmark: ${id}"
        if ! run_benchmark "${id}" "${run_id}" "${approach}"; then
            echo "  FAILED: ${id}" >&2
            ((failed++))
        fi
        echo ""
    done

    write_manifest "${run_id}" "${approach}" "${benchmarks[@]}"

    echo "Run complete: ${run_id}"
    echo "Results: ${RESULTS_DIR}/${run_id}/"
    if [[ ${failed} -gt 0 ]]; then
        echo "${failed} benchmark(s) failed" >&2
    fi

    return "${failed}"
}

main() {
    local mode="" target="" approach=""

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
                approach="${2:?--approach requires a value (skill or baseline)}"
                if [[ "${approach}" != "skill" ]] && [[ "${approach}" != "baseline" ]]; then
                    echo "Error: --approach must be 'skill' or 'baseline'" >&2
                    exit 1
                fi
                shift 2
                ;;
            --review-args)
                REVIEW_ARGS="${2?--review-args requires a value}"
                shift 2
                ;;
            -h | --help)
                echo "Usage: run-eval.sh --benchmark <id> | --all | --category <cat> | --sample"
                echo "       [--approach <skill|baseline>] [--review-args \"<args>\"]"
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                exit 1
                ;;
        esac
    done

    if [[ -z "${mode}" ]]; then
        echo "Usage: run-eval.sh --benchmark <id> | --all | --category <cat> | --sample" >&2
        echo "       [--approach <skill|baseline>] [--review-args \"<args>\"]" >&2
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

    # Collect benchmark IDs to run
    local benchmarks=()
    case "${mode}" in
        single)
            benchmarks=("${target}")
            ;;
        all)
            while IFS= read -r id; do
                benchmarks+=("${id}")
            done < <(list_benchmarks)
            ;;
        category)
            while IFS= read -r id; do
                benchmarks+=("${id}")
            done < <(list_benchmarks "${target}")
            ;;
        sample)
            local all_ids=()
            while IFS= read -r id; do
                all_ids+=("${id}")
            done < <(list_benchmarks)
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

    # Determine which approaches to run
    local approaches=()
    if [[ -n "${approach}" ]]; then
        approaches=("${approach}")
    elif [[ "${mode}" == "sample" ]]; then
        # --sample without --approach runs both for direct comparison
        approaches=("skill" "baseline")
    else
        approaches=("skill")
    fi

    local total_failed=0
    for a in "${approaches[@]}"; do
        if ! run_with_approach "${a}" "${benchmarks[@]}"; then
            ((total_failed++))
        fi
    done

    if [[ ${total_failed} -gt 0 ]]; then
        exit 1
    fi
}

main "$@"
