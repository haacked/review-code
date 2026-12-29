"""What the matcher sees of an answer key and of a finding."""

from __future__ import annotations

import hashlib
import json
import re
from typing import Any

GROUPS = ("expected_findings", "false_positive_traps", "known_issues")
LABEL = re.compile(
    r"^[`*_\[(]*(blocking|suggestion|question|nit|important|pre[-_ ]existing)[`*_\])]*"
    r"\s*(?:\([^)]*\))?[`*_]*\s*:[`*_]*\s*",
    re.I | re.M,
)
# The link text can hold brackets, and the URL can hold parentheses.
LINK = re.compile(
    r"\[((?:[^\[\]]|\[[^\[\]]*\])+)\]\(https?://(?:[^()\s]|\([^()\s]*\))+\)"
)
ATTRIBUTION = re.compile(r"^\*From:.*$|\(\d+% confidence\)", re.M)


def neutral(text: str) -> str:
    """Remove the formatting that shows which tool wrote a finding."""
    text = LABEL.sub("", ATTRIBUTION.sub("", text.strip()))
    text = LINK.sub(r"\1", text)
    text = re.sub(r"^\s*(`{3,}|~{3,}).*$", "", text, flags=re.M)
    return " ".join(text.replace("**", "").split())


def describe(number: int, entry: dict[str, Any]) -> dict[str, Any]:
    start, end = entry.get("line_start"), entry.get("line_end")
    return {
        "number": number,
        "file": entry.get("file"),
        "lines": None
        if start is None
        else f"{start}-{end if end is not None else start}",
        "description": entry["description"],
    }


def describe_key(key: dict[str, Any]) -> dict[str, Any]:
    return {
        group: [describe(n, entry) for n, entry in enumerate(key.get(group) or [], 1)]
        for group in GROUPS
    }


def answer_key_hash(key: dict[str, Any]) -> str:
    """Identify the parts of an answer key that a score depends on."""
    names = [
        [entry["id"], entry.get("area")]
        for group in GROUPS
        for entry in key.get(group) or []
    ]
    parts = [names, describe_key(key)]
    return hashlib.sha256(json.dumps(parts).encode()).hexdigest()
