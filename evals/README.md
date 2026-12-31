# Review evals

These scripts run a reviewer over a fixed set of PRs with known answers, score what it found, and say whether one run is better than another or whether the difference is run-to-run noise.

## Workflow

```bash
# 1. Review. Each review costs money. The script prints how many it will run.
evals/scripts/run-eval.sh --all --approach skill,code-review --reps 3

# 2. Score each run. One matcher call per review, a few cents each.
evals/scripts/score-eval.sh <run-id> --no-judges

# 3. Compare. Free.
evals/scripts/compare-eval.py <run-a> <run-b>
```

`run-eval.sh` prints one run id per approach. Runs live in `evals/results/`, which git ignores. `compare-eval.py` also takes a run directory, so you can compare runs from two checkouts.

A stored run stays usable as side A until the reviewer, its model, or the CLI changes. The report lists the settings that differ between the runs.

## Fixtures

A fixture root holds `registry.json` and one `<category>/<id>/` directory per fixture. `evals/benchmarks/` is the checked-in root. `--fixtures <root>` reads another one, and scoring and comparing then use the root that the run's manifest names.

Each `metadata.json` has three fields that decide how a fixture is used:

| Field | Values | Meaning |
| --- | --- | --- |
| `kind` | `bug`, `healthy` | Whether the PR has expected findings |
| `origin` | `crafted`, `handwritten`, `mined`, `imported` | Where the fixture and its key came from. `mined` and `imported` keys come from bugs that someone later fixed |
| `split` | `tune`, `holdout` | Whether you may look at its results |

`evals/scripts/helpers/fixtures.py <root>` checks a root. `run-eval.sh` runs the same check first.

### Private code stays out of this repo

This repo is public. Fixtures from a private repo, with their diffs, answer keys, and quoted findings, go in a root outside it. A test fails when a fixture in `evals/benchmarks/` names a PR in a repo that is not on the allowlist in `fixtures.py`. Report only aggregate numbers for a private set, here and in PRs.

### Held-out fixtures

`run-eval.sh` runs the `tune` split unless you pass `--split holdout` or `--split all`. Held-out fixtures run only as a whole set, with `--all`.

No eval script prints a held-out id, except `verify-fixture-pins.sh` for a fixture that you name yourself and `fixtures.py --list`, which `run-eval.sh` reads. Lists count them instead, and what the scripts say about one goes to `held-out.log` and `held-out-scoring.log` in the run directory. A fixture whose split can't be read counts as held out. The compare report shows totals only, only when the root has at least 20 bug fixtures, and only for metrics that cover at least 6 held-out fixtures.

## Metrics

The two primary metrics decide whether a change helps. The rest are exploratory: with about a dozen of them, one can leave the noise by chance.

| Metric | Fixtures | What it counts |
| --- | --- | --- |
| **Bug recall, important** | `bug`, mined or imported | Share of expected findings that most repetitions caught as `important` |
| **Healthy noise, important** | `healthy` | `important` findings per review that match no known real issue |
| Bug recall, any severity | `bug`, mined or imported | The same share at any severity |
| Hand-written recall | `bug`, crafted or handwritten | The same share, at any severity, as `important`, and per area |
| Healthy noise, minor | `healthy` | `minor` findings per review that match no known real issue |
| Unmatched findings | `bug` | Findings per review that match no expected finding and no known issue |
| Trap hits | with traps | Known-wrong claims per review that the reviewer made |
| Cost, Duration | all | Per review. Duration is start to finish, and left out when a run has no `timing.json` |

Every fixture counts the same, however many findings its key has. A finding that hits a trap and matches no expected finding is a trap hit, and it also counts as noise.

## How a verdict is made

Both runs cover the same fixtures, so the comparison is over the difference on each fixture.

1. **Bootstrap.** 10,000 resamples draw fixtures, and then draw each fixture's repetitions in each run. The 95% interval of the mean difference must exclude 0.
2. **Sign test, for recall only.** Among the fixtures where one run caught more, the split must be too uneven for chance (p < 0.05). That takes 6 of 6, 8 of 9, or 9 of 10. When the two disagree, the verdict is "within noise".
3. **At least 6 fixtures.** Fewer never get a verdict.

"Within noise" means that these fixtures can't tell the two runs apart. It doesn't mean that the runs are equal. Read the interval and the number of fixtures that differ: with 13 bug fixtures, most real differences are too small to show.

`calibrate-compare.py` measures how often the method is wrong, on simulated reviews. Highest rate over all metrics, for 1,000 simulated pairs per size at 3 repetitions:

| Fixtures of each kind | 6 | 7 | 13 | 20 |
| --- | --- | --- | --- | --- |
| Identical reviewers | 3.2% | 2.6% | 2.4% | 1.9% |
| `--different`: equal on average, but not on each fixture | 13.6% | 11.6% | 9.2% | 8.2% |

The second row covers two different tools, and also one tool before and after a change. Every rate above 5% in it is a noise, cost, or duration metric. Recall stays at or below 1.5%. So unless you run the same reviewer twice, don't rely on a noise verdict whose interval ends close to 0. The report says when the reviewers differ.

### What compare drops and refuses

A failed review is not a miss. A fixture without a score for every repetition leaves both runs, because a vote over 2 repetitions is not comparable to a vote over 3. The same goes for a fixture that only one run has, or whose diff or pins changed between the runs. The report lists all of them.

Compare refuses two runs with different fixture roots or repetition counts, or whose scores come from different matcher models, matcher prompts, or scoring code. It also refuses scores from before an answer key changed. For everything but the root and the repetitions, rescore both runs. That costs nothing for a review whose matcher call would be the same, because the reply is saved. If one model name was answered by two different models, delete the saved replies first, as the error says.

## Labelling real issues on healthy PRs

A reviewer can find a real problem in a PR that the set calls healthy. Until someone labels it, it counts as noise.

```bash
evals/scripts/label-findings.py <run-a> <run-b>
```

This asks about each unmatched `important` finding on the healthy tune fixtures. It mixes the findings of all the runs you name and hides which one each came from. A real one joins `known_issues` in the fixture's answer key. Rescore the runs afterwards.

Name every run that you want to compare in one command. Labelling one run alone lowers only that reviewer's noise.

Held-out findings are never shown, so nobody labels them. Held-out noise therefore includes real issues, and you can't compare it to the noise of the tune split.

## Checking the harness against itself

An A/A comparison runs one reviewer twice. Every metric should read "within noise". For 6 fixtures at 3 repetitions, 36 reviews in all, run this twice, then score and compare the two runs:

```bash
evals/scripts/run-eval.sh --approach skill --reps 3 --benchmark \
  canonical-log-parallel,group-types-cache,s3-export-validation,breaking-changes,shell-script-issues,unsafe-api
```

Six fixtures say little about recall, because all six would have to move the same way for a verdict. They do show how far noise, cost, and duration move between runs.

## Other scripts

- `report.sh` lists the score history, without held-out or healthy fixtures.
- `verify-fixture-pins.sh` checks a PR fixture's `diff.patch` against its pinned commits.
- `comment-quality/`, `editor-pass/`, and `reviewer-model-tiers/` hold separate measurements with their own READMEs.
