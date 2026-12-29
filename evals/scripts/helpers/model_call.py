"""Make one `claude -p` call for an eval script and check its JSON reply."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import tempfile
from collections.abc import Callable
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[3]
# The /eval-builder reference run judged with this model. Our numbers are compared
# to that run.
DEFAULT_MODEL = "claude-opus-5-5"
EFFORT = "high"
TIMEOUT_SECONDS = 900
FENCED_JSON = re.compile(r"^```(?:json)?[ \t]*\n(.*?)\n?^```[ \t]*$", re.S | re.M)


class EvalError(Exception):
    """A review that cannot be scored. The message says why."""


def parse_reply(text: str) -> Any:
    """Return the JSON that is the whole reply, with or without a fence."""
    fenced = FENCED_JSON.fullmatch(text.strip())
    try:
        return json.loads(fenced.group(1) if fenced else text)
    except json.JSONDecodeError as error:
        raise EvalError(f"the model's reply is not JSON: {error}") from error


def write_json(path: Path, value: Any) -> None:
    """Replace the file in one step, so an interrupted write leaves no partial file."""
    partial = path.with_name(f"{path.name}.partial")
    partial.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")
    partial.replace(path)


def call_id(system: str, data: Any, model: str) -> str:
    """Identify a call by everything that can change its reply."""
    parts = json.dumps([system, data, model, EFFORT], sort_keys=True)
    return hashlib.sha256(parts.encode()).hexdigest()


def ask(
    system: str,
    data: Any,
    model: str,
    validate: Callable[[Any], None],
    saved: Path,
    may_call: bool = True,
) -> tuple[Any, dict[str, Any]]:
    """Send `data` as JSON and return the checked reply and a record of the call.

    `validate` raises EvalError for a reply that breaks its contract. The model
    gets no tools, settings, or CLAUDE.md, and runs in an empty directory.

    A checked reply is kept in `saved`, and answers later calls that would send
    the same thing to the same model. Delete the file to ask again.
    """
    identity = call_id(system, data, model)
    if saved.exists():
        kept = json.loads(saved.read_text())
        if kept["call_id"] == identity:
            validate(kept["reply"])
            return kept["reply"], kept["record"]
    if not may_call:
        raise EvalError("this needs a model call, and model calls are off")

    reply, record = call(system, data, model, validate)
    write_json(saved, {"call_id": identity, "record": record, "reply": reply})
    return reply, record


def call(
    system: str, data: Any, model: str, validate: Callable[[Any], None]
) -> tuple[Any, dict[str, Any]]:
    env = {
        name: value
        for name, value in os.environ.items()
        if name not in ("CLAUDECODE", "CLAUDE_CODE_EFFORT_LEVEL")
    }
    command = [
        os.environ.get("CLAUDE_BIN", "claude"),
        "-p",
        "--model",
        model,
        "--effort",
        EFFORT,
        "--system-prompt",
        system,
        "--output-format",
        "json",
        "--tools",
        "",
        "--setting-sources",
        "",
        "--disable-slash-commands",
        "--strict-mcp-config",
        "--mcp-config",
        '{"mcpServers":{}}',
        "--no-session-persistence",
    ]
    with tempfile.TemporaryDirectory(prefix="eval-model-call-") as workdir:
        if Path(workdir).resolve().is_relative_to(ROOT):
            raise EvalError(f"TMPDIR puts {workdir} inside this checkout")
        try:
            completed = subprocess.run(
                command,
                cwd=workdir,
                env=env,
                input=json.dumps(data, ensure_ascii=False, indent=1),
                capture_output=True,
                text=True,
                timeout=TIMEOUT_SECONDS,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise EvalError(f"the {model} call failed: {error}") from error
    try:
        envelope = json.loads(completed.stdout)
        models = sorted(envelope["modelUsage"])
        text = envelope["result"]
        failed = completed.returncode != 0 or envelope.get("is_error") or not models
    except (json.JSONDecodeError, KeyError, TypeError):
        failed = True
    if failed:
        detail = (completed.stderr.strip() or completed.stdout.strip())[:500]
        raise EvalError(
            f"the {model} call failed (claude exited with {completed.returncode}): {detail}"
        )
    try:
        reply = parse_reply(text)
        validate(reply)
    except EvalError as error:
        raise EvalError(f"{error}\nThe reply was:\n{text}") from error
    return reply, {
        "model": model,
        "models": models,
        "effort": EFFORT,
        "cost_usd": envelope.get("total_cost_usd"),
        "duration_ms": envelope.get("duration_ms"),
    }
