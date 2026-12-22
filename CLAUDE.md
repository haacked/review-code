# Development Guidelines for review-code

## File Locations

This repo contains the source files for the `/review-code` skill:

- `skills/review-code/SKILL.md` - Skill definition (routing + small handlers)
- `skills/review-code/handlers/` - Large handlers loaded on demand (find, review, learn)
- `skills/review-code/scripts/` - Bash scripts that implement the skill
- `skills/review-code/context/` - Base context files (languages, frameworks, orgs)
- `skills/review-code/learnings/` - Learning system documentation
- `agents/` - Agent definitions
- `bin/` - Development utilities (fmt, lint, test, setup)

## Agent Definitions

The nine domain reviewers in `agents/` deliberately repeat four shared blocks instead of sourcing them from one file: "Before You Review", "Self-Challenge", the confidence rubric, and the finding format (a fenced ```text body plus the `Location: path:line | Confidence: NN%` trailer). Each subagent receives its own prompt exactly once, so deduplicating would save no runtime tokens; keep the four blocks in sync when editing one. The correctness and testing reviewers also share the list of inputs where the host language and the database disagree (correctness section 4, testing section 8); keep those two lists in sync too. `skills/review-code/scripts/helpers/review_tracks.py` is the only place that lists the file types and security terms that pick the spec track. No other script repeats the list: the classifier imports the module and `build-agent-briefing.sh` calls its CLI. The finding format is parsed by `parse-review-findings.sh` and the synthesis step in `handlers/review.md`; don't change its shape.

Every agent declares a `tools:` list. Without one, a subagent starts with every tool plus the skill listing, the agent-type listing, and the deferred tool names, which added about 15k tokens to its first request and 22k by its second when measured on 2026-12-22. Reviewers and the explorer need `Write` and `Edit` because they write their report to a file; without `Write` the report comes back through the orchestrator. The composer, the finding validator, and the comprehension gate answer in their final message. The harness adds the tool that returns the result, so don't list it. The Codex renderer ignores the field. `tests/unit/test-agent-tools.bats` asserts each list.

A posted finding also carries the GitHub comment it produced, as an HTML comment on its heading: ``#### `path:42` <!-- pc:<id> <node_id> b:<digest> -->``. Three separate things depend on it sitting exactly there. `parse-review-findings.sh` never lets a heading line reach a finding's `description` and its header pattern is unanchored on the right, so the annotation changes nothing it parses. The annotation sits inside the finding's span, so `carry-forward-findings.sh` cuts it with the finding instead of orphaning it. And the digest is the body as of the last sync, which is the only thing that can say whether a later difference came from the notes or from someone editing the comment in the GitHub UI; without it `amend-pending-review.sh --push` cannot tell a clean push from one overwriting a hand edit. `review-comment-blocks.py` owns every read and write of these, and `tests/unit/test-review-comment-blocks.bats` asserts the parser cannot see them.

## Architecture

**In the repository:**

```
skills/review-code/
    SKILL.md                          # Skill definition (routing + small handlers)
    handlers/                         # Large handlers loaded on demand
        find.md
        review.md
        learn.md
    briefing/                         # Static text concatenated into the agent briefing
        shared-instructions.md
    scripts/                          # Helper scripts
    context/                          # Base context files (shipped to users)
        languages/
        frameworks/
        orgs/
    learnings/                        # Learning system docs
agents/                               # Review agent definitions
```

**Installed at `~/.agents/skills/review-code/`:**

```
~/.agents/skills/review-code/
    SKILL.md
    handlers/                         # Large handlers loaded on demand
        find.md
        review.md
        learn.md
    scripts/
    context/                          # Base + user learnings (merged)
        languages/
        frameworks/
        orgs/
    .reviews/                         # Review outputs (org/repo/pr.md)
        posthog/
            posthog/
                pr-123.md
    .learnings/                       # Learning index
        index.jsonl
        analyzed.json
    .sessions/                        # Session state, pre-flight markers, and per-review artifacts
        review-code/
            artifacts-XXXXXX/         # diff.patch, briefing.md, scoped diffs (swept with the session)
    .worktrees/                       # PR checkout worktrees (org/repo/pr-N)
```

**Key insight:** The repo structure mirrors the installed structure, except that runtime state (reviews, learnings, sessions, worktrees) is installed into dot-prefixed directories so skill scanners that ignore dot-directories don't count it against the skill's file budget (source `learnings/README.md` installs to `.learnings/README.md`). During setup, `skills/review-code/` is copied to `~/.agents/skills/review-code/`. User learnings applied to installed context are preserved through smart merge - new sections from base are added, but existing sections (which may contain learned patterns) are kept.

## Keeping Reviews Cheap

A review's cost is the orchestrating conversation's context multiplied by its turn count, plus everything the orchestrator has to write out. Two rules follow, and breaking either one is expensive in a way that is invisible in a single run:

- **Never put a large payload in an agent prompt.** The diff, the review context, the PR body and comments all live in files under the session's `artifacts_dir`. `build-agent-briefing.sh` writes them once; agent prompts carry a path. Inlining any of them means the orchestrator writes it once per agent, at output-token prices.
- **Never Read the session file wholesale.** Use `review-status-handler.sh get-review-fields`, which returns the small orchestration fields and deliberately excludes `diff`, `review_context`, `pr.body`, and `pr.comments`. Anything added to that accessor is paid for on every later turn of the run.

`handlers/review.md` is read on every review, so its length is also multiplied by the turn count. Stage-specific instructions belong in an on-demand handler (see `review-compose.md`, `review-pr-output.md`, `review-inline-fallback.md`), and mechanical steps belong in a script rather than in prose the model has to carry (see `log-token-usage.sh`).

Measure with `bin/token-report` before and after. The skill's own `.reviews/token-usage.jsonl` sees subagents only, and the orchestrator is roughly half the bill.

## Important: Edit Source Files Only

**Never edit files in `~/.agents/` or `~/.claude/skills/review-code/` directly.** Always edit the source files in this repo.

The trees at `~/.agents/skills/review-code/` (canonical, Codex + Claude) and at `~/.claude/skills/review-code/` (symlink to canonical) are installed copies. To update them after making changes:

```bash
bin/setup
```

This copies the source files to the canonical location, maintains the symlink, renders Codex agent TOMLs, and uses smart merge for context files to preserve user learnings.

## Codex Support

The skill runs under both Claude Code (native Task tool dispatch) and OpenAI Codex (`codex exec` subprocess dispatch). `~/.agents/skills/review-code` is the canonical install location; `~/.claude/skills/review-code` is a symlink to it. Agent definitions in `agents/*.md` are the single source for both Claude (installed as `.md`) and Codex (rendered to `.toml` by `bin/render-codex-agents.py` and staged under `~/.codex/.review-code-agents/`).

Claude-only features the skill gates on harness detection:
- The `/clear` resume marker + SessionStart hook (Codex has no hook system)
- The `PreToolUse` safety hook (Codex has no per-skill tool scoping)
- Per-agent Task resume for coverage validation and finding-validator callbacks

If you change an agent definition's `model:` value, keep `codex/model-tiers.conf` in sync; `bin/render-codex-agents.py` fails on any model it doesn't recognize.

## Testing Changes

After editing source files:

1. Run `bin/setup` to install changes to `~/.agents/`
2. Test the skill with `/review-code` in a Claude Code session
3. Run `bin/test` to run the test suite

A change to the composer, comprehension gate, wording lint, or the reviewers' comment rules changes how long posted comments are. Measure it with `evals/comment-quality/` against `main` before and after; its README has the commands and the current numbers. The composer's concise leave-out list in `agents/code-reviewer-comment.md` and the gate's concise `REWRITE` list in `agents/comprehension-gate.md` state one rule from two sides. Keep them in sync: when they disagree, the gate sends back bodies the composer was told to write, and each one costs a repair.

## Formatting

Before committing, run:

```bash
bin/fmt
```

This formats shell scripts with shfmt.
