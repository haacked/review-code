#!/usr/bin/env bash
# shellcheck disable=SC2154  # BATS_TEST_TMPDIR comes from bats
# A stub for the `claude -p` calls that normalize-findings.py and
# match-findings.py make.

# A pyenv shim adds up to half a second to each Python start.
find_python() {
    PYTHON_DIR="$(dirname "$(python3 -c 'import sys; print(sys.executable)')")"
    export PYTHON_DIR
}

# Each call logs to ${MATCHER_LOG}/<n>: args (one per line), cwd, and prompt.
# The stub matches a finding to expected finding 2 when its text holds "E2", to
# trap 1 when it holds "T1", and to known issue 1 when it holds "K1". An
# extraction call reports one important finding, and an unfinished review when the
# review holds "gave up".
# STUB_REPLY replaces the reply text. STUB_EXIT sets the exit status.
# STUB_ENVELOPE replaces the whole envelope.
# Requires: find_python in setup_file
write_stub_matcher() {
    export MATCHER_LOG="${BATS_TEST_TMPDIR}/matcher-calls"
    export CLAUDE_BIN="${BATS_TEST_TMPDIR}/stub-matcher"
    mkdir -p "${MATCHER_LOG}"
    PATH="${PYTHON_DIR}:${PATH}"
    cat > "${CLAUDE_BIN}" << 'PY'
#!/usr/bin/env python3
import json
import os
import re
import sys
from pathlib import Path

args = sys.argv[1:]
prompt = sys.stdin.read()
log = Path(os.environ["MATCHER_LOG"])
log = log / str(len(list(log.iterdir())) + 1)
log.mkdir()
(log / "args").write_text("\n".join(args))
(log / "cwd").write_text(os.getcwd())
(log / "prompt").write_text(prompt)

data = json.loads(prompt)
if "review" in data:
    reply = {
        "finished": "gave up" not in data["review"],
        "findings": [{"file": "a.py", "line": 3, "severity": "important", "text": "Extracted."}],
    }
else:
    def hits(marker):
        return [f["number"] for f in data["findings"] if re.search(rf"\b{marker}\b", f["text"])]

    reply = {
        group: [
            {"number": item["number"], "findings": hits(f"{letter}{item['number']}"), "reason": "Stub reason."}
            for item in data[group]
        ]
        for group, letter in (("expected_findings", "E"), ("false_positive_traps", "T"), ("known_issues", "K"))
    }
model = args[args.index("--model") + 1]
envelope = {
    "is_error": False,
    "result": os.environ.get("STUB_REPLY") or json.dumps(reply),
    "total_cost_usd": 0.02,
    "duration_ms": 900,
    "modelUsage": {f"{model}-resolved": {}},
}
print(os.environ.get("STUB_ENVELOPE") or json.dumps(envelope))
sys.exit(int(os.environ.get("STUB_EXIT", "0")))
PY
    chmod +x "${CLAUDE_BIN}"
}

matcher_calls() {
    find "${MATCHER_LOG}" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '
}
