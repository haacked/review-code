#!/usr/bin/env bash
# report.sh - Display eval score trends from history
#
# Usage:
#   report.sh                          Show all scores
#   report.sh --last <N>               Show last N runs
#   report.sh --compare <sha1> <sha2>  Compare two git SHAs
#   report.sh --benchmark <id>         Filter by benchmark
#   report.sh --compare-approaches     Compare skill vs baseline scores

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EVALS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HISTORY_FILE="${EVALS_DIR}/history/scores.jsonl"

# ANSI colors
BOLD='\033[1m'
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# Read the score history. The LLM matcher's result replaces the keyword matcher's
# in each score that has one.
read_history() {
    jq -c '.pattern_matching = (.matching // .pattern_matching)' "${HISTORY_FILE}"
}

# Format a score with color: green >= 0.7, yellow >= 0.4, red < 0.4
color_score() {
    local score="$1"
    if [[ "${score}" == "-" ]]; then
        echo "-"
    elif (($(echo "${score} >= 0.7" | bc -l))); then
        echo -e "${GREEN}${score}${NC}"
    elif (($(echo "${score} >= 0.4" | bc -l))); then
        echo -e "${YELLOW}${score}${NC}"
    else
        echo -e "${RED}${score}${NC}"
    fi
}

# Show a table of scores
# Args: stdin = JSONL lines to display
show_table() {
    # Print header
    printf "${BOLD}%-22s %-10s %-20s %-4s %-10s %-8s %-8s %-8s %-8s %-10s${NC}\n" \
        "Run" "Approach" "Benchmark" "Rep" "SHA" "Recall" "Precis." "LLM" "Read." "Composite"
    printf "%-22s %-10s %-20s %-4s %-10s %-8s %-8s %-8s %-8s %-10s\n" \
        "$(printf '─%.0s' {1..22})" \
        "$(printf '─%.0s' {1..10})" \
        "$(printf '─%.0s' {1..20})" \
        "$(printf '─%.0s' {1..4})" \
        "$(printf '─%.0s' {1..10})" \
        "$(printf '─%.0s' {1..8})" \
        "$(printf '─%.0s' {1..8})" \
        "$(printf '─%.0s' {1..8})" \
        "$(printf '─%.0s' {1..8})" \
        "$(printf '─%.0s' {1..10})"

    while IFS= read -r line; do
        local run_id approach benchmark rep sha recall precision llm readability composite
        run_id=$(echo "${line}" | jq -r '.run_id')
        approach=$(echo "${line}" | jq -r '.approach // "skill"')
        benchmark=$(echo "${line}" | jq -r '.benchmark_id')
        rep=$(echo "${line}" | jq -r '.rep // 1')
        sha=$(echo "${line}" | jq -r '.git_sha' | head -c 8)
        recall=$(echo "${line}" | jq -r '.pattern_matching.recall.weighted')
        precision=$(echo "${line}" | jq -r '.pattern_matching.precision.ratio')
        llm=$(echo "${line}" | jq -r '.llm_judge.overall_quality')
        readability=$(echo "${line}" | jq -r '.readability.mean // "-"')
        composite=$(echo "${line}" | jq -r '.composite_score // "-"')

        # Truncate long fields
        run_id="${run_id:0:22}"
        benchmark="${benchmark:0:20}"

        printf "%-22s %-10s %-20s %-4s %-10s %-8s %-8s %-8s %-8s " \
            "${run_id}" "${approach}" "${benchmark}" "${rep}" "${sha}" "${recall}" "${precision}" "${llm}" "${readability}"
        color_score "${composite}"
    done
}

# Show aggregate stats for a set of scores
# Args: stdin = JSONL lines
show_aggregate() {
    local lines
    lines=$(cat)

    if [[ -z "${lines}" ]]; then
        echo "No scores found."
        return
    fi

    local count
    count=$(echo "${lines}" | wc -l | tr -d ' ')

    local total_composite=0
    local composite_count=0
    local total_recall=0
    local total_precision=0
    local total_readability=0
    local readability_count=0

    while IFS= read -r line; do
        local c r p rd
        c=$(echo "${line}" | jq -r '.composite_score // empty')
        r=$(echo "${line}" | jq -r '.pattern_matching.recall.weighted')
        p=$(echo "${line}" | jq -r '.pattern_matching.precision.ratio')
        # A code-review run has no composite score.
        if [[ -n "${c}" ]]; then
            total_composite=$(echo "${total_composite} + ${c}" | bc)
            composite_count=$((composite_count + 1))
        fi
        total_recall=$(echo "${total_recall} + ${r}" | bc)
        total_precision=$(echo "${total_precision} + ${p}" | bc)
        # Readability landed later than the other scores; average only the
        # lines that have a scored value (count > 0), so old history and
        # --no-llm runs don't drag the average down.
        rd=$(echo "${line}" | jq -r 'if (.readability.mean | type) == "number" and (.readability.count // 0) > 0 then .readability.mean else empty end')
        if [[ -n "${rd}" ]]; then
            total_readability=$(echo "${total_readability} + ${rd}" | bc)
            readability_count=$((readability_count + 1))
        fi
    done <<< "${lines}"

    local avg_composite="-" avg_recall avg_precision
    if [[ ${composite_count} -gt 0 ]]; then
        avg_composite=$(echo "scale=2; ${total_composite} / ${composite_count}" | bc)
    fi
    avg_recall=$(echo "scale=2; ${total_recall} / ${count}" | bc)
    avg_precision=$(echo "scale=2; ${total_precision} / ${count}" | bc)

    local avg_readability="-"
    if [[ ${readability_count} -gt 0 ]]; then
        avg_readability=$(echo "scale=2; ${total_readability} / ${readability_count}" | bc)
    fi

    echo ""
    echo -e "${BOLD}Aggregate (${count} scores):${NC}"
    printf "  Avg Recall:      %s\n" "${avg_recall}"
    printf "  Avg Precision:   %s\n" "${avg_precision}"
    printf "  Avg Readability: %s\n" "${avg_readability}"
    printf "  Avg Composite:   "
    color_score "${avg_composite}"
}

# Average the repetitions of the most recently scored run of one benchmark. When
# a repetition was scored twice, its later score counts.
# Args: $1 = benchmark ID, stdin = one approach's JSONL lines
# Outputs: one score object, or nothing when there are no lines
latest_run_mean() {
    jq -sc --arg id "$1" '
        def mean: if length == 0 then null else add / length * 100 | round / 100 end;
        map(select(.benchmark_id == $id))
        | if length == 0 then empty else . end
        | .[-1].run_id as $run
        | map(select(.run_id == $run)) | group_by(.rep // 1) | map(.[-1])
        | {
            pattern_matching: {
                recall: {weighted: (map(.pattern_matching.recall.weighted) | mean)},
                precision: {ratio: (map(.pattern_matching.precision.ratio) | mean)}
            },
            readability: {mean: (map(.readability | select((.count // 0) > 0) | .mean) | mean)},
            composite_score: (map(.composite_score) | mean)
        }'
}

# Compare skill vs baseline approaches side by side
compare_approaches() {
    local history_data="$1"

    local skill_data baseline_data
    skill_data=$(echo "${history_data}" | jq -c 'select(.approach == "skill" or .approach == null)' 2> /dev/null || true)
    baseline_data=$(echo "${history_data}" | jq -c 'select(.approach == "baseline")' 2> /dev/null || true)

    if [[ -z "${baseline_data}" ]]; then
        echo "No baseline scores found. Run benchmarks with --approach baseline first."
        return
    fi

    # Show per-benchmark comparison
    echo -e "${BOLD}Per-Benchmark Comparison (skill vs baseline):${NC}"
    echo ""
    printf "${BOLD}%-25s %-10s %-8s %-8s %-8s %-10s${NC}\n" \
        "Benchmark" "Approach" "Recall" "Precis." "Read." "Composite"
    printf "%-25s %-10s %-8s %-8s %-8s %-10s\n" \
        "$(printf '─%.0s' {1..25})" \
        "$(printf '─%.0s' {1..10})" \
        "$(printf '─%.0s' {1..8})" \
        "$(printf '─%.0s' {1..8})" \
        "$(printf '─%.0s' {1..8})" \
        "$(printf '─%.0s' {1..10})"

    # Get unique benchmark IDs that have both approaches
    local benchmark_ids
    benchmark_ids=$(echo "${history_data}" | jq -r '.benchmark_id' | sort -u)

    while IFS= read -r bid; do
        [[ -z "${bid}" ]] && continue

        local skill_line baseline_line
        skill_line=$(echo "${skill_data}" | latest_run_mean "${bid}")
        baseline_line=$(echo "${baseline_data}" | latest_run_mean "${bid}")

        if [[ -n "${skill_line}" ]]; then
            local s_recall s_precision s_readability s_composite
            s_recall=$(echo "${skill_line}" | jq -r '.pattern_matching.recall.weighted')
            s_precision=$(echo "${skill_line}" | jq -r '.pattern_matching.precision.ratio')
            s_readability=$(echo "${skill_line}" | jq -r '.readability.mean // "-"')
            s_composite=$(echo "${skill_line}" | jq -r '.composite_score')
            printf "%-25s %-10s %-8s %-8s %-8s " "${bid:0:25}" "skill" "${s_recall}" "${s_precision}" "${s_readability}"
            color_score "${s_composite}"
        fi

        if [[ -n "${baseline_line}" ]]; then
            local b_recall b_precision b_readability b_composite
            b_recall=$(echo "${baseline_line}" | jq -r '.pattern_matching.recall.weighted')
            b_precision=$(echo "${baseline_line}" | jq -r '.pattern_matching.precision.ratio')
            b_readability=$(echo "${baseline_line}" | jq -r '.readability.mean // "-"')
            b_composite=$(echo "${baseline_line}" | jq -r '.composite_score')
            printf "%-25s %-10s %-8s %-8s %-8s " "" "baseline" "${b_recall}" "${b_precision}" "${b_readability}"
            color_score "${b_composite}"
        fi

        # Show delta if both exist
        if [[ -n "${skill_line}" ]] && [[ -n "${baseline_line}" ]]; then
            local delta
            delta=$(echo "scale=2; ${s_composite} - ${b_composite}" | bc)
            local sign=""
            if (($(echo "${delta} > 0" | bc -l))); then
                sign="+"
            fi
            printf "%-25s %-10s %-8s %-8s %-8s " "" "delta" "" "" ""
            if (($(echo "${delta} >= 0" | bc -l))); then
                echo -e "${GREEN}${sign}${delta}${NC}"
            else
                echo -e "${RED}${delta}${NC}"
            fi
        fi
    done <<< "${benchmark_ids}"

    # Aggregate comparison
    echo ""
    echo -e "${BOLD}Aggregate Comparison:${NC}"
    echo ""

    for a in "skill" "baseline"; do
        local data
        if [[ "${a}" == "skill" ]]; then
            data="${skill_data}"
        else
            data="${baseline_data}"
        fi

        if [[ -z "${data}" ]]; then
            continue
        fi

        local count=0 total_recall=0 total_precision=0 total_composite=0
        local total_readability=0 readability_count=0
        while IFS= read -r line; do
            [[ -z "${line}" ]] && continue
            local r p c rd
            r=$(echo "${line}" | jq -r '.pattern_matching.recall.weighted')
            p=$(echo "${line}" | jq -r '.pattern_matching.precision.ratio')
            c=$(echo "${line}" | jq -r '.composite_score')
            total_recall=$(echo "${total_recall} + ${r}" | bc)
            total_precision=$(echo "${total_precision} + ${p}" | bc)
            total_composite=$(echo "${total_composite} + ${c}" | bc)
            count=$((count + 1))
            rd=$(echo "${line}" | jq -r 'if (.readability.mean | type) == "number" and (.readability.count // 0) > 0 then .readability.mean else empty end')
            if [[ -n "${rd}" ]]; then
                total_readability=$(echo "${total_readability} + ${rd}" | bc)
                readability_count=$((readability_count + 1))
            fi
        done <<< "${data}"

        if [[ ${count} -gt 0 ]]; then
            local avg_recall avg_precision avg_composite
            avg_recall=$(echo "scale=2; ${total_recall} / ${count}" | bc)
            avg_precision=$(echo "scale=2; ${total_precision} / ${count}" | bc)
            avg_composite=$(echo "scale=2; ${total_composite} / ${count}" | bc)

            local avg_readability="-"
            if [[ ${readability_count} -gt 0 ]]; then
                avg_readability=$(echo "scale=2; ${total_readability} / ${readability_count}" | bc)
            fi

            echo -e "  ${BOLD}${a}${NC} (${count} scores):"
            printf "    Avg Recall:      %s\n" "${avg_recall}"
            printf "    Avg Precision:   %s\n" "${avg_precision}"
            printf "    Avg Readability: %s\n" "${avg_readability}"
            printf "    Avg Composite:   "
            color_score "${avg_composite}"
        fi
    done
}

# Compare two git SHAs
compare_shas() {
    local sha1="$1"
    local sha2="$2"

    echo -e "${BOLD}Comparing ${CYAN}${sha1:0:8}${NC}${BOLD} vs ${CYAN}${sha2:0:8}${NC}"
    echo ""

    echo -e "${BOLD}SHA: ${sha1:0:8}${NC}"
    read_history | grep "\"git_sha\":\"${sha1}" | show_table

    local lines1
    lines1=$(read_history | grep "\"git_sha\":\"${sha1}" || true)
    if [[ -n "${lines1}" ]]; then
        echo "${lines1}" | show_aggregate
    fi

    echo ""
    echo -e "${BOLD}SHA: ${sha2:0:8}${NC}"
    read_history | grep "\"git_sha\":\"${sha2}" | show_table

    local lines2
    lines2=$(read_history | grep "\"git_sha\":\"${sha2}" || true)
    if [[ -n "${lines2}" ]]; then
        echo "${lines2}" | show_aggregate
    fi
}

main() {
    # Validate prerequisites
    for cmd in jq bc; do
        if ! command -v "${cmd}" > /dev/null 2>&1; then
            echo "Error: ${cmd} not found" >&2
            exit 1
        fi
    done

    if [[ ! -f "${HISTORY_FILE}" ]]; then
        echo "No score history found at ${HISTORY_FILE}"
        echo "Run evaluations first with: evals/scripts/run-eval.sh --all"
        exit 0
    fi

    local mode="" last_n="" sha1="" sha2="" benchmark_filter=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --last)
                mode="last"
                last_n="${2:?--last requires a number}"
                if ! [[ "${last_n}" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Error: --last requires a positive integer, got '${last_n}'" >&2
                    exit 1
                fi
                shift 2
                ;;
            --compare)
                mode="compare"
                sha1="${2:?--compare requires two SHAs}"
                sha2="${3:?--compare requires two SHAs}"
                shift 3
                ;;
            --benchmark)
                benchmark_filter="${2:?--benchmark requires an ID}"
                shift 2
                ;;
            --compare-approaches)
                mode="compare-approaches"
                shift
                ;;
            -h | --help)
                echo "Usage: report.sh [--last N] [--compare sha1 sha2] [--benchmark id] [--compare-approaches]"
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                exit 1
                ;;
        esac
    done

    # Apply benchmark filter
    local history_data
    if [[ -n "${benchmark_filter}" ]]; then
        history_data=$(read_history | grep "\"benchmark_id\":\"${benchmark_filter}\"" || true)
        if [[ -z "${history_data}" ]]; then
            echo "No scores found for benchmark: ${benchmark_filter}"
            exit 0
        fi
    else
        history_data=$(read_history)
    fi

    case "${mode}" in
        "compare-approaches")
            compare_approaches "${history_data}"
            ;;
        "compare")
            compare_shas "${sha1}" "${sha2}"
            ;;
        "last")
            echo -e "${BOLD}Last ${last_n} scores:${NC}"
            echo ""
            local lines
            lines=$(echo "${history_data}" | tail -n "${last_n}")
            echo "${lines}" | show_table
            echo "${lines}" | show_aggregate
            ;;
        *)
            echo -e "${BOLD}All scores:${NC}"
            echo ""
            echo "${history_data}" | show_table
            echo "${history_data}" | show_aggregate
            ;;
    esac
}

main "$@"
