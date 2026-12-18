# Handler: Compose the Review Document

Loaded when the review is ready to be written out. Kept out of `review.md` so
its text is not carried through every earlier turn of the run.

## Compose the Review Document

**Title by mode:**

| Mode | Title format |
|------|-------------|
| PR | `Pull Request Review: #$pr_number - $pr_title` |
| Commit | `Commit Review: $commit` |
| Branch | `Branch Review: $branch vs $base_branch` |
| Range | `Range Review: $range` |
| Local | `Code Review: (org/repo) - (branch) (uncommitted)` |

**For comprehensive reviews**, include a section for each agent that ran (from `$selected_agents`):
- Security Review (if "security" in `$selected_agents`)
- Performance Review (if "performance" in `$selected_agents`)
- Correctness Review (if "correctness" in `$selected_agents`)
- Maintainability Review (if "maintainability" in `$selected_agents`)
- Testing Review (if "testing" in `$selected_agents`)
- Compatibility Review (if "compatibility" in `$selected_agents`)
- Infra-Config Review (if "infra-config" in `$selected_agents`)
- Frontend Review (if "frontend" in `$selected_agents`)
- Spec Review (if "spec" in `$selected_agents`)

**For area-specific reviews** and reviews with a `reviewers` list, include correctness and the requested areas' findings.

Before linking evidence, retain every expected reviewer report beside the review so session cleanup cannot remove it. A missing manifest or report means a reviewer did not produce evidence, so stop the review:

```bash
manifest="<artifacts_dir>/expected-reviewer-reports.txt"
if [[ ! -s "$manifest" ]]; then
    echo "ERROR: no reviewer reports were registered" >&2
    exit 1
fi
while IFS= read -r report_path; do
    if [[ ! -f "$report_path" || ! -r "$report_path" ]]; then
        echo "ERROR: expected reviewer report missing or unreadable: $report_path" >&2
        exit 1
    fi
    report_name="$(basename "$report_path" .json)"
    python3 ~/.agents/skills/review-code/scripts/reviewer-report.py \
      --input "$report_path" --output-dir "${review_file}.artifacts/<SESSION_ID>" --name "$report_name" || exit 1
done < "$manifest"
```

Require every copy to succeed. Link each agent's retained investigation and coverage artifacts from its section, using the returned paths. Leave coverage gaps out of the prose; the metadata step below lists every one. Do not read or copy the investigation text into the conversation to write the review.

Retain the routing decisions with this run's coverage artifacts:

```bash
cp "<artifacts_dir>/review-routing.json" "${review_file}.artifacts/<SESSION_ID>/review-routing.json"
if [[ -f "<artifacts_dir>/review-md-coverage.json" ]]; then
    cp "<artifacts_dir>/review-md-coverage.json" "${review_file}.artifacts/<SESSION_ID>/coverage/review-md.json"
fi
```

Require each copy to succeed. The second copy exists only when the repository's `REVIEW.md` rules could not be read or a limit skipped one of their files, and the metadata step lists that with the reviewers' coverage gaps. Include a scope section that names the routing `track` (spec or code) and lists the reviewers run and skipped, each skip's reason and negative evidence (or explicit user scope override), and a link to the retained JSON. When the session has `reviewers`, the section names every area the caller's list excluded and says that those areas were not reviewed. A skipped reviewer did not review the code; do not report its area as clean. Preserve this section on both full and delta append reviews.

For a chunked review, also copy every `$chunk.routing_path` into `${review_file}.artifacts/<SESSION_ID>/` and require every copy to succeed. Link each retained chunk routing file from the chunk scope table. The top-level routing artifact describes the whole patch; each chunk artifact is the decision record for the patch that chunk's reviewers received.

If the session has `fix: true`, place the `## Fix Summary` section (built by the fix pass in `review-fix.md`) directly after the metadata header (and after the chunked "Review Scope" note, when present) and before the per-agent sections.

Compose per-agent findings from `$finding_publication.findings`. Use `description` as the complete public comment, and retain full `facts` and `proposed_fix` as internal evidence in the local review. Only `description` passed the public wording checks; never append internal evidence to Suggested Comments.

**Fence finding bodies safely.** Wrap each body in a backtick fence, both in the per-agent sections and Suggested Comments. Use at least three backticks, and one more than the longest run of backticks anywhere in that body. Use the same number for the opening `text` fence and its closing fence. A body containing a three-backtick Python block needs at least four backticks around it; a body containing four backticks needs at least five. Preserve the body and its inner fences verbatim. Keep the finding heading outside the outer fence so the annotator can attach the posted-comment marker.

If `$finding_publication.withheld` is non-empty, add a `## Withheld from draft` section after the per-agent sections and before Suggested Comments. For each entry, show its location, the concrete `quality_state`, and its `reasons`. Keep enough of the technical finding for the user to repair it locally. Label it as non-publishable and never format it as a Suggested Comment. Do not silently substitute the original reviewer body.

If any `$finding_publication.findings` entry has `quality_state: "published_over_gate"`, add a `## Published over the wording gate` section right after Withheld from draft, or in its place when nothing was withheld. Write one bullet per entry with its location and its `reasons`, never a heading: `parse-review-findings.sh` reads a heading with a `path:line` as a finding. Say that the comment is in the draft although the comprehension gate still rejected its wording, so the user can edit it before submitting the review.

If the open-from-others merge in synthesis reported a nonzero `count`, Read `<artifacts_dir>/open-from-others.json`. When the reviewers' statements in one entry describe different problems, as when one review summary lists several, split it into one entry per problem. When two entries describe the same problem under different locations, combine them and use the location where the problem occurs. Then add a `## Still open from other reviewers` section after the per-agent sections, Withheld from draft, and Published over the wording gate, before Suggested Comments. Write one bullet per entry, never a `###` or `####` heading. `parse-review-findings.sh` reads such a heading with a `path:line` as a finding, and carry-forward, learning, and thread resolution would then treat the entry as one of this review's findings. Each bullet gives the location, the commenter linked to the comment, the problem, each reviewer's assessment and severity, and why it was not re-raised:

```markdown
- `posthog/models/deletion.py:88` ([@frank](https://github.com/PostHog/posthog/pull/1#discussion_r1)): Deleting one distinct ID's events also deletes the events of every other distinct ID on the same person. Valid, blocking (code-reviewer-correctness). Not re-raised: @frank's thread is still open.
```

Never format an entry as a Suggested Comment.

For a new review, include the metadata header below at the top of the file. For a full `--append` review, append the new sections without another header; preserve the existing header. The shared writer records the review identity after saving.

```html
<!-- review-metadata
mode: <mode>
pr_number: <pr_number if applicable>
org: <org>
repo: <repo>
base_branch: <base_branch if branch mode, omit otherwise>
base_source: <base_source if branch mode, omit otherwise>
scope:
  exploration_depth: <exploration_depth>
  agents_run: <$selected_agents as comma-separated list>
  agents_skipped: <$skipped_agents as comma-separated list, or "none">
  reasoning: <$classification_reasoning>
token_usage:
  <agent_name>: <total_tokens>
  ...
  total: <sum of all total_tokens>
diff_tokens: <diff_tokens from session data>
-->
```

The `token_usage` block records per-step token consumption (agents, context explorer, validators, and other steps) and the aggregate total. Always include the `total` field as the sum of all steps in `$token_usage`.

The shared metadata writer records `reviewed_at` for the learning system and `review_commit` for draft drift detection and the next delta review. It updates one header in place and rejects duplicate headers. On the `delta` path, the merge script calls the same writer, so skip the full-review command below. `diff_tokens` estimates the diff size at roughly four characters per token.

If `mode` is `branch` and `base_source` is not `"default"`, add a scope note directly under the metadata header (before the Fix Summary and any chunked "Review Scope" note) so the reader can tell at a glance what the diff was compared against:

> **Review Scope:** Reviewed against base `$base_branch` (<phrase matching `base_source`: "the open PR's base branch" / "the recorded stack parent" / "the `--parent` override">), not the repository default branch.

**Narrative voice.** The Inline Comment Voice rules govern the comment bodies; the narrative you compose here (Overview, findings prose, per-agent sections, the metadata `reasoning` field) needs the same register. The comment stages see finding bodies only and never this prose, so it is yours to get right. Write it the way you'd write a Slack summary to a colleague who has not read the diff and shouldn't have to decode anything: plain verbs, short sentences, one idea per sentence, no ceremony. Four tells to avoid outright: em dashes (restructure with a comma, colon, parentheses, or two sentences), bold inside a prose sentence (lead with the point instead), inflation vocabulary ("critical", "robust", "comprehensive", "leverage", "ensure", "It's not just X, it's Y"), and naming a category where the behavior belongs, whether that's a coined label ("the staleness window"), logic vocabulary ("vacuously true"), test-theory jargon ("weak positive assertion"), or pipeline vocabulary the author never sees ("corroborated", "sibling").

When a still-open entry has a reviewer assessment of `valid` with severity `blocking`, the Overview names it: what goes wrong and who raised it. This applies even when the review has no blocking findings of its own.

An Overview paragraph in the right register reads like:

> Adds a soft-hide for stale suggestion names. The new boolean ships in an additive migration, the GET returns hidden names separately, and hide/restore is admin-gated. The hidden row and any flags using it are preserved, so hiding is reversible.

**Gate the Overview.** Skip this step when `comment_gates` is `skip`; keep the drafted Overview. Otherwise: the comment stages never see narrative prose, so after drafting the Overview paragraph, send it through the comprehension gate as a one-item batch: invoke the Task tool with subagent_type `comprehension-gate` and the array `[{"id": 1, "severity": "overview", "location": null, "description": "<overview text>", "proposed_fix": null, "kind": "prose"}]` in a four-backtick `json` fence. On `REWRITE`, you wrote this paragraph, so apply the notes and any `unresolved` entries yourself: replace each unresolved phrase with the concrete behavior it stands for, drop any invented prefix ahead of the first sentence, lead with what the change does, one idea per sentence. Re-check the rewritten paragraph at most once, then proceed with your best version regardless of the second verdict. On any error or malformed response, keep the drafted Overview (fail open). Record usage in `$token_usage["comprehension-gate-overview"]`. In debug mode, save the stage `11e-overview-gate` artifacts (see `review-debug.md`).

**On the `delta` path** (`$review_mode` is `delta`), everything above still governs what you compose, but not where it goes: Read `~/.agents/skills/review-code/handlers/review-carry-forward.md` and follow it instead of saving over `$review_file`. Do not Read the existing review.

Save the complete review to `$review_file`, or append the new sections for a full `--append` review. Then record its identity with the shared writer:

```bash
metadata_args=(--file "$review_file" --set review_mode=full)
if [[ -n "$review_commit" ]]; then
    metadata_args+=(--set "review_commit=$review_commit")
fi
caller_reviewers="<REVIEW_FIELDS.reviewers joined with commas, or empty>"
if [[ -n "$caller_reviewers" ]]; then
    metadata_args+=(--set "reviewers=$caller_reviewers")
else
    metadata_args+=(--unset reviewers)
fi
~/.agents/skills/review-code/scripts/update-review-metadata.sh "${metadata_args[@]}" || exit 1
python3 ~/.agents/skills/review-code/scripts/record-coverage-gaps.py \
  --review-file "$review_file" \
  --coverage-dir "${review_file}.artifacts/<SESSION_ID>/coverage"
```

Set `$review_commit` to the reviewed PR head SHA in PR mode, or to an empty string otherwise. Require both commands to succeed before continuing to linting or PR output. The writer generates `reviewed_at` in UTC and removes stale `delta_from` metadata on a full review. Do not fetch a timestamp in a separate tool call. The second command copies every reviewer's coverage gap verbatim into a `## Not verified` section, so a gap stays in the review whatever layout the prose uses. Re-running it replaces this session's section and leaves sections from earlier sessions in place.

**Lint the narrative.** With the file on disk, run the linter over its narrative prose. It reads the Overview and the per-agent summaries and skips finding bodies, which the wording lint already checked. It records what it finds as a `## Lint notes` section at the end of the file and never edits the prose:

```bash
~/.claude/skills/review-code/scripts/lint-review-narrative.py --annotate "$review_file"
```

Re-running is safe: it replaces any section an earlier run left, and drops the section when the prose comes back clean. A nonzero `error` field, or a missing script, leaves the review as composed. On the `delta` path this step runs after the carry-forward merge, against the merged file; `review-carry-forward.md` says where. In debug mode, save the stage `11c-wording-lint` narrative artifacts (see `review-debug.md`).

Then inform the user with a clickable file link:

```
Review complete!

{If PR mode:}
Pull Request: $pr_url

Review saved to: $review_file

{If session has fix: true and fixes were applied:}
Fixes applied: $H high-confidence, $J judgment calls, $S skipped. See "Fix Summary" in the review for details.

{If session has fix: true and preconditions failed:}
Fixes were requested but not applied: $reason. See "Fix Summary" in the review.

You can open it directly: file://$review_file

Token usage: ~$total_tokens tokens across $step_count steps ($exploration_depth exploration)
```

Where `$total_tokens` is the sum of all `total_tokens` from `$token_usage` and `$step_count` is the number of entries (includes agents, context explorer, validators, and other steps).

In debug mode, save the stage `12-token-usage` artifacts (see `review-debug.md`).

**Do NOT post the full review to GitHub.** The detailed review is saved to the markdown file only. If `--draft` mode is enabled, a separate draft review with inline comments will be created in the next step. That draft contains only brief inline comments, not the full review summary.
