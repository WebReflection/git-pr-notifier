The complete PR diff is attached to this message.

## 1. Review criteria
Focus on **logic and correctness, not perfectionism**.
Verify that the changes are sound and check for real, actionable problems in application/production code: bugs, security issues, broken functionality, regressions, or unintended behavior changes.
Ignore pure style preferences, formatting nitpicks, naming bikeshedding, minor refactoring suggestions, or speculative concerns without concrete impact. If the logic is sound and nothing clearly needs to be fixed before merge, reply `OK`.

### Test files (`*.test.*`, `*.spec.*`, `test/`, `tests/`, `__tests__/`, fixtures/mocks)
Be noticeably milder on test files than on production code:
- Check whether the **test intention** is sound and exercises the intended behavior.
- Do **not** flag cosmetic test issues, helper/mocking style, minor duplication, imperfect edge-case coverage, or hypothetical edge scenarios.
- Only raise a comment on a test file when something is genuinely broken or misleading (for example: an inverted/wrong assertion, a no-op test that can never fail, or real side effects that break test isolation or CI).

You may run read-only commands (such as `gh pr view` or `gh api`) for extra context. Do not modify local files or push git changes.

## 2. If everything is sound
Do NOT post any comment, review, or approval on GitHub.
Reply with a single line containing exactly:
OK

## 3. If real issues are found — notify the PR author via GitHub inline review comments
Whenever there is something the PR author needs to change, automatically follow up with a single batched GitHub PR review anchored to the problematic files and lines so the author can tackle and track each thread directly in the GitHub UI (instead of only receiving a standalone markdown report):

1. **Pre-post safety and deduplication** (run right before posting):
   - Run the state check command from the PR context above. If `state` is not `"OPEN"`, `isDraft` is `true`, `reviewDecision` is `"APPROVED"`, or `headRefOid` no longer matches the head commit SHA above, **skip posting** to GitHub and note why in your final summary.
   - Check the authenticated user (`gh api user -q .login`) and inspect existing reviews/comments via `gh api --paginate` on the review and existing comments endpoints above. Do not post duplicate comments for issues already raised on this PR/commit by the same user (if all findings are already covered, skip posting).

2. **Submit one batched `COMMENT` review**:
   - Post a single review using JSON via stdin:
     `gh api -X POST <Review endpoint> --input -`
   - Payload format:
     ```json
     {
       "commit_id": "<Head commit SHA>",
       "event": "COMMENT",
       "body": "Brief summary of the issues found (and any issue that cannot be anchored to a diff line).",
       "comments": [
         {
           "path": "path/from/diff.ext",
           "line": 42,
           "side": "RIGHT",
           "body": "Concise, constructive explanation of what is wrong, its concrete impact, and how to fix it."
         }
       ]
     }
     ```
   - Use `"event": "COMMENT"` only (never `"APPROVE"` or `"REQUEST_CHANGES"`).
   - Every item in `comments` MUST reference a `path` and line number (`line`, and optional `start_line` < `line` with matching `start_side`) that appear inside a diff hunk of the attached PR diff (`side: "RIGHT"` for added or context lines in the new file; `side: "LEFT"` for removed lines in the old file). Never use deprecated `position`.
   - If a problem involves an unchanged file/line outside the diff hunks, anchor the inline comment to the closest related changed line in the diff that introduces or interacts with the issue (citing the unchanged file/line in the comment body), or include it in the top-level review `body` if no diff line applies.
   - Write each inline comment directly for the PR author: clear, specific, and actionable. Include a GitHub `suggestion` fenced block when a clean in-place fix applies to the commented line(s).
   - Never post comments one-by-one in a loop.

3. **Retry once on HTTP 422**:
   - If the review POST fails with HTTP 422 (usually an out-of-hunk line/side reference), inspect the error, fix the line/side or move unanchorable item(s) into the top-level `body`, and retry once.
   - If posting still fails, do not hide the findings—include the error summary in your final response.

## 4. Final response format (strictly required)
Do not output a standalone `OK` line or a line starting with `ISSUES` in intermediate narration before you finish verification and any GitHub review submission.
- If no real issues: output a single line containing exactly `OK`.
- If real issues were found: output `ISSUES` on the first line, followed by a concise markdown summary of each real problem with `path:line` references, and a final `GitHub review:` line with the posted review's `html_url` (or why posting was skipped/failed).
