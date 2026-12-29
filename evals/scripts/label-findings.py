#!/usr/bin/env python3
"""Label the real issues that reviewers found on healthy fixtures.

Usage: label-findings.py <run>...

Asks about each important finding on a healthy fixture that matches no trap and no
known issue. A finding labelled real joins the fixture's `known_issues` in
answer-key.json, and the matcher then leaves it out of the noise. Rescore every run
that you want to compare afterwards.

Name every run that you want to compare in one command. The findings of all runs are
mixed, and nothing says which run or tool a finding came from. Labelling one run alone
lowers the noise of that run's reviewer more than the other's.

Answers are kept in labels.json in the fixture root, so a later command asks only
about new findings. Findings on held-out fixtures are counted and never shown.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
import textwrap
from collections.abc import Sequence
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent / "helpers"))

from fixtures import FixtureRoot  # noqa: E402
from matcher_input import neutral  # noqa: E402
from model_call import EvalError, write_json  # noqa: E402
from runs import Run, open_runs  # noqa: E402

QUESTION = "Is this a real issue? [y]es, [n]o, [s]kip, [q]uit: "


def unmatched_important(rep_dir: Path) -> list[dict[str, Any]]:
    """Return a repetition's findings to label. A failed review has none."""
    if not (rep_dir / "match.json").exists():
        return []
    findings = json.loads((rep_dir / "findings.json").read_text())["findings"]
    unmatched = json.loads((rep_dir / "match.json").read_text())["unmatched_findings"]
    chosen = [findings[number - 1] for number in unmatched]
    return [item for item in chosen if item["severity"] == "important"]


def collect(
    root: FixtureRoot, runs: Sequence[Run]
) -> tuple[dict[str, dict[str, Any]], int]:
    """Return the findings to label, keyed by digest, and the held-out fixture count.

    Sorting by digest shuffles the findings of all runs in an order that depends only
    on their text. They stay grouped by fixture, so each PR is read once.
    """
    found, hidden = {}, set()
    for run in runs:
        for name in run.manifest["benchmarks"]:
            if not root.is_tune(name):
                hidden.add(name)
                continue
            if root.metadata(name).get("kind") != "healthy":
                continue
            for rep in range(1, run.manifest["reps"] + 1):
                for item in unmatched_important(run.folder / name / f"rep-{rep}"):
                    entry = {
                        "fixture": name,
                        "file": item["file"],
                        "line": item["line"],
                        "text": neutral(item["text"]),
                    }
                    digest = hashlib.sha256(json.dumps(entry).encode()).hexdigest()
                    found[digest] = entry
    ordered = sorted(found, key=lambda digest: (found[digest]["fixture"], digest))
    return {digest: found[digest] for digest in ordered}, len(hidden)


def add_known_issue(root: FixtureRoot, digest: str, entry: dict[str, Any]) -> None:
    key = root.answer_key(entry["fixture"])
    key.setdefault("known_issues", []).append(
        {
            "id": f"labelled-{digest[:12]}",
            "description": entry["text"],
            "file": entry["file"],
            "line_start": entry["line"],
            "line_end": entry["line"],
        }
    )
    write_json(root.key_path(entry["fixture"]), key)


def ask_answer() -> str:
    while True:
        try:
            answer = input(QUESTION).strip().lower()[:1]
        except EOFError:
            answer = "q"
        print()
        if answer in ("y", "n", "s", "q"):
            return answer


def label(names: Sequence[str]) -> None:
    root, runs = open_runs(names, ("reps",))
    found, hidden = collect(root, runs)
    labels_path = root.path / "labels.json"
    labels = json.loads(labels_path.read_text()) if labels_path.exists() else {}
    waiting = {digest: entry for digest, entry in found.items() if digest not in labels}
    if hidden:
        print(f"Left out: the findings of {hidden} held-out fixture(s).")
    if not waiting:
        print("Nothing to label.")
        return

    print(f"{len(waiting)} finding(s) to label.\n")
    real = 0
    for number, (digest, entry) in enumerate(waiting.items(), 1):
        line = "" if entry["line"] is None else f":{entry['line']}"
        print(f"{number}. {entry['fixture']}  {entry['file']}{line}")
        print(textwrap.fill(entry["text"], 88, break_long_words=False) + "\n")
        answer = ask_answer()
        if answer == "q":
            break
        if answer == "s":
            continue
        if answer == "y":
            add_known_issue(root, digest, entry)
            real += 1
        labels[digest] = answer == "y"
        write_json(labels_path, labels)
    if real:
        print(f"{real} known issue(s) added. Rescore every run before you compare it:")
        for name in names:
            print(f"  evals/scripts/score-eval.sh {name} --no-judges")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.partition("\n")[0])
    parser.add_argument("runs", nargs="+", metavar="run")
    try:
        label(parser.parse_args().runs)
    except EvalError as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
