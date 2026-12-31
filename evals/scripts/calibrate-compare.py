#!/usr/bin/env python3
"""Measure how often compare-eval.py's method calls two equal reviewers different.

Usage: calibrate-compare.py [--pairs <n>] [--resamples <n>] [--sizes <n,n,...>] [--seed <n>]
                            [--different]

Simulates pairs of runs. Both runs of a pair draw from the same chances for each
fixture, so every "better" or "worse" is a false alarm. Fixtures differ in
difficulty, in noise, and in cost, and the counts are skewed. Each size is the
number of fixtures of each kind: bug, healthy, and hand-written.

--different draws each run's chances on their own. The reviewers are then equal on
average and differ on every fixture, as two different tools do.

Exits 1 when a rate is above 5% by more than chance explains. Makes no model call.
The defaults take about a minute.
"""

from __future__ import annotations

import argparse
import math
import os
import random
import sys
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent / "helpers"))

from metrics import ALPHA, NOISE, Pair, Score, assess, metrics_for  # noqa: E402

REPS = 3
AREAS = ("correctness", "maintainability", "testing")
# From the smallest set that can get a verdict to the size of the checked-in root.
SIZES = "6,7,13,20"
# A rate this many standard errors above ALPHA is not chance.
LIMIT_ERRORS = 3.1


def poisson(rng: random.Random, mean: float) -> int:
    events, clock = 0, rng.expovariate(1)
    while clock < mean:
        events += 1
        clock += rng.expovariate(1)
    return events


def simulate_pair(rng: random.Random, kind: str, origin: str) -> Pair:
    """Draw one fixture's chances, then two runs' scores from them."""
    findings = 0 if kind == "healthy" else 1 if origin == "imported" else 3
    expected = [{"id": str(n), "area": AREAS[n]} for n in range(findings)]
    chances = [(rng.betavariate(0.8, 0.8), rng.betavariate(0.8, 0.8)) for _ in expected]
    trap = rng.betavariate(0.5, 2)
    important, minor = rng.gammavariate(1, 2.5), rng.gammavariate(1, 4)
    cost, spread = rng.lognormvariate(1, 0.8), rng.uniform(0.1, 0.6)

    def score() -> Score:
        caught = [
            (entry["id"], rng.random() < severe)
            for entry, (chance, severe) in zip(expected, chances)
            if rng.random() < chance
        ]
        return {
            "review": {
                "cost_usd": cost * rng.lognormvariate(0, spread),
                "duration_ms": 60000 * cost * rng.lognormvariate(0, spread),
            },
            "matching": {
                "expected_findings": expected,
                "trap_count": int(origin == "crafted"),
                "recall": {
                    "findings_caught": [name for name, _ in caught],
                    "findings_caught_important": [
                        name for name, severe in caught if severe
                    ],
                },
                "precision": {
                    "traps_triggered": ["trap"] if rng.random() < trap else []
                },
                "noise": {
                    "important": poisson(rng, important),
                    "minor": poisson(rng, minor),
                },
            },
        }

    return Pair(
        kind,
        origin,
        [score() for _ in range(REPS)],
        [score() for _ in range(REPS)],
    )


def simulate_different(rng: random.Random, kind: str, origin: str) -> Pair:
    one, other = (simulate_pair(rng, kind, origin) for _ in range(2))
    return Pair(kind, origin, one.a, other.b)


def false_alarms(job: tuple[int, int, int, int, bool]) -> tuple[int, Counter]:
    """Compare one simulated pair of runs. Count false alarms by metric."""
    size, number, resamples, seed, different = job
    simulate = simulate_different if different else simulate_pair
    rng = random.Random(f"{seed}:{size}:{number}")
    pairs = [
        simulate(rng, kind, origin)
        for kind, origin in (
            ("bug", "imported"),
            ("healthy", "imported"),
            ("bug", "crafted"),
        )
        for _ in range(size)
    ]
    alarms: Counter = Counter()
    for metric in metrics_for(pairs):
        result = assess(metric, pairs, resamples, number)
        assert result is not None
        alarms[metric.label] += result.verdict != NOISE
    return size, alarms


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.partition("\n")[0])
    parser.add_argument("--pairs", type=int, default=1000)
    parser.add_argument("--resamples", type=int, default=1000)
    parser.add_argument("--sizes", default=SIZES)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--different", action="store_true")
    args = parser.parse_args()

    totals = {int(size): Counter() for size in args.sizes.split(",")}
    jobs = [
        (size, number, args.resamples, args.seed, args.different)
        for size in totals
        for number in range(args.pairs)
    ]
    workers = max(1, (os.cpu_count() or 2) // 2)
    with ProcessPoolExecutor(workers) as pool:
        for size, alarms in pool.map(false_alarms, jobs, chunksize=10):
            totals[size].update(alarms)

    limit = ALPHA + LIMIT_ERRORS * math.sqrt(ALPHA * (1 - ALPHA) / args.pairs)
    print(f"{'':36}" + "".join(f"{size:>8}" for size in totals) + "  fixtures")
    over = 0
    for label in next(iter(totals.values())):
        rates = [alarms[label] / args.pairs for alarms in totals.values()]
        over += max(rates) > limit
        print(f"{label:36}" + "".join(f"{rate:>8.1%}" for rate in rates))
    reviewers = "different reviewers that are equal on average"
    print(
        f"\n{args.pairs} pairs of {reviewers if args.different else 'identical reviewers'}"
        f" per size. {over} metric(s) have a false alarm rate above {limit:.1%}."
    )
    return int(over > 0)


if __name__ == "__main__":
    sys.exit(main())
