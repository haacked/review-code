#!/usr/bin/env python3
"""Say for each metric whether run B is better than run A, worse, or within noise.

Usage: compare-eval.py <run-a> <run-b> [--resamples <n>] [--seed <n>]

A run is an id under evals/results, or a run directory. Both must be scored by
score-eval.sh with the matcher on.

The two runs are paired by fixture. A fixture that only one run has, that changed
between the runs, or that lacks a score for any repetition leaves both sides. A
failed review is not a miss, and a vote over 2 repetitions is not comparable to a
vote over 3.

Runs with different fixture roots, repetition counts, or matchers are refused, and
so are scores from before an answer key changed.

Held-out fixtures appear only as totals and counts. No output names one.
"""

from __future__ import annotations

import argparse
import json
import sys
from collections.abc import Sequence
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent / "helpers"))

from fixtures import FixtureRoot, without_details  # noqa: E402
from matcher_input import answer_key_hash  # noqa: E402
from metrics import MIN_FIXTURES, NOISE, Pair, Result, assess, metrics_for  # noqa: E402
from model_call import EvalError  # noqa: E402
from runs import Run, open_runs  # noqa: E402

# With fewer fixtures, a total can show how a single held-out fixture did.
MIN_BUGS_FOR_HELD_OUT = 20
MIN_FIXTURES_PER_HELD_OUT_TOTAL = 6
SETTINGS = (
    "approach",
    "effort",
    "session_effort",
    "flags",
    "requested_model",
    "models",
    "cli_version",
    "git_sha",
    "skill_install_sha256",
    "user_claude_md_sha256",
)
RESCORE = "Rescore both runs with score-eval.sh <run> --no-judges."


def read_scores(run: Run, fixture: str) -> list[dict[str, Any] | None]:
    """Return one score per repetition, with None for each missing one."""
    scores = []
    for rep in range(1, run.manifest["reps"] + 1):
        path = run.folder / fixture / f"rep-{rep}" / "score.json"
        scores.append(json.loads(path.read_text()) if path.exists() else None)
    return scores


def check_scores(root: FixtureRoot, scores: dict[str, list[dict[str, Any]]]) -> None:
    """Raise EvalError unless the same matcher and answer keys made every score."""
    matchings = {
        name: [score["matching"] for score in reps] for name, reps in scores.items()
    }
    unmatched = [name for name, found in matchings.items() if None in found]
    if unmatched:
        raise EvalError(
            f"scored without the matcher: {root.list_names(unmatched)}. {RESCORE}"
        )
    every = [matching for found in matchings.values() for matching in found]
    if len({matching["model"] for matching in every}) > 1:
        raise EvalError(f"the scores come from more than one matcher model. {RESCORE}")
    # An alias can stand for another model on another day. A review that needed no
    # call has an empty list.
    matched_by = {tuple(matching["models"]) for matching in every}
    extracted_by = {
        tuple(score["findings"]["extraction_models"])
        for reps in scores.values()
        for score in reps
    }
    if len(matched_by - {()}) > 1 or len(extracted_by - {()}) > 1:
        raise EvalError(
            "one matcher model name was answered by different models. Delete every"
            f" match-call.json and extraction-call.json in both runs. {RESCORE}"
        )
    if len({matching["scorer_sha256"] for matching in every}) > 1:
        raise EvalError(
            f"the matcher prompt or the scoring code changed between scores. {RESCORE}"
        )
    stale = [
        name
        for name, found in matchings.items()
        if {matching["answer_key_sha256"] for matching in found}
        != {answer_key_hash(root.answer_key(name))}
    ]
    if stale:
        raise EvalError(
            f"the answer key changed after scoring: {root.list_names(stale)}. {RESCORE}"
        )


def pair_runs(
    root: FixtureRoot, runs: Sequence[Run], report: list[str]
) -> dict[str, Pair]:
    """Pair the fixtures that both runs reviewed in full, and report the others."""
    a, b = runs
    listed = [set(run.manifest["benchmarks"]) for run in runs]
    report.append(f"Only in run A: {root.list_names(listed[0] - listed[1])}")
    report.append(f"Only in run B: {root.list_names(listed[1] - listed[0])}")

    shared = listed[0] & listed[1]
    broken = {name for name in shared if root.problems(name)}
    if broken:
        report.append(f"Not usable in the fixture root: {root.list_names(broken)}")
    shared -= broken
    changed = {
        name
        for name in shared
        if a.manifest["fixture_sha256"].get(name)
        != b.manifest["fixture_sha256"].get(name)
    }
    if changed:
        report.append(f"Changed between the runs: {root.list_names(changed)}")
    shared -= changed

    # Sorted, because the bootstrap draws fixtures by position.
    scores = {name: [read_scores(run, name) for run in runs] for name in sorted(shared)}
    missing = [
        sum(sides[side].count(None) for sides in scores.values()) for side in (0, 1)
    ]
    dropped = {name for name, (left, right) in scores.items() if None in left + right}
    if dropped:
        reviews = len(shared) * a.manifest["reps"]
        report += [
            f"Dropped, {len(dropped)} fixtures: {root.list_names(dropped)}",
            f"  A fixture needs a score for every repetition: run A has no score for"
            f" {missing[0]} of its {reviews} reviews, and run B for {missing[1]} of its {reviews}.",
        ]
    kept = {name: sides for name, sides in scores.items() if name not in dropped}
    if not kept:
        raise EvalError(
            "the runs share no fixture with a score for every repetition."
            " Score both runs with score-eval.sh first."
        )
    check_scores(root, {name: left + right for name, (left, right) in kept.items()})
    return {
        name: Pair(root.metadata(name)["kind"], root.metadata(name)["origin"], *sides)
        for name, sides in kept.items()
    }


def show_setting(value: Any) -> str:
    if isinstance(value, list):
        return ", ".join(sorted(value)) or "none"
    return "none" if value in (None, "") else str(value)


def differing_settings(runs: Sequence[Run]) -> list[list[str]]:
    rows = [
        [name, *(show_setting(run.manifest.get(name)) for run in runs)]
        for name in SETTINGS
    ]
    return [row for row in rows if row[1] != row[2]]


def settings(differing: Sequence[list[str]]) -> list[str]:
    if not differing:
        return ["Reviewer settings: the same in both runs"]
    return ["Reviewer settings that differ:", *table([["", "A", "B"], *differing])]


def table(rows: Sequence[Sequence[str]]) -> list[str]:
    widths = [max(map(len, column)) for column in zip(*rows)]
    return ["  ".join(map(str.ljust, row, widths)).rstrip() for row in rows]


def metric_row(result: Result) -> list[str]:
    show = result.metric.show

    def signed(value: float) -> str:
        return f"{'+' if value >= 0 else ''}{show(value)}"

    return [
        result.metric.label,
        str(result.fixtures),
        show(result.a),
        show(result.b),
        signed(result.b - result.a),
        f"{signed(result.low)} to {signed(result.high)}",
        f"{result.better + result.worse} of {result.fixtures}"
        f" ({result.better} better, {result.worse} worse)",
        "" if result.sign_p is None else f"{result.sign_p:.3f}",
        result.verdict,
    ]


def metric_tables(
    pairs: Sequence[Pair], resamples: int, seed: int, withhold_below: int = 0
) -> list[str]:
    header = [
        *("", "fixtures", "A", "B", "B - A", "95% interval"),
        *("fixtures that differ", "sign test p", "verdict"),
    ]
    metrics = metrics_for(pairs)
    rows = []
    small = False
    for metric in metrics:
        result = assess(metric, pairs, resamples, seed)
        if result is None:
            row = [metric.label, "no fixtures", *[""] * (len(header) - 2)]
        elif result.fixtures < withhold_below:
            row = [metric.label, *[""] * (len(header) - 2), "withheld"]
        else:
            row = metric_row(result)
        small = small or (result is not None and result.fixtures < MIN_FIXTURES)
        rows.append(row)

    # One table, so that the columns of both groups line up.
    lines = table([header, *rows])
    split = 1 + sum(metric.primary for metric in metrics)
    output = [lines[0], "Primary:", *lines[1:split]]
    output += ["Secondary, exploratory:", *lines[split:]]
    if withhold_below:
        output.append(f"A total over fewer than {withhold_below} fixtures is withheld.")
    if small:
        output.append(
            f"A metric with fewer than {MIN_FIXTURES} fixtures is always {NOISE}."
        )
    return output


def compare(names: Sequence[str], resamples: int, seed: int) -> list[str]:
    root, runs = open_runs(names, ("reps", "fixture_sha256"))
    reps = [run.manifest["reps"] for run in runs]
    if reps[0] != reps[1]:
        raise EvalError(
            f"the runs have different repetition counts: {reps[0]} and {reps[1]}"
        )

    differing = differing_settings(runs)
    report = [f"Run {side}: {run.name}" for side, run in zip("AB", runs)]
    report += [
        f"Fixture root: {runs[0].manifest['fixtures_root']}",
        f"Repetitions: {reps[0]}",
        "",
        *settings(differing),
        "",
    ]
    pairs = pair_runs(root, runs, report)
    tune = [pair for name, pair in pairs.items() if root.is_tune(name)]
    held_out = [pair for name, pair in pairs.items() if not root.is_tune(name)]

    if tune:
        report += ["", f"Tune fixtures: {len(tune)}"]
        report += metric_tables(tune, resamples, seed)
    if held_out:
        report += ["", f"Held-out fixtures: {len(held_out)}"]
        bugs = sum(root.metadata(name).get("kind") == "bug" for name in root.ids())
        if bugs < MIN_BUGS_FOR_HELD_OUT:
            report.append(
                f"The totals are withheld: the set has {bugs} bug fixtures, and"
                f" {MIN_BUGS_FOR_HELD_OUT} are needed."
            )
        else:
            report += metric_tables(
                held_out, resamples, seed, MIN_FIXTURES_PER_HELD_OUT_TOTAL
            )
    report += [
        "",
        f'"{NOISE}" means that these fixtures cannot tell the two runs apart. It does'
        " not mean that the runs are equal.",
    ]
    # git_sha names the harness's checkout. skill_install_sha256 names the reviewer.
    if any(name != "git_sha" for name, *_ in differing):
        report.append(
            "The reviewers differ. Two reviewers that are equal on average get a false"
            " verdict on noise, cost, or duration more often than 5% of the time. See"
            " evals/README.md."
        )
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.partition("\n")[0])
    parser.add_argument("run_a")
    parser.add_argument("run_b")
    parser.add_argument("--resamples", type=int, default=10_000)
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args()
    if args.resamples < 100:
        parser.error("--resamples must be at least 100")
    try:
        report = compare((args.run_a, args.run_b), args.resamples, args.seed)
    except EvalError as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    print("\n".join(report))
    return 0


if __name__ == "__main__":
    sys.exit(without_details(main))
