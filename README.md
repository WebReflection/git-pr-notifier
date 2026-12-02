# git-pr-notifier

Currently tested on macOS - **experimental**

  * `mv config.env.example config.env` before or after changing variables
  * verify settings for `kilo-ai.json` to be sure are the desirable one
  * edit `prompt.md` (or set `AI_PROMPT_FILE` in `config.env`) to customize the AI review instructions without touching `check_prs.sh`
  * `./start.sh` to start the crontab work (requires authorization) - `./start.sh` to restart it
  * `./stop.sh` to stop the crontab work if active (requires authorization)
  * `./start.sh clean` to erase `cron_check.log` and transient state: `state/parsed_prs.json` and `state/retries.json` are kept since they make the bootstrap faster, while the whole `state` folder gets removed when neither exists (refused if a check is in flight)

This should check and validate via Kilocode AI your chosen peer within its PRs and, once everything is fine, it should notify you about it, or inform you there were issues (and post a batched `COMMENT` review with inline GitHub code comments on the affected lines for the PR author).

Notifications require at least one passed CI check with no failing or pending CI checks, and a non-conflicting mergeable status (rechecked after the local AI counter-check). PRs with failing, pending, or missing CI checks, or with merge conflicts, are skipped and rechecked silently each cycle, without consuming the AI retry limit.

For PRs that still have an active `PR<N>.md` findings report, each cycle follows up on review threads started by your GitHub user without re-running the AI counter-check: if a peer posts a follow-up comment or question on an unresolved thread, you get a `❓` notification while `PR<N>.md` stays in place; once all of your review threads are resolved (and CI passes with no merge conflicts), `PR<N>.md` is removed and you get a `✅` notification that the PR is ready to approve.

That's it, feel free to contribute 👋
