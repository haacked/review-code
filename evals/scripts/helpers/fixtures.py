#!/usr/bin/env python3
"""Read the fixtures under a fixture root, and decide which ids can be printed.

Usage: fixtures.py <root> [--public] [--list]

Checks every fixture that <root>/registry.json lists, and prints how many there are.
Prints the problems and exits 1 when a fixture is invalid. --public also requires
every PR to come from a public repository on the allowlist.

--list is for run-eval.sh, and its output names held-out fixtures. It prints one line
per fixture: id, category, split, and content hash, separated by tabs.

A held-out id must never reach the output of an eval script. A fixture whose split
cannot be read counts as held out.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import traceback
from collections.abc import Callable, Collection
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True

from model_call import EvalError  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[3]
KINDS = ("bug", "healthy")
ORIGINS = ("crafted", "handwritten", "mined", "imported")
SPLITS = ("tune", "holdout")
PUBLIC_REPOS = ("posthog/posthog",)
PR_URL = re.compile(r"https://github\.com/([\w.-]+/[\w.-]+)/pull/\d+")
# The files and pins that decide what code a reviewer sees.
REVIEWED_FILES = ("base.patch", "diff.patch")
PINS = ("source_url", "source_sha", "base_sha")


def without_details(action: Callable[[], int]) -> int:
    """Run a command, and report an unexpected error without its message.

    The message, or a path in it, can name a held-out fixture.
    """
    try:
        return action()
    except Exception as error:
        frame = traceback.extract_tb(error.__traceback__)[-1]
        print(
            f"Error: {type(error).__name__} at {Path(frame.filename).name}:{frame.lineno}."
            " A score or a fixture is malformed. The details are left out because they"
            " could name a held-out fixture.",
            file=sys.stderr,
        )
        return 1


class FixtureRoot:
    def __init__(self, recorded: str | Path) -> None:
        """Open a root by the name a manifest records.

        A relative name is relative to this checkout, so that runs from two
        worktrees name the checked-in root alike.
        """
        self.path = REPO_ROOT / recorded
        try:
            registry = json.loads((self.path / "registry.json").read_text())
            self.categories: dict[str, str] = {
                entry["id"]: entry["category"] for entry in registry["benchmarks"]
            }
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise EvalError(f"cannot read {recorded}/registry.json") from error
        self._metadata: dict[str, dict[str, Any]] = {}

    def ids(self) -> list[str]:
        return list(self.categories)

    def folder(self, name: str) -> Path:
        return self.path / self.categories[name] / name

    def metadata(self, name: str) -> dict[str, Any]:
        """Return the metadata, or an empty object when it cannot be read."""
        if name not in self._metadata:
            try:
                value = json.loads((self.folder(name) / "metadata.json").read_text())
            except (KeyError, OSError, ValueError):
                value = {}
            self._metadata[name] = value if isinstance(value, dict) else {}
        return self._metadata[name]

    def is_tune(self, name: str) -> bool:
        return self.metadata(name).get("split") == "tune"

    def answer_key(self, name: str) -> dict[str, Any]:
        return json.loads(self.key_path(name).read_text())

    def key_path(self, name: str) -> Path:
        return self.folder(name) / "answer-key.json"

    def content_hash(self, name: str) -> str:
        """Identify the code that a reviewer of this fixture sees."""
        metadata, digest = self.metadata(name), hashlib.sha256()
        digest.update(json.dumps([metadata.get(pin) for pin in PINS]).encode())
        for file in REVIEWED_FILES:
            path = self.folder(name) / file
            content = path.read_bytes() if path.exists() else b""
            digest.update(f"\n{file} {len(content)}\n".encode() + content)
        return digest.hexdigest()

    def list_names(self, names: Collection[str]) -> str:
        """Name the tune fixtures and count the others."""
        shown = sorted(name for name in names if self.is_tune(name))
        hidden = len(names) - len(shown)
        parts = [", ".join(shown)] if shown else []
        if hidden:
            parts.append(f"{hidden} held-out")
        return " and ".join(parts) or "none"

    def problems(self, name: str, public: bool = False) -> list[str]:
        """List what is wrong with a fixture, without its id."""
        if name not in self.categories:
            return ["registry.json does not list it"]
        metadata = self.metadata(name)
        found = [
            f"{field} is not one of {', '.join(allowed)}"
            for field, allowed in (
                ("kind", KINDS),
                ("origin", ORIGINS),
                ("split", SPLITS),
            )
            if metadata.get(field) not in allowed
        ]
        try:
            has_findings = bool(self.answer_key(name)["expected_findings"])
        except (OSError, ValueError, KeyError, TypeError):
            found.append("answer-key.json has no list of expected findings")
        else:
            if metadata.get("kind") == ("healthy" if has_findings else "bug"):
                found.append(
                    "a bug fixture needs expected findings, and a healthy one has none"
                )
        try:
            self.content_hash(name)
        except OSError:
            found.append(f"{' or '.join(REVIEWED_FILES)} cannot be read")
        if public and not self.is_public(metadata):
            found.append(f"source_url is not a PR in {', '.join(PUBLIC_REPOS)}")
        return found

    @staticmethod
    def is_public(metadata: dict[str, Any]) -> bool:
        url = metadata.get("source_url")
        if url is None:
            return metadata.get("origin") == "crafted"
        pull = PR_URL.fullmatch(str(url))
        return pull is not None and pull[1].lower() in PUBLIC_REPOS


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.partition("\n\n")[0])
    parser.add_argument("root", type=Path)
    parser.add_argument("--public", action="store_true")
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    try:
        root = FixtureRoot(args.root.resolve())
    except EvalError as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1

    invalid = False
    for name in root.ids():
        for problem in root.problems(name, args.public):
            invalid = True
            shown = name if root.is_tune(name) else "a held-out fixture"
            print(f"Error: {shown}: {problem}", file=sys.stderr)
    if invalid:
        return 1
    if not args.list:
        tune = sum(map(root.is_tune, root.ids()))
        print(f"Valid: {tune} tune and {len(root.ids()) - tune} held-out fixtures")
        return 0
    for name in root.ids():
        print(
            name,
            root.categories[name],
            root.metadata(name)["split"],
            root.content_hash(name),
            sep="\t",
        )
    return 0


if __name__ == "__main__":
    sys.exit(without_details(main))
