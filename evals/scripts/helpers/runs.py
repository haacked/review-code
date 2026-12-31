"""Find an eval run by its id or by its directory."""

from __future__ import annotations

import json
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from fixtures import FixtureRoot
from model_call import EvalError

RESULTS = Path(__file__).resolve().parents[2] / "results"


@dataclass(frozen=True)
class Run:
    name: str
    folder: Path
    manifest: dict[str, Any]


def open_run(name: str, fields: Sequence[str]) -> Run:
    """Open a run whose manifest must record `fields`.

    A directory is accepted because each checkout has its own results.
    """
    folder = Path(name) if "/" in name else RESULTS / name
    try:
        manifest = json.loads((folder / "manifest.json").read_text())
    except (OSError, ValueError) as error:
        raise EvalError(f"there is no run {name} with a readable manifest") from error
    for field in fields:
        if manifest.get(field) is None:
            raise EvalError(f"the manifest of {name} does not record {field}")
    return Run(name, folder, manifest)


def open_runs(
    names: Sequence[str], fields: Sequence[str]
) -> tuple[FixtureRoot, list[Run]]:
    """Open runs over the same fixture root, and that root."""
    runs = [open_run(name, ("fixtures_root", "benchmarks", *fields)) for name in names]
    roots = sorted({run.manifest["fixtures_root"] for run in runs})
    if len(roots) > 1:
        raise EvalError(f"the runs have different fixture roots: {', '.join(roots)}")
    return FixtureRoot(roots[0]), runs
