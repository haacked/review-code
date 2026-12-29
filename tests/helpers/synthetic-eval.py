#!/usr/bin/env python3
"""Write a synthetic fixture root, or a scored run over one, for the bats tests.

synthetic-eval.py root <dir> [--bugs N] [--healthy N] [--crafted N]
                       [--hidden-bugs N] [--hidden-healthy N]
synthetic-eval.py run <run-dir> --root <root> [--skill strong|middling|weak]
                      [--reps N] [--seed N]

Every held-out id starts with "hidden", so a test can search output for it. A run
covers every fixture of the root. Two runs with the same arguments score the same.
"""

import argparse
import hashlib
import json
import random
import sys
from pathlib import Path

sys.dont_write_bytecode = True
HELPERS = Path(__file__).resolve().parents[2] / "evals/scripts/helpers"
sys.path.insert(0, str(HELPERS))

from fixtures import FixtureRoot  # noqa: E402
from matcher_input import answer_key_hash  # noqa: E402

AREAS = ("correctness", "testing", "maintainability")
# (chance to catch a finding, chance that a catch is important, mean findings per
# review that match nothing, cost)
SKILLS = {
    "strong": (1.0, 1.0, 0, 1.0),
    "middling": (0.5, 0.7, 3, 5.0),
    "weak": (0.0, 0.0, 9, 20.0),
}


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + "\n")


def make_root(args):
    groups = (
        ("bug", args.bugs, "bug", "imported", "tune"),
        ("healthy", args.healthy, "healthy", "imported", "tune"),
        ("crafted", args.crafted, "bug", "crafted", "tune"),
        ("hidden-bug", args.hidden_bugs, "bug", "imported", "holdout"),
        ("hidden-healthy", args.hidden_healthy, "healthy", "imported", "holdout"),
    )
    registry = []
    for prefix, count, kind, origin, split in groups:
        for number in range(1, count + 1):
            name = f"{prefix}-{number:02}"
            registry.append({"id": name, "category": "cases"})
            folder = args.dir / "cases" / name
            findings = 0 if kind == "healthy" else 1 if origin == "imported" else 3
            key = {
                "expected_findings": [
                    {
                        "id": f"finding-{n}",
                        "description": f"Problem {n} of {name}.",
                        "area": AREAS[n],
                        "file": "a.py",
                        "line_start": 1,
                        "line_end": 2,
                        "keywords": ["problem"],
                    }
                    for n in range(findings)
                ],
                "false_positive_traps": [
                    {
                        "id": "trap",
                        "description": f"Wrong claim about {name}.",
                        "file": "a.py",
                        "line_start": 5,
                        "line_end": 6,
                    }
                ]
                if origin == "crafted"
                else [],
            }
            write(folder / "answer-key.json", key)
            write(
                folder / "metadata.json",
                {"id": name, "kind": kind, "origin": origin, "split": split},
            )
            (folder / "diff.patch").write_text(
                f"diff --git a/a.py b/a.py\nnew file mode 100644\n--- /dev/null\n+++ b/a.py\n@@ -0,0 +1 @@\n+{name}\n"
            )
    write(args.dir / "registry.json", {"version": 1, "benchmarks": registry})


def make_run(args):
    root = FixtureRoot(args.root)
    catch, important, noise, cost = SKILLS[args.skill]
    rng = random.Random(args.seed)
    write(
        args.dir / "manifest.json",
        {
            "run_id": args.dir.name,
            "approach": "skill",
            "effort": None,
            "session_effort": "high",
            "flags": "--force",
            "requested_model": "reviewer",
            "models": ["reviewer"],
            "cli_version": "1",
            "reps": args.reps,
            "split": "all",
            "fixtures_root": str(args.root),
            "git_sha": "abc",
            "benchmarks": root.ids(),
            "fixture_sha256": {name: root.content_hash(name) for name in root.ids()},
        },
    )
    for name in root.ids():
        key = root.answer_key(name)
        expected = [
            {"id": entry["id"], "area": entry["area"]}
            for entry in key["expected_findings"]
        ]
        traps = len(key["false_positive_traps"])
        for rep in range(1, args.reps + 1):
            caught = [row["id"] for row in expected if rng.random() < catch]
            extra = round(noise * rng.uniform(0.6, 1.4))
            write(
                args.dir / name / f"rep-{rep}" / "score.json",
                {
                    "review": {
                        "cost_usd": cost * rng.uniform(0.8, 1.2),
                        "duration_ms": 60000 * cost * rng.uniform(0.8, 1.2),
                    },
                    "findings": {"extraction_models": []},
                    "matching": {
                        "model": "judge",
                        "models": ["judge-1"],
                        "scorer_sha256": hashlib.sha256(b"scorer").hexdigest(),
                        "answer_key_sha256": answer_key_hash(key),
                        "expected_findings": expected,
                        "trap_count": traps,
                        "recall": {
                            "findings_caught": caught,
                            "findings_caught_important": [
                                name for name in caught if rng.random() < important
                            ],
                        },
                        "precision": {
                            "traps_triggered": ["trap"]
                            if traps and args.skill == "weak"
                            else []
                        },
                        "noise": {"important": extra, "minor": extra * 2},
                    },
                },
            )


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    root = commands.add_parser("root")
    root.add_argument("dir", type=Path)
    for name in ("bugs", "healthy", "crafted", "hidden-bugs", "hidden-healthy"):
        root.add_argument(f"--{name}", type=int, default=0)
    root.set_defaults(make=make_root)
    run = commands.add_parser("run")
    run.add_argument("dir", type=Path)
    run.add_argument("--root", type=Path, required=True)
    run.add_argument("--skill", choices=SKILLS, default="middling")
    run.add_argument("--reps", type=int, default=3)
    run.add_argument("--seed", type=int, default=1)
    run.set_defaults(make=make_run)
    args = parser.parse_args()
    args.make(args)


if __name__ == "__main__":
    main()
