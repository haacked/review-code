"""The metrics that compare-eval.py reports, and how it decides on a verdict.

The fixture is the unit of analysis. A metric gives each fixture one number per
run, computed from that run's repetitions, and a comparison is over the paired
differences B minus A.
"""

from __future__ import annotations

import itertools
import math
import random
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from statistics import fmean
from typing import Any

# The sign test cannot reach p < 0.05 with fewer differing fixtures: 2 / 2**5 is
# 0.0625. With fewer, one odd fixture can decide an average.
MIN_FIXTURES = 6
ALPHA = 0.05
# Enough for every way to resample 4 repetitions.
MAX_TABLE = 256
# Rounding makes equal shares differ by less than this.
EPSILON = 1e-9

BETTER, WORSE, NOISE = "better", "worse", "within noise"
BUG_DERIVED = ("mined", "imported")
HAND_WRITTEN = ("crafted", "handwritten")

Score = dict[str, Any]


@dataclass(frozen=True)
class Pair:
    """One fixture's scores in both runs, one per repetition."""

    kind: str
    origin: str
    a: Sequence[Score]
    b: Sequence[Score]


@dataclass(frozen=True)
class Metric:
    label: str
    applies: Callable[[Pair], bool]
    # Reduces one run's repetitions of a fixture to one number.
    value: Callable[[Sequence[Score]], float]
    show: Callable[[float], str]
    primary: bool = False
    # A recall is a majority vote. Higher is better, and it needs the sign test,
    # because resampled votes can shift an interval away from two equal scores.
    is_recall: bool = False


@dataclass(frozen=True)
class Result:
    metric: Metric
    fixtures: int
    a: float
    b: float
    low: float
    high: float
    # How many fixtures B does better and worse on.
    better: int
    worse: int
    sign_p: float | None
    verdict: str


def majority(votes: int, voters: int) -> bool | None:
    return votes * 2 > voters if voters else None


def recall(suffix: str = "", area: str | None = None) -> Callable:
    """The share of a fixture's expected findings that most repetitions caught."""

    def value(reps: Sequence[Score]) -> float:
        wanted = expected_ids(reps[0], area)
        caught = [rep["matching"]["recall"][f"findings_caught{suffix}"] for rep in reps]
        hits = sum(
            bool(majority(sum(name in found for found in caught), len(reps)))
            for name in wanted
        )
        return hits / len(wanted)

    return value


def expected_ids(score: Score, area: str | None = None) -> list[str]:
    return [
        entry["id"]
        for entry in score["matching"]["expected_findings"]
        if area is None or entry["area"] == area
    ]


def per_review(count: Callable[[Score], float]) -> Callable:
    return lambda reps: fmean(count(rep) for rep in reps)


def percent(value: float) -> str:
    return f"{value:.0%}"


def count(value: float) -> str:
    return f"{value:.2f}"


def dollars(value: float) -> str:
    return f"{'-' if value < 0 else ''}${abs(value):.2f}"


def minutes(value: float) -> str:
    return f"{value:.1f} min"


def is_bug_derived(pair: Pair) -> bool:
    return pair.kind == "bug" and pair.origin in BUG_DERIVED


def is_hand_written(pair: Pair) -> bool:
    return pair.kind == "bug" and pair.origin in HAND_WRITTEN


def is_healthy(pair: Pair) -> bool:
    return pair.kind == "healthy"


def has_traps(pair: Pair) -> bool:
    return pair.a[0]["matching"]["trap_count"] > 0


def reports(name: str) -> Callable[[Pair], bool]:
    return lambda pair: all(
        rep["review"][name] is not None for rep in (*pair.a, *pair.b)
    )


def metrics_for(pairs: Sequence[Pair]) -> list[Metric]:
    """List every metric, primary ones first. Each hand-written area has a recall."""
    areas = sorted(
        {
            entry["area"]
            for pair in pairs
            if is_hand_written(pair)
            for entry in pair.a[0]["matching"]["expected_findings"]
            if entry["area"]
        }
    )

    def noise(level: str) -> Callable:
        return per_review(lambda rep: rep["matching"]["noise"][level])

    def in_area(area: str) -> Metric:
        return Metric(
            f"Hand-written recall, {area}",
            lambda pair: is_hand_written(pair) and bool(expected_ids(pair.a[0], area)),
            recall(area=area),
            percent,
            is_recall=True,
        )

    return [
        Metric(
            "Bug recall, important",
            is_bug_derived,
            recall("_important"),
            percent,
            is_recall=True,
            primary=True,
        ),
        Metric(
            "Healthy noise, important",
            is_healthy,
            noise("important"),
            count,
            primary=True,
        ),
        Metric(
            "Bug recall, any severity",
            is_bug_derived,
            recall(),
            percent,
            is_recall=True,
        ),
        Metric(
            "Hand-written recall, any severity",
            is_hand_written,
            recall(),
            percent,
            is_recall=True,
        ),
        Metric(
            "Hand-written recall, important",
            is_hand_written,
            recall("_important"),
            percent,
            is_recall=True,
        ),
        *(in_area(area) for area in areas),
        Metric("Healthy noise, minor", is_healthy, noise("minor"), count),
        Metric(
            "Unmatched findings",
            lambda pair: pair.kind == "bug",
            per_review(lambda rep: sum(rep["matching"]["noise"].values())),
            count,
        ),
        Metric(
            "Trap hits",
            has_traps,
            per_review(
                lambda rep: len(rep["matching"]["precision"]["traps_triggered"])
            ),
            count,
        ),
        Metric(
            "Cost",
            reports("cost_usd"),
            per_review(lambda rep: rep["review"]["cost_usd"]),
            dollars,
        ),
        Metric(
            "Duration",
            reports("duration_ms"),
            per_review(lambda rep: rep["review"]["duration_ms"] / 60000),
            minutes,
        ),
    ]


def resampled_values(
    metric: Metric, reps: Sequence[Score], rng: random.Random
) -> list[float]:
    """The metric of one fixture for resamples of its repetitions.

    Lists every resample when there are few enough, and otherwise draws some.
    """
    if len(reps) ** len(reps) <= MAX_TABLE:
        return [
            metric.value(draw) for draw in itertools.product(reps, repeat=len(reps))
        ]
    return [metric.value(rng.choices(reps, k=len(reps))) for _ in range(MAX_TABLE)]


def bootstrap_interval(
    metric: Metric, pairs: Sequence[Pair], resamples: int, seed: str
) -> tuple[float, float]:
    """The 95% percentile interval of the mean difference B minus A.

    Each resample draws fixtures with replacement, then draws each drawn fixture's
    repetitions with replacement in each run. Drawing only fixtures would treat a
    score from a few repetitions as exact.
    """
    rng = random.Random(seed)
    tables = [
        (
            resampled_values(metric, pair.a, rng),
            resampled_values(metric, pair.b, rng),
        )
        for pair in pairs
    ]
    size, draw = len(tables), rng.random
    differences = []
    for _ in range(resamples):
        total = 0.0
        for _ in range(size):
            a, b = tables[int(draw() * size)]
            total += b[int(draw() * len(b))] - a[int(draw() * len(a))]
        differences.append(total / size)
    differences.sort()
    tail = int(resamples * ALPHA / 2)
    return differences[tail], differences[resamples - 1 - tail]


def sign_test(wins: int, losses: int) -> float:
    """The two-sided exact binomial p-value. The caller leaves out ties."""
    trials = wins + losses
    smaller = sum(math.comb(trials, k) for k in range(min(wins, losses) + 1))
    return min(1.0, 2 * smaller / 2**trials)


def assess(
    metric: Metric, pairs: Sequence[Pair], resamples: int, seed: int
) -> Result | None:
    """Compare the two runs on one metric. None when no fixture has it."""
    pairs = [pair for pair in pairs if metric.applies(pair)]
    if not pairs:
        return None
    a = [metric.value(pair.a) for pair in pairs]
    b = [metric.value(pair.b) for pair in pairs]
    differences = [after - before for before, after in zip(a, b)]
    up = sum(difference > EPSILON for difference in differences)
    down = sum(difference < -EPSILON for difference in differences)
    low, high = bootstrap_interval(metric, pairs, resamples, f"{seed}:{metric.label}")
    better, worse = (up, down) if metric.is_recall else (down, up)
    p = sign_test(up, down) if metric.is_recall else None

    mean = fmean(differences)
    rose = low > EPSILON and mean > EPSILON
    fell = high < -EPSILON and mean < -EPSILON
    if p is not None:
        rose = rose and p < ALPHA and up > down
        fell = fell and p < ALPHA and down > up
    verdict = NOISE
    if len(pairs) >= MIN_FIXTURES and (rose or fell):
        verdict = BETTER if rose == metric.is_recall else WORSE
    return Result(
        metric, len(pairs), fmean(a), fmean(b), low, high, better, worse, p, verdict
    )
