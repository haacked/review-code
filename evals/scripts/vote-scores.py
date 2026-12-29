#!/usr/bin/env python3
"""Vote over a fixture's repetitions and write the fixture's score.json.

Usage: vote-scores.py <fixture-dir> --reps <n> --answer-key <path>

Reads rep-<k>/score.json, which score-eval.sh writes. An expected finding is
caught when more than half of the scored repetitions caught it, once at any
severity and once as important. A repetition without a score is listed in
`reps_missing` and does not vote. With no scored repetition every verdict is null.

disagreement_rate is the share of expected findings that some scored repetitions
caught and others missed. It is null below two scored repetitions.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent / "helpers"))

from model_call import write_json  # noqa: E402


def majority(votes: int, voters: int) -> bool | None:
    return votes * 2 > voters if voters else None


def vote(
    scores: dict[int, dict[str, Any]], expected: list[dict[str, Any]], reps: int
) -> dict[str, Any]:
    rows = []
    for entry in expected:
        row: dict[str, Any] = {"id": entry["id"], "weight": entry.get("weight", 1)}
        for suffix in ("", "_important"):
            caught = [
                rep
                for rep, score in scores.items()
                if entry["id"]
                in score["matching"]["recall"][f"findings_caught{suffix}"]
            ]
            row[f"caught{suffix}"] = majority(len(caught), len(scores))
            row[f"reps_caught{suffix}"] = caught
        rows.append(row)

    recall, disagreement = {}, {}
    total = sum(row["weight"] for row in rows)
    for name, suffix in (("any", ""), ("important", "_important")):
        caught_rows = [row for row in rows if row[f"caught{suffix}"]]
        weight = sum(row["weight"] for row in caught_rows)
        recall[name] = {
            "caught": [row["id"] for row in caught_rows],
            "weighted": round(weight / total, 4) if scores and total else None,
        }
        split = sum(0 < len(row[f"reps_caught{suffix}"]) < len(scores) for row in rows)
        disagreement[name] = (
            round(split / len(rows), 4) if rows and len(scores) > 1 else None
        )
    return {
        "reps_expected": reps,
        "reps_scored": list(scores),
        "reps_missing": [rep for rep in range(1, reps + 1) if rep not in scores],
        "expected_findings": rows,
        "recall": recall,
        "disagreement_rate": disagreement,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.partition("\n")[0])
    parser.add_argument("fixture_dir", type=Path)
    parser.add_argument("--reps", type=int, required=True)
    parser.add_argument("--answer-key", type=Path, required=True)
    args = parser.parse_args()

    scores = {}
    for rep in range(1, args.reps + 1):
        path = args.fixture_dir / f"rep-{rep}" / "score.json"
        if path.exists():
            scores[rep] = json.loads(path.read_text())
    expected = json.loads(args.answer_key.read_text())["expected_findings"]
    result = {
        "run_id": args.fixture_dir.parent.name,
        "benchmark_id": args.fixture_dir.name,
        **vote(scores, expected, args.reps),
    }
    write_json(args.fixture_dir / "score.json", result)

    caught, important = (
        len(result["recall"][name]["caught"]) for name in ("any", "important")
    )
    print(
        f"  Majority of {len(scores)} of {args.reps} repetition(s): caught {caught} of "
        f"{len(expected)}, {important} as important"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
