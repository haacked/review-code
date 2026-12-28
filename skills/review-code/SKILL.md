---
name: review-code
description: Run specialized code review agents on code changes or pull requests
argument-hint: [find|learn|pr|commit|branch|range|area]
allowed-tools: Bash(~/.agents/skills/review-code/scripts/*:*), Read(~/.claude/**), Read(~/.agents/**), Write(~/.agents/skills/review-code/.learnings/*), Write(~/.agents/skills/review-code/.sessions/**), Edit(~/.agents/skills/review-code/.learnings/*)
metadata:
  execution-tier: deep
hooks:
  # Claude Code only: Codex parses but does not enforce hooks, and has no
  # per-skill tool scoping. bin/setup installs a global SessionStart hook for
  # Claude; Codex users skip the /clear resume flow.
  PreToolUse:
    - matcher: Bash
      hooks:
        - type: command
          command: ~/.agents/skills/review-code/scripts/review-safety-hook.sh
---

Run specialized code review agent(s) with comprehensive context on local changes or pull requests. When the reviewed repository has a `REVIEW.md` on its default branch, the agent briefing carries its rules and every reviewer follows them.

**Arguments:**

- `find` - Find existing review notes without starting a new review
  - `find` (no argument) - Find review for current branch/PR
  - `find <pr-number>` - Find review for specific PR (e.g., `find 123`)
  - `find <branch>` - Find review for specific branch (e.g., `find feature-branch`)
- `learn` - Learn from PR review outcomes to improve future reviews
  - `learn <pr-number>` - Analyze outcomes of a specific PR (e.g., `learn 123`)
  - `learn` - Batch analyze all unanalyzed PRs with existing reviews
  - `learn --apply` - Apply accumulated learnings to context files
- `<pr-url>` - Review a PR by URL from anywhere, no local clone needed (e.g., `https://github.com/org/repo/pull/123`). Uses local git automatically when on the PR's branch.
- `<commit>` - Review that specific commit's changes (e.g., `356ded2`)
- `<branch>` - Review all changes in branch vs base (e.g., `feature-branch`)
- `<range>` - Review specific git range (e.g., `abc123..HEAD`, `v1.0.0..v2.0.0`)
- (no argument) - Review local changes with correctness and every specialist whose area the explorer has not ruled out with concrete negative evidence (default)

Area arguments, each on local changes only; correctness also runs. To choose reviewers for any other review, including a PR, use `--reviewers`:

- `security` - Deep security vulnerability analysis
- `performance` - Performance bottlenecks and optimization
- `correctness` - Functional correctness, intent verification, and integration boundaries
- `maintainability` - Design, necessity, patterns, reuse, and code clarity
- `testing` - Test coverage, quality, and patterns
- `compatibility` - Backwards compatibility with shipped code
- `infra-config` - Infrastructure config review: Helm, Terraform, K8s, ArgoCD, CI/CD
- `frontend` - React components, state management, hooks, accessibility, and TypeScript types
- `spec` - Specifications and acceptance scenarios: testable requirements, consistency, implementer gaps

**Optional Flags:**

- `--force` or `-f` - Skip the pre-flight context clear prompt
- `--draft` or `-d` - Create a pending GitHub review with inline comments (PR mode only). Automatically detects and adjusts for comment drift when the PR receives new commits between review generation and draft posting.
- `--self` - Allow creating draft review on your own PR (for testing)
- `--overwrite` - Replace existing review file without prompting
- `--append` - Append to existing review file without prompting. In PR mode, also resolves review threads from your previous review whose findings the author has since addressed (the code changed and the new review no longer flags them). When the previous review recorded the commit it ran at, the re-review covers only what changed since then; findings on files the delta doesn't touch carry forward. Anything uncertain (force-push, rebase, a moved base, a delta covering most of the PR) falls back to a full review and says so.
- `--comment-style concise|detailed` - Use concise public comments by default: one or two sentences that name the problem and ask for the change, with code only when it saves the author from writing it. `detailed` includes the full causal explanation. Both styles retain the same internal analysis and review depth.
- `--full` - Force a complete re-review even when an incremental one is possible.
- `--fix` - After the review, apply fixes for findings the agent can resolve cleanly. Edits the working tree directly. Items not fixed (and the choice made on any judgment-call fixes) are listed in a Fix Summary section in the review. Not compatible with `learn` or `find`. Without `--draft`, a `--fix` run posts nothing, so it skips the comment wording gates automatically: every finding that passes the structural checks is fixed or listed, and the saved review shows each reviewer's own wording. No finding is withheld for failing the clarity check. Add `--draft` to keep the gates.
- `--reviewers <area,...>` - Run only these reviewers, plus correctness, which always runs (e.g. `--reviewers correctness,testing`). Uses the areas listed above and works in every review mode, including PR URLs and `--append` re-reviews. The review's scope section names every area the list excluded as not reviewed, and the review file records the list. A later `--append` re-review whose list adds an excluded area, or that has no list, reviews the full diff. Cannot be combined with an area argument.
- `--max-fraction <n>` - Requires `--append`. On the re-review, fall back to a full review only when the changes since the last review touch more than this fraction of the PR's files (default 0.5, range above 0 up to 1).
- `--parent <ref>` - Override the base branch used for branch / current-branch reviews. By default the base is detected in order: the branch's open PR base (via `gh pr list`, time-bounded and skipped gracefully when gh is unavailable or offline), a recorded stack parent (Graphite or `branch.<name>.parent` in git config), then the default branch. Use `--parent` to force a different base, e.g. `--parent main`.
- `--adversary:copilot` - After synthesis, run a second-opinion pass through the GitHub Copilot CLI (`copilot`) that validates Claude's findings and scans for anything obvious that was missed. Requires the `copilot` CLI installed; if it isn't, the review proceeds without it and says so. Not compatible with `learn` or `find`.
- `--adversary:codex` - Same second-opinion pass, using the OpenAI Codex CLI (`codex`) instead. Mutually exclusive with `--adversary:copilot`.

**Optional File Pattern:**

Add a file pattern as a second argument to filter changes by file:
- `<arg> <pattern>` - Review only files matching the pattern (e.g., `356ded2..HEAD "*.sh"`)

PR reviews take no file pattern or area as a second argument and fail with an error instead of ignoring it. Use `--reviewers` to narrow a PR review.

Examples:
- `/review-code 356ded2..HEAD "*.sh"` - Review only shell script changes in range
- `/review-code "lib/*.sh"` - Review only shell scripts in lib/ (local changes)
- `/review-code feature-branch "*.py"` - Review only Python files in branch

**Usage examples:**

- `/review-code` - Comprehensive review of local uncommitted changes (default)
- `/review-code https://github.com/org/repo/pull/123` - Review any PR by URL (works from anywhere!)
- `/review-code 356ded2` - Review that specific commit
- `/review-code feature-branch` - Review all changes in branch vs main
- `/review-code abc123..HEAD` - Review changes from abc123 to HEAD
- `/review-code security` - Run security and correctness reviews on local changes
- `/review-code find 123` - Find review for PR #123
- `/review-code learn 123` - Analyze what happened after reviewing PR #123
- `/review-code 123 --draft -f` - Review PR, create draft review, skip confirmation
- `/review-code 123 --comment-style detailed` - Include the full causal explanation in public comments
- `/review-code 123 --adversary:copilot` - Review PR #123, then have Copilot double-check the findings
- `/review-code https://github.com/org/repo/pull/123 --append --fix --reviewers correctness,testing -f` - Re-review the changes since the last review with correctness and testing only, and fix the findings

**Checking support from a caller:** `parse-review-arg.sh` needs no git repository or network for a PR URL, so a caller can run the installed copy to see what it supports. `~/.agents/skills/review-code/scripts/parse-review-arg.sh https://github.com/o/r/pull/1 --append --fix --reviewers correctness --max-fraction 0.8` prints JSON with `"comment_gates": "skip"` when `--fix` skips the wording gates, `"reviewers": "correctness"` when `--reviewers` is supported, and `"max_fraction": "0.8"` when `--max-fraction` is. An older install omits those fields.

---

## Implementation

Uses session-based caching to run the orchestrator once and reuse data across bash invocations. This reduces token usage by ~60%.

**Safety model:** GitHub review writes go only through the sanctioned scripts (`create-draft-review.sh`, `amend-pending-review.sh`, `submit-review.sh`); a PreToolUse hook blocks direct `gh pr review`, review-API calls, and review-comment mutations on either transport. Two rules the hook can't enforce:

- Never submit a review on the user's behalf. Submitting requires their explicit instruction. To correct a comment on a review already posted, amend it: `handlers/amend-pending-review.md` covers rewording and dropping without re-running the review. Submitting is never the way to fix a wrong comment.
- When a step fails (session init, script error, API error), stop and report the failure instead of improvising a workaround. In particular, never post findings as a regular PR comment: that publishes immediately instead of staying pending.

Callers may set `REVIEW_CODE_REVIEW_DIR`, `CLAUDE_SESSION_DIR`, and `REVIEW_CODE_WORKTREE_DIR` to keep reports, sessions, and temporary checkouts in separate locations for each run. Use the paths returned by the scripts, including `file_path` and `artifacts_dir`. Leave those overrides in the environment for every script and subagent.

### Step 1: Parse Arguments

Run the parse script to determine the review mode and parameters:

```bash
~/.agents/skills/review-code/scripts/parse-review-arg.sh $ARGUMENTS 2>&1
```

Save the JSON output as `PARSE_RESULT`. Reference this throughout; do not run the parse script again. When a prompt below requires reinitializing with a chosen target or scope, retain `--comment-style <PARSE_RESULT.comment_style>`, and `--reviewers <PARSE_RESULT.reviewers>` and `--max-fraction <PARSE_RESULT.max_fraction>` when present, so the choices survive disambiguation.

**Handler File Selection:**

When directed to load a handler, select the file based on `PARSE_RESULT`:

- If `mode` is `"error"`: No handler needed (error flow handles it)
- If `mode` is `"learn"`: Read `~/.agents/skills/review-code/handlers/learn.md`
- If `find_mode` is `"true"`: Read `~/.agents/skills/review-code/handlers/find.md`
- Otherwise: Read `~/.agents/skills/review-code/handlers/review.md`

Use the Read tool to load the selected handler file, then follow its instructions.

**If `mode` is `"learn"`:** Load and follow the learn handler now (see Handler File Selection above). Do not proceed to Step 2 or Step 3.

**If `find_mode` is `"true"`:** Skip the pre-flight prompt and go directly to Step 3 (Initialize Session). The session handler will route to the find handler.

### Step 2: Pre-flight Context Check

Code reviews are context-heavy and work best with a fresh context.

**If `--force` was specified:** Skip this step entirely and proceed to Step 3.

**Check the pending-clear marker first.** A global `SessionStart` hook with `matcher: "startup|clear"` (installed by `bin/setup`) writes this marker on a fresh `claude` launch or whenever the user runs `/clear`. If the user just cleared and re-invoked `/review-code`, the marker tells us to skip the prompt so we don't loop.

```bash
~/.agents/skills/review-code/scripts/clear-marker.sh check
```

If the output is `skip`, proceed directly to Step 3; the user already cleared.

**Otherwise**, use AskUserQuestion:
- Question: "Code reviews work best with a fresh context. Clear conversation history before starting?"
- Options:
  1. "Stop here so I can /clear, then resume (Recommended)" - Stops the skill so the user can run /clear; the SessionStart hook will auto-resume the review with the same args on their next message
     Description: "Ensures clean review without prior conversation influencing results"
  2. "No, continue anyway" - Keep current context and proceed
     Description: "Use only if you need to reference earlier conversation"

If user selects the "Stop here" option:
- Record the original arguments so the SessionStart hook can resume them after `/clear`:
  ```bash
  ~/.agents/skills/review-code/scripts/pending-resume.sh set-string "$ARGUMENTS"
  ```
- Tell the user to run `/clear`, then send any message (e.g. `go`) so the SessionStart hook can resume the review with fresh context. When `$ARGUMENTS` is non-empty, mention the args explicitly (e.g. "I'll resume `/review-code 55298 --draft`"); when empty, say "I'll resume `/review-code` (default review)".
- Stop here. The SessionStart hook on `/clear` writes the skip-prompt marker and injects an instruction so the next message auto-runs the review.

If user selects "No, continue anyway", proceed to Step 3.

### Step 3: Initialize Session

Initialize the review session by running the orchestrator and caching the result:

```bash
~/.agents/skills/review-code/scripts/review-status-handler.sh init $ARGUMENTS
```

Save the output as `SESSION_ID`; you'll need it for all subsequent operations. Then get the status:

```bash
~/.agents/skills/review-code/scripts/review-status-handler.sh get-status "<SESSION_ID>"
```

Save the output as `STATUS`. The `--force`/`-f` flags are handled automatically; when present, the session data will include `"force": true`.

**CRITICAL: If session initialization fails, STOP IMMEDIATELY.**

Failure conditions:
- `SESSION_ID` is empty
- Command outputs errors (jq parse errors, "ERROR:", etc.)
- `STATUS` is empty or not one of: `error`, `ambiguous`, `prompt`, `prompt_pull`, `find`, `ready`

If any failure condition is met: tell the user "Session initialization failed. Please check the error output above" and stop. Do not improvise, call GitHub APIs directly, or run review agents without a valid session. Falling back to manual posting can accidentally submit reviews instead of keeping them as drafts.

In all handlers below, substitute the actual `SESSION_ID` value when calling scripts.

### Handler: "error"

If STATUS is "error", get the error message:

```bash
~/.agents/skills/review-code/scripts/review-status-handler.sh get-error-data "<SESSION_ID>"
```

Display the error to the user. Then clean up the session:

```bash
~/.agents/skills/review-code/scripts/review-status-handler.sh cleanup "<SESSION_ID>"
```

Stop. Do not proceed with review.

### Handler: "ambiguous"

If STATUS is "ambiguous", get the disambiguation data:

```bash
~/.agents/skills/review-code/scripts/review-status-handler.sh get-ambiguous-data "<SESSION_ID>"
```

Save the JSON output. Extract the fields: `arg`, `ref_type`, `is_branch`, `is_current`, `base_branch`.

Use AskUserQuestion to disambiguate based on the scenario.

**For commits:**
- Question: "The reference '$arg' is a commit. What would you like to review?"
- Options:
  1. "This commit only" - Review just the changes in commit $arg
  2. "Changes since this commit" - Review all changes from $arg to HEAD

**For current branch:**
- Question: "You're on branch '$arg'. What would you like to review?"
- Options:
  1. "Uncommitted changes" - Review only staged and unstaged files
  2. "Branch changes" - Review all changes in $arg vs $base_branch
  3. "Both" - Review branch changes plus uncommitted

**For other branches:**
- Question: "What would you like to review?"
- Options:
  1. "Branch $arg" - Review all changes in $arg vs $base_branch
  2. "Changes up to $arg" - Review all changes from $arg to HEAD

After user selects, re-run orchestrator with appropriate argument.

### Handler: "prompt"

If STATUS is "prompt", get the prompt data:

```bash
~/.agents/skills/review-code/scripts/review-status-handler.sh get-prompt-data "<SESSION_ID>"
```

Save the JSON output. Extract the fields: `current_branch`, `base_branch`, `has_uncommitted`.

Use AskUserQuestion:
- Question: "You're on branch '$current_branch' with uncommitted changes. What would you like to review?"
- Options:
  1. "Uncommitted only" - Review staged and unstaged files only
  2. "Branch changes" - Review all changes vs $base_branch
  3. "Comprehensive" - Review branch + uncommitted changes

After user selects, cleanup the old session and re-initialize with the chosen mode.

### Handler: "prompt_pull"

If STATUS is "prompt_pull", get the pull prompt data:

```bash
~/.agents/skills/review-code/scripts/review-status-handler.sh get-prompt-pull-data "<SESSION_ID>"
```

Save the JSON output. Extract the fields: `branch`, `associated_pr` (defaults to "none").

Use AskUserQuestion:
- Question: "Remote branch '$branch' is ahead of local. Would you like to pull changes first?"
- Options:
  1. "Pull and review" - Run `git pull` then proceed with review
  2. "Review local anyway" - Review the local branch as-is

After user selects:
- If "Pull and review": Run `git pull`, cleanup old session, then reinitialize with empty argument
- If "Review local anyway": Cleanup old session, then reinitialize with the branch name explicitly

### Handler: "find"

If STATUS is "find", load and follow the handler (see Handler File Selection above).

### Handler: "ready"

If STATUS is "ready", load and follow the handler (see Handler File Selection above).
