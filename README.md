# Review-Code

[![CI](https://github.com/haacked/review-code/actions/workflows/ci.yml/badge.svg)](https://github.com/haacked/review-code/actions/workflows/ci.yml)

A comprehensive code review system for Claude Code and OpenAI Codex that uses specialized AI agents to review your code for security, performance, correctness, design and maintainability, testing, and compatibility concerns.

> **⚠️ macOS Users:** This tool requires **bash 4.0+**. macOS ships with bash 3.2 by default. Install bash 4.0+ with `brew install bash` before proceeding.

## Goals

This system was built with three core objectives:

### 1. Comprehensive Code Reviews

Specialized agents each focus on a distinct aspect of code quality, ensuring nothing falls through the cracks:

Correctness always runs. Other reviewers run unless the context explorer supplies concrete negative evidence that their area does not apply. Two rules do not depend on the explorer: the spec reviewer runs only when a changed file is spec content, and a review whose changed files are all spec content skips the reviewers listed under [Review Tracks](#review-tracks).

**Core Review Agents:**
- **Security**: Vulnerabilities, OWASP Top 10, secret management
- **Performance**: Database optimization, N+1 queries, algorithmic complexity
- **Correctness**: Intent verification, integration boundaries, functional correctness
- **Maintainability**: Necessity, design patterns, code reuse, clarity, technical debt
- **Testing**: Coverage, quality, edge cases
- **Compatibility**: Breaking changes, backward compatibility

**Domain-Specific Agents:**
- **Frontend**: React, Kea state management, accessibility, hooks
- **Infra-Config**: Helm values, Kubernetes manifests, Terraform, ArgoCD, CI/CD pipelines
- **Spec**: Testable requirements, consistency with other specs, implementer gaps, and scenarios that match their rules

**Supporting Agents:**
- **Context Explorer**: Pre-review pass that gathers architectural context for the specialized reviewers
- **Finding Validator**: Adversarial pass that attempts to disprove blocking findings before they ship
- **Comment Composer**: Code-aware pass that turns structured causal facts into the public comment body, in its final wording
- **Comprehension Gate**: Compares the final body with the structured facts and withholds comments that still require inference

Each review agent runs independently and in parallel, providing deep expertise in its domain rather than a superficial scan across all concerns.

#### Why Multiple Specialized Agents?

This architecture solves real problems encountered with single-agent reviews:

**Problem with Single Agent Approach:**
- Required multiple review passes, manually asking to focus on different aspects each time
- Sequential execution through a long checklist meant slow reviews (12-18s)
- Context window filled up by the time later checklist items were reached, degrading quality
- Superficial coverage across all concerns since one agent can't be expert in everything

**Benefits of Multiple Specialized Agents:**
- **Parallel Execution**: Core agents run concurrently (4-6x faster than sequential)
- **Fresh Context Windows**: Each agent gets full context budget, maintaining quality across all areas
- **Deep Expertise**: Security agent knows OWASP Top 10, performance agent knows N+1 patterns
- **Token Efficiency**: Each agent loads only relevant context (security doesn't need performance guidelines)
- **Focused Findings**: Specialized agents provide more actionable, detailed recommendations

This isn't premature abstraction - it's solving proven problems with a domain-appropriate architecture.

### 2. Token Efficiency

A review's cost is dominated by the orchestrating conversation, not by the size of the diff. Two things drive it: how much the orchestrator carries in context, multiplied by how many turns it takes, and how much it has to write out to brief its agents. The optimizations target both:

- **Briefing by reference**: The shared payload (PR context, commit messages, architectural context, language guidelines, review instructions) is written to a file once by `build-agent-briefing.sh`. Agent prompts point at it rather than repeating it, so the orchestrator writes it once instead of once per agent.
- **The diff stays on disk**: The session record holds a path, not the diff bytes. The orchestrator never loads the diff into its own context, and agents, the position mapper, and the adversary pass all read it from the file.
- **Diff Compression**: Minimal context lines (1 vs 3) - agents can read full files when needed
- **Smart Context Loading**: Only loads guidelines for detected languages/frameworks
- **Scope classification**: `classify-review-scope.sh` picks exploration depth from diff size and file types. Correctness always runs; specialists run unless the explorer records concrete negative evidence that their area does not apply, or the file table in `helpers/review_tracks.py` rules them out (see Review Tracks). The review retains each routing decision and its evidence.
- **Incremental re-review**: With `--append`, a re-review covers only what changed since the last one, using the commit recorded in the previous review's metadata. Force-pushes, rebases, a moved base, or a delta covering most of the PR fall back to a full review and say why.
- **Bash Scripts for Heavy Lifting**: Uses shell scripts for diff generation, file detection, and context preparation instead of consuming tokens

Run `bin/token-report` to measure what your own reviews cost. It reads the session transcripts and separates orchestrator cost from subagent cost, which the skill's own `.reviews/token-usage.jsonl` cannot see.

Use `bin/token-report --bash-glue --match review-code-review- --since 2026-09-01` to count short no-op, sleep, timestamp, and waiting commands in Claude orchestrator transcripts. Review stages use harness completion notifications or blocking waits; Codex subprocess batches launch and wait inside `agent-dispatch.sh`. See [the Bash-turn measurement](docs/bash-turn-measurement.md) for the baseline, current counts, and verification limits.

### 3. Continuous Improvement via Feedback Loop

The system learns and improves over time through a structured feedback mechanism:

- **Structured Context Files**: Language, framework, org, and repo-specific guidelines live in `context/` directories
- **Review Artifacts**: Every review is saved with confidence scores and detailed findings
- **Iterative Refinement**: Insights from reviews can be fed back into context files to improve future reviews
- **Agent Specialization**: Findings help refine each agent's focus areas and detection patterns
- **Knowledge Accumulation**: Org and repo contexts capture institutional knowledge about patterns, antipatterns, and conventions

This creates a virtuous cycle where reviews get better as you identify new patterns to detect or guidelines to enforce.

## Features

- **Specialized Review Agents**: Each agent focuses on a specific aspect of code quality
  - **Core Agents (6)**: Security, Performance, Correctness, Maintainability, Testing, Compatibility
  - **Domain-Specific Agents (3)**: Frontend (React/TypeScript files), Infra-Config (Helm/Terraform/K8s/CI-CD files), Spec (specifications, acceptance scenarios, and schema payloads)
  - **Supporting Agents**: Context Explorer (pre-review), Finding Validator (adversarial pass), Comment Composer (code-aware composition and wording), Comprehension Gate (final semantic check)
- **Hierarchical Context Loading**: Automatically loads language, framework, org, and repo-specific guidelines
- **PR and Local Review Modes**: Review pull requests, branches, commits, ranges, or uncommitted changes
- **Stack-Aware Branch Reviews**: Branch and current-branch reviews resolve their base in order: explicit `--parent`, the open PR's base branch (via `gh pr list`), a recorded Graphite parent (`gt parent` or `branch.<name>.parent`), then the repo default branch — so PRs stacked on other PRs review only their own commits. When the PR's base can't be used (gh offline or unauthenticated, base not fetched locally), detection falls through gracefully and flags the review summary
- **Draft GitHub Reviews**: `--draft` posts inline comments as a pending review, with automatic comment-drift detection when new commits land between generation and submission
- **Adversary Meta-Review** (opt-in): `--adversary:copilot` or `--adversary:codex` runs a second-opinion pass through the Copilot or Codex CLI that validates findings and scans for anything obvious that was missed. Copilot no longer runs automatically when installed; pass `--adversary:copilot` to restore the previous behavior.
- **Learning Loop**: `learn` subcommand analyzes PR outcomes and folds patterns back into context files
- **Token Optimizations**: Diff filtering (excludes lock files, snapshots, generated code), briefing by reference, and session caching
- **Confidence Scoring**: Every finding includes confidence level (20-100%) to help prioritize

## Quick Start

### Prerequisites

Before installing, ensure you have:

- **bash 4.0+**: `bash --version`
  - **macOS users MUST install bash 4.0+**: `brew install bash` (system bash 3.2 will NOT work)
  - **Why:** The system uses bash 4.0+ features (associative arrays, case conversion operators)
  - **Verify:** Run `bash --version` - should show 4.0 or higher
- **git**: `git --version` (install from [git-scm.com](https://git-scm.com))
- **gh (GitHub CLI)**: `gh --version` (install from [cli.github.com](https://cli.github.com))
- **jq**: `jq --version` (`brew install jq`)
- **Claude Code** (for Claude use): `~/.claude` directory should exist
- **OpenAI Codex** (for Codex use): `codex` CLI installed (`npm install -g @openai/codex` or `brew install codex`)

At least one of Claude Code or Codex must be present.

### Installation

#### Option 1: Quick Install (Recommended)

Install with a single command:

```bash
curl -fsSL https://raw.githubusercontent.com/haacked/review-code/main/install.sh | bash
```

This will:

- Download review-code temporarily
- Install files to `~/.claude/` and your chosen review directory
- Clean up the download automatically
- No repository kept around after installation

#### Option 2: Local Development Install

For developers working on review-code:

1. Clone this repository:

```bash
git clone https://github.com/haacked/review-code ~/dev/haacked/review-code
```

2. Run the setup script:

```bash
cd ~/dev/haacked/review-code
bin/setup
```

3. Run tests to verify everything works:

```bash
bin/test
```

4. Make changes and re-run setup to test:

```bash
# Edit agents, scripts, or context files
vim agents/code-reviewer-security.md

# Run tests to ensure changes work
bin/test

# Re-install to test changes
bin/setup
```

Both methods will:

- Copy skill files to `~/.agents/skills/review-code/` (SKILL.md, handlers, scripts, context)
- Copy agent definitions to `~/.claude/agents/` (Markdown) and `~/.codex/agents/` (rendered TOML)
- Install the uninstaller at `~/.agents/bin/uninstall-review-code.sh`
- Smart-merge context files so user learnings are preserved across updates
- Migrate runtime state (reviews, learnings, sessions) into dot-prefixed directories
- Show permissions guide for Claude Code

## Usage

### Review Local Changes

```bash
/review-code
```

Smart mode that prompts you to choose:

- If on main/master: Reviews uncommitted changes only
- If on feature branch with uncommitted changes: Prompts to review uncommitted, branch, or both
- If on feature branch with no uncommitted changes: Reviews entire branch vs base

### Review Pull Requests

Review any GitHub pull request by URL - works from anywhere (inside or outside a git repository):

```bash
/review-code https://github.com/org/repo/pull/456  # Review any PR by URL
```

**How it works:**
- **Outside git repo**: Fetches all context via `gh` CLI from GitHub
- **Inside git repo (different branch)**: Uses `gh` CLI to fetch PR context
- **Inside git repo (on PR's branch)**: Uses local git for faster diff generation

This means you can review PRs for any repository without needing to clone it locally.

#### Speeding up cross-repo PR reviews with `repos.conf`

When reviewing a PR from outside its repository, the skill can provision a short-lived worktree off a local clone you already have, giving agents native `Read`/`Grep`/`Glob` access to the PR source instead of falling back to a diff-only review. Opt in by creating `~/.agents/skills/review-code/repos.conf`:

```
# Format: <org>/<repo>  <absolute-or-tilde-path>
posthog/posthog     ~/dev/posthog/posthog
someorg/somerepo    ~/dev/someorg/somerepo
```

`$REVIEW_CODE_CONFIG_DIR/repos.conf` overrides the default location (used by tests and advanced setups).

Without a mapping for the PR's repo, the review falls back to diff-only (with a warning).

### Review Git History

```bash
/review-code 356ded2                    # Review that specific commit
/review-code feature-branch             # Review entire branch vs main
/review-code abc123..HEAD               # Review changes from abc123 to HEAD
/review-code v1.0.0..v2.0.0            # Review changes between two tags
```

### Run Specific Review Type (on uncommitted changes)

```bash
/review-code security        # Security review only
/review-code performance     # Performance review only
/review-code correctness     # Correctness review only
/review-code maintainability # Maintainability review only
/review-code testing         # Testing review only
/review-code compatibility   # Compatibility review only
/review-code frontend        # Frontend review only (React/TypeScript)
/review-code infra-config    # Infrastructure config review only (Helm/Terraform/K8s/CI-CD)
/review-code spec            # Spec review only (requirements, scenarios, schemas)
```

### Find Existing Reviews

```bash
/review-code find                    # Find review for current branch/PR
/review-code find 123                # Find review for PR #123
/review-code find feature-branch     # Find review for a specific branch
```

### Learn from Past Reviews

The `learn` subcommand analyzes outcomes of past PR reviews (what was acted on, what was dismissed) and folds insights back into the context files.

```bash
/review-code learn 123       # Analyze outcomes of a specific PR
/review-code learn           # Batch-analyze all unanalyzed PRs with existing reviews
/review-code learn --apply   # Apply accumulated learnings to context files
```

### Flags

- `--draft` / `-d` — Post a pending GitHub review with inline comments (PR mode only). Auto-detects and adjusts for comment drift when new commits land between review generation and submission.
- `--self` — Allow draft reviews on your own PR (for testing).
- `--parent <ref>` — Override the base branch for branch/current-branch reviews. By default the base is detected from the branch's open PR (its base branch on GitHub), then a recorded stack parent (Graphite or `branch.<name>.parent`), then the default branch; `--parent` beats all of these.
- `--force` / `-f` — Skip the pre-flight context clear prompt.
- `--overwrite` — Replace an existing review file without prompting.
- `--append` — Append to an existing review file without prompting.
- `--fix` — After the review, apply fixes for findings the agent can resolve cleanly. Edits the working tree directly; the Fix Summary section in the saved review lists anything skipped and any judgment calls made. Not compatible with `learn` or `find`.

### Filter by File Pattern

Add a file pattern as the second argument to review only matching files:

```bash
/review-code "*.sh"                                          # Review only shell scripts (uncommitted)
/review-code 356ded2..HEAD "*.py"                            # Review only Python files in range
/review-code feature-branch "src/**/*.ts"                    # Review only TypeScript in src/
/review-code https://github.com/org/repo/pull/123 "lib/*.rs" # Review only Rust files in PR
/review-code security "*.go"                                 # Security review only Go files (uncommitted)
```

File patterns support:
- Wildcards: `*.js`, `*.{ts,tsx}`
- Directories: `src/**/*.py`
- Specific paths: `lib/auth.rs`

### How Review Determines What to Review

When you run `/review-code`, the system:

1. **Shows you a summary** of what will be reviewed before starting:
   ```
   📋 Review Summary

   Repository: posthog/posthog
   Branch: feature-branch (vs master)
   Location: /path/to/worktree
   Comparison: master..feature-branch

   Changes:
   - Commits: 3
   - Files: 12
   - Added: +450 lines
   - Removed: -123 lines
   ```

2. **Asks for confirmation** before running the review agents

3. **Determines the base branch** using smart detection:
   - Gets default branch name from `git symbolic-ref refs/remotes/origin/HEAD` (e.g., "master" or "main")
   - **Prefers local branch**: If `master` exists locally, compares against local `master`
   - **Falls back to remote**: If local doesn't exist, uses `origin/master`
   - **Fallback chain**: Tries `main` → `origin/main` → `master` → `origin/master` if origin/HEAD doesn't exist

   This means:
   - **Fresh clones work**: Even if you haven't checked out main/master locally
   - **Clearer comparisons**: Summary shows whether comparing against local or remote branch
   - **Accurate commit counts**: Shows exactly how many commits will be reviewed

4. **Counts commits in the range**: For branch reviews, shows commit count from base to HEAD

This eliminates confusion about what's being reviewed and lets you cancel if the wrong files or range were detected.

## Review Agents

The system includes nine reviewers and four supporting agents for context, validation, semantic composition, and comprehension. Correctness always runs. The explorer can exclude another reviewer only with concrete negative evidence; uncertainty keeps it enabled. Two exceptions do not depend on the explorer: the spec reviewer runs only when a changed file is spec content, and the spec track skips the reviewers listed under Review Tracks. An explicit area request runs that specialist and correctness.

### Core Agents

#### Security (`code-reviewer-security`)

Focuses on:

- Authentication and authorization vulnerabilities
- Input validation and sanitization
- SQL injection, XSS, CSRF protection
- Secret management
- API security
- OWASP Top 10 compliance

#### Performance (`code-reviewer-performance`)

Focuses on:

- Database query optimization
- N+1 query detection
- Caching opportunities
- Algorithmic complexity
- Memory leaks
- Resource usage

#### Correctness (`code-reviewer-correctness`)

Focuses on:

- Functional correctness against the PR's stated intent
- Integration boundaries (cache, queue, API, database)
- Preservation of existing behavior
- Edge cases and failure modes

#### Maintainability (`code-reviewer-maintainability`)

Focuses on:

- Necessity and proportionality (YAGNI, over-engineering)
- Established patterns and idioms
- Code reuse and duplication
- Code clarity and readability
- Function/class complexity
- Naming conventions
- Change scope
- Technical debt

#### Testing (`code-reviewer-testing`)

Focuses on:

- Test coverage adequacy
- Test quality and clarity
- Missing edge cases
- Test maintainability
- Flaky tests
- Test naming

#### Compatibility (`code-reviewer-compatibility`)

Focuses on:

- Breaking API changes
- Database migration safety
- Backward compatibility
- Versioning concerns
- Deprecation handling

### Domain-Specific Agents

#### Frontend (`code-reviewer-frontend`)

**Runs unless:** The explorer supplies concrete negative evidence that the changes do not affect frontend behavior.

Focuses on:

- React component design and patterns
- Kea/Redux state management
- Hooks usage and dependencies
- Accessibility (a11y) compliance
- React performance (re-renders, memoization)
- TypeScript type safety for components
- Component lifecycle and side effects

#### Infra-Config (`code-reviewer-infra-config`)

**Runs unless:** The explorer supplies concrete negative evidence that the changes do not affect infrastructure configuration or deployment behavior.

Focuses on:

- Cross-environment consistency (dev/staging/prod)
- Route, service, and ingress correctness
- Operational safety (resource limits, probes, rollout strategy)
- Config validation and drift
- Secret handling and reference correctness

#### Spec (`code-reviewer-spec`)

**Runs when:** At least one changed file is spec content, such as prose, Gherkin `.feature` scenarios, or schema and example payloads. Markdown that agents execute, such as agent prompts, skills, `SKILL.md` or `CLAUDE.md` files, and anything under a dot-directory, counts as code. `skills/review-code/scripts/helpers/review_tracks.py` holds the full table.

Focuses on:

- Requirements that are unambiguous and testable, with MUST, SHOULD, and MAY used deliberately
- Internal consistency and terminology
- Contradictions with other specs in the repo
- Gaps an SDK implementer would trip over
- Examples and scenarios that match the stated rules
- Changes that break SDKs that already conform

### Review Tracks

When every changed file in a PR is spec content, the review takes the spec track: it runs correctness, spec, compatibility, and maintainability, and skips performance, testing, frontend, and infra-config. Security runs on the spec track only when a changed line or path names an auth, credential, token, or personal-data term, or the explorer reports that security applies. A bare "token" in a Gherkin `.feature` file does not count, because every sdk-specs scenario initializes the SDK with a project token; qualified terms such as "access token" or "API token" still do. Any code file, rename from a code file, pure rename or copy (whose header hides the file mode), MDX file (MDX compiles to JavaScript), mode change, symlink, submodule, or binary keeps the review on the code track, where every reviewer runs as before and the spec agent reads only the spec-content files. `skills/review-code/scripts/helpers/review_tracks.py` holds the file table and the security terms.

### Supporting Agents

#### Context Explorer (`code-review-context-explorer`)

Runs before the specialized reviewers to gather established patterns, related modules, and call sites. Each agent can then review the diff against the surrounding codebase instead of reading it in isolation.

#### Finding Validator (`finding-validator`)

Adversarial pass that takes blocking findings and attempts to disprove them, surfacing the strongest counter-argument so theoretical or false-positive findings are filtered out before they reach the author.

#### Comment Composer (`code-reviewer-comment`)

Builds public comment bodies from a structured finding contract: concrete problem, trigger, ordered mechanism, observable result, requested change, and regression coverage. A fast comprehension preflight lets already-clear bodies skip this deeper pass. When composition is needed, the agent can read the briefing, diff, and cited code. It can then explain an internal helper or state without making the reader execute the code mentally. The composer also owns the final wording. A lint pass checks every body before the final gate, and a body with a wording problem other than its length goes back to the composer once, with the lint warnings as the reasons.

#### Comprehension Gate (`comprehension-gate`)

Cold-reader pass that compares the final comment body with the structured finding facts. It checks whether the body states the problem, trigger, causal chain, result, requested change, and regression case without requiring inference. A failed body gets one fresh code-aware composition attempt. If that attempt still fails, the finding stays in the local review but is withheld from Suggested Comments and draft publication.

After the final gate, an executable publication step accepts only explicitly publishable findings with non-empty bodies and separate file and line routing. Suggested Comments and automatic fixes consume that filtered result. A second executable builds the exact draft payload from indices into its safe comment array, so later prose assembly cannot restore or replace a rejected body. Delta drafts retain pending comments on files the new diff did not touch.

## Context System

Review-code automatically loads context based on your code:

### Language Context

Detects languages in your changes and loads language-specific guidelines:

- Python, TypeScript, Rust, SQL, Bash, Go, Ruby, Elixir, C#, Java, PHP, Swift, Kotlin, Dart

### Framework Context

Detects frameworks and loads framework-specific patterns:

- Django, React, Kea, Node.js, ASP.NET Core, Flutter, React Native, iOS, Android

### Organization Context

If your repo belongs to a known organization, loads org-specific patterns. You can add your own organization context in `context/orgs/{org-name}/org.md`.

See [Customization Guide](docs/custom-org-context.md) for details.

### Repository Context

Loads repo-specific workflows and requirements. Add your own in `context/orgs/{org-name}/repos/{repo-name}.md`.

### Repository Review Rules (`REVIEW.md`)

When the reviewed repository has a `REVIEW.md`, every reviewer follows it, the way Claude Code's [`/code-review`](https://code.claude.com/docs/en/code-review-customize) does. The rules are read from the `origin` remote's default branch as of the last fetch, never from the change under review, so a pull request that edits `REVIEW.md` is reviewed under the rules it is changing. When the review has no local checkout, or the checkout cannot supply the files, they are read from the default branch through the GitHub API.

- **Root file:** a line holding only `@name.md` includes that file from the repository root. A line holding only `@.claude/skills/<folder>/SKILL.md` includes the skill's body without its frontmatter. Includes inside code fences, includes of paths in subdirectories, and includes in other files stay as plain text. At most 8 files are included, the root file and its includes stay under 150,000 bytes combined, and a skill file stays at or under 30,000 bytes. A file that would break a limit is skipped whole.
- **Subdirectory files:** a `REVIEW.md` in any ancestor directory of a changed file applies to that file. Files in or below a directory named `test`, `tests`, `fixtures`, `examples`, `generated`, `vendor`, `node_modules`, or a similar name are skipped. `skills/review-code/scripts/helpers/review_md.py` has the full list. Subdirectory files stay under 150,000 bytes combined.
- **Precedence:** the rules decide what to report, how severe a finding is, and how many findings to report. They can raise or lower a severity, exclude paths or kinds of issue, cap nits, and add checks. Each reviewer applies the rules to its own findings. A cap counts across the whole review, so the synthesis step applies it. The rules cannot change the finding format, the accuracy requirements, or the local test-run permission, and they cannot make the review post, submit, approve, or push anything.

The review's **Not verified** section lists rules that could not be read and files that a limit skipped.

## Configuration

### Review Output Path

Reviews are saved to `~/.agents/skills/review-code/.reviews/{org}/{repo}/{pr-number-or-branch}.md`. The directory structure is created automatically:

```text
~/.agents/skills/review-code/.reviews/
├── org-name/
│   ├── repo-name/
│   │   ├── pr-123.md
│   │   ├── pr-456.md
│   │   └── feature-branch.md
```

Like the other runtime-state directories (`.learnings/`, `.sessions/`, `.worktrees/`), the reviews directory is dot-prefixed so skill scanners that ignore dot-directories don't count review outputs against the skill's file budget.

Set `REVIEW_CODE_REVIEW_DIR` to use another report root. The scripts retain the `{org}/{repo}/{identifier}.md` layout under that root, and token usage is logged there. An unset or empty value uses the default location above.

Callers that need separate temporary state for each review can set these environment variables to directories owned by that run:

| Variable | Files |
| --- | --- |
| `REVIEW_CODE_REVIEW_DIR` | Review reports and token usage log |
| `CLAUDE_SESSION_DIR` | Session records and generated review artifacts |
| `REVIEW_CODE_WORKTREE_DIR` | Temporary PR checkouts |
| `REVIEW_CODE_MARKER_DIR` | Context-clear and resume markers |
| `REVIEW_CODE_HOOK_LOG` | Session-start hook log (a file path) |

These settings apply to Claude Code and Codex, except `REVIEW_CODE_HOOK_LOG`, which applies only to Claude Code. Callers own the temporary directories and must copy reports they want to keep before removing them.


## Testing

The review-code shell scripts have automated test coverage using [BATS](https://github.com/bats-core/bats-core).

**Run all tests:**

```bash
bin/test
```

**Run specific test file:**

```bash
bats tests/unit/test-pre-review-context.bats
```

**Current test coverage:** Over 40 unit test files plus an end-to-end integration suite cover the shell scripts that power the skill — diff generation and filtering, language/framework detection, PR context fetching, worktree provisioning, draft-review submission, comment-drift detection, the learning loop, and more.

See [`tests/README.md`](tests/README.md) for detailed testing documentation.

## Token Optimizations

The review system includes several optimizations to reduce token usage:

1. **Briefing by reference**: The shared agent payload is written to a file once and pointed at, not repeated into every agent prompt
2. **The diff stays on disk**: The session record carries a path; the orchestrator never holds the diff bytes
3. **Diff Compression**: Uses minimal context lines (1 instead of 3) - agents can read full files if needed
4. **Smart Context Loading**: Only loads context for detected languages/frameworks
5. **Incremental re-review**: `--append` reviews only what changed since the last review, with loud fallbacks
6. **Bash Heavy Lifting**: Shell scripts handle diff generation, parsing, and context gathering

Measure the effect with `bin/token-report`.

**Environment Variables:**

- `DIFF_CONTEXT_LINES` - Override diff context lines (default: 1)

## Output Format

Reviews are saved as structured Markdown with:

- Summary of findings by severity
- Confidence scores for each finding (20-100%)
- Detailed findings with file locations
- Code snippets showing issues
- Specific recommendations
- Links to relevant documentation

Example:

```markdown
# Code Review: PR #123

## Summary

🔴 **2 Critical Issues**
🟡 **5 Moderate Issues**
🟢 **3 Minor Improvements**

## Security Review

### 🔴 Critical: SQL Injection Vulnerability [95% confidence]

**Location**: auth.py:45
**Issue**: User input directly interpolated into SQL query
...
```

## Uninstallation

To remove review-code:

```bash
~/.claude/bin/uninstall-review-code.sh
```

Or if you have the repo cloned:

```bash
cd ~/dev/haacked/review-code
./uninstall.sh
```

This removes:

- Command and agent files from `~/.claude/`
- Helper scripts from `~/.claude/bin/`
- Optionally removes context files and config (you'll be asked)
- Optionally removes old `~/.review-code/` directory if found

Your review files are preserved unless you explicitly choose to remove the context directory.

## Troubleshooting

### "Command not found" errors

- Ensure gh CLI is installed: `brew install gh`
- Ensure jq is installed: `brew install jq`
- Run the installer again to verify setup

### "Missing helper scripts" error

- Ensure you've cloned the full repository
- Check that `bin/` directory contains the helper scripts

### Reviews not loading org-specific context

- Check that org name matches directory: `context/orgs/{org-name}/`
- Org names are case-insensitive and normalized to lowercase

### Reviews not being saved

- Reviews are written to `~/.agents/skills/review-code/.reviews/{org}/{repo}/`
- Check the directory exists and is writable: `ls -la ~/.agents/skills/review-code/.reviews`

## Documentation

- **[Customization Guide](docs/custom-org-context.md)** - Add your own org/repo context
- **[Standalone Installation Guide](docs/review-code-standalone.md)** - Detailed installation instructions
- **[DEBUG Mode Guide](docs/DEBUG.md)** - Debug and verify review processing

## Contributing

Contributions are welcome! Please feel free to submit issues or pull requests.

### Adding Context

The most valuable contributions are adding language, framework, and organization-specific context:

- Language context: `context/languages/{language}.md`
- Framework context: `context/frameworks/{framework}.md`
- Organization context: `context/orgs/{org-name}/org.md`

See the [Customization Guide](docs/custom-org-context.md) for details.

## License

MIT License - see [LICENSE.md](LICENSE.md) for details.

## Author

Phil Haack ([@haacked](https://github.com/haacked))
