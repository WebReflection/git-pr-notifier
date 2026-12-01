#!/usr/bin/env bash
# git-pr-notifier - worker.
# Invoked by cron every 2 minutes (installed by start.sh) and once by start.sh.
# For new open PRs in $REPO authored by any login in $AUTHORS: wait for CI checks to pass
# and the PR to have no merge conflicts, counter-verify the diff with the local Kilo CLI,
# run heuristic scans, notify on macOS, and persist findings. State lives in ./state/.
set -euo pipefail

export PATH="$HOME/.bun/bin:/opt/homebrew/bin:/usr/bin:/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# --- Configuration: every value is mandatory and comes from config.env ---
# No defaults here on purpose: real repo/author/model details must not be
# published in this repository. See config.env.example.
REPO=""
AUTHORS=""
BOT_CHECK_NAME=""  # optional; when set, excluded from CI check evaluation
RETRY_LIMIT=""
SOUND=""
AI_PROVIDER=""
AI_MODEL_ID=""
AI_VARIANT=""
AI_TIMEOUT=""
AI_BIN=""  # optional Kilo CLI override; resolved after config.env is sourced
AI_CONFIG="$SCRIPT_DIR/kilo-ai.json"

# shellcheck disable=SC1091
if [ -f "$SCRIPT_DIR/config.env" ]; then
  source "$SCRIPT_DIR/config.env"
fi

# Headless (cron) gh auth: the macOS keyring is unreadable outside GUI
# sessions. gh_token.env holds `export GH_TOKEN=...` (chmod 600, gitignored).
# shellcheck disable=SC1091
if [ -f "$SCRIPT_DIR/gh_token.env" ]; then
  source "$SCRIPT_DIR/gh_token.env"
fi

# Normalize AUTHORS (comma-separated GitHub logins) into a JSON array for the
# jq filters below. GitHub logins cannot contain whitespace or commas, so
# stripping all whitespace first is safe and tolerates "a, b" or stray commas.
authors_json="$(printf '%s' "$AUTHORS" | tr -d '[:space:]' | jq -cR 'split(",") | map(select(length > 0))')"

STATE_DIR="$SCRIPT_DIR/state"
STATE_FILE="$STATE_DIR/parsed_prs.json"
RETRY_FILE="$STATE_DIR/retries.json"  # internal: retry counters for undecided PRs
LOCK_DIR="$STATE_DIR/locks/.check.lock"
PID_FILE="$LOCK_DIR/pid"

mkdir -p "$STATE_DIR/locks"

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
now_iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

# Every knob must come from config.env: fail loudly instead of running
# unattended with empty values.
missing=""
for var in REPO AUTHORS RETRY_LIMIT SOUND AI_PROVIDER AI_MODEL_ID AI_VARIANT AI_TIMEOUT; do
  [ -n "${!var:-}" ] || missing="$missing $var"
done
if [ -n "$missing" ]; then
  log "ERROR: missing required config in config.env (see config.env.example):$missing"
  exit 1
fi
AI_MODEL="$AI_PROVIDER/$AI_MODEL_ID"

# Which Kilo CLI runs the AI counter-check. Precedence: AI_BIN from
# config.env > the first `kilo2` or `kilo` on PATH (including ~/.bun/bin
# above) > the published npm CLI via bunx. AI_BIN is expanded unquoted, so it
# is a single executable path (or a command prefix like the bunx fallback)
# without spaces. Both kilo2 (`models`, `run -m <provider/model#variant>
# --auto --archived --format json`) and v1 (`models`, `run -m <provider/model>
# --variant <v> --auto --format json`) are supported.
if [ -z "${AI_BIN:-}" ]; then
  AI_BIN="$(command -v kilo2 || command -v kilo || true)"
fi
if [ -z "$AI_BIN" ]; then
  AI_BIN="bunx @kilocode/cli"
fi

# notify <message> [url] [group]: desktop notification. With terminal-notifier
# installed and a url given, clicking the notification opens the url in the
# browser; otherwise falls back to a plain osascript notification.
notify() {
  local msg="$1" url="${2:-}" group="${3:-${2:-}}"
  if [ -n "$url" ] && command -v terminal-notifier >/dev/null 2>&1; then
    if terminal-notifier -title "Kilo PR Watcher" -message "$msg" -sound "$SOUND" -group "$group" -open "$url" >/dev/null 2>&1; then
      return
    fi
    log "WARN: terminal-notifier notification failed: $msg (falling back to osascript)"
  fi
  if ! osascript -e "display notification \"$msg\" with title \"Kilo PR Watcher\" sound name \"${SOUND}\"" >/dev/null 2>&1; then
    log "WARN: osascript notification failed: $msg"
  fi
}

count_lines() { printf '%s' "$1" | grep -c . || true; }

# with_timeout <seconds> <cmd...>: run cmd in its own process group; on expiry
# kill the whole group and exit 124 (GNU timeout convention), and on TERM/INT/HUP
# forward termination to the whole group so stopping check_prs.sh leaves no orphans.
with_timeout() {
  local secs="$1"; shift
  local -a cmd=(perl -e '
    use POSIX qw(WNOHANG :errno_h);
    my $secs = shift @ARGV;
    my $pid;
    my $terminate = sub {
      my ($code) = @_;
      alarm 0;
      if (defined $pid && $pid > 0) {
        kill "TERM", -$pid, $pid;
        my $deadline = time() + 2;
        my $reaped = 0;
        while (time() < $deadline) {
          my $r = waitpid($pid, &WNOHANG);
          if ($r == $pid || $r == -1) { $reaped = 1; last; }
          select(undef, undef, undef, 0.05);
        }
        if (!$reaped) {
          kill "KILL", -$pid, $pid;
          waitpid($pid, 0);
        } else {
          kill "KILL", -$pid;
        }
      }
      exit $code;
    };
    $SIG{TERM} = sub { $terminate->(143); };
    $SIG{INT}  = sub { $terminate->(130); };
    $SIG{HUP}  = sub { $terminate->(129); };
    $SIG{ALRM} = sub {
      alarm 0;
      if (defined $pid && $pid > 0) {
        kill "KILL", -$pid, $pid;
        waitpid($pid, 0);
      }
      exit 124;
    };
    defined($pid = fork()) or exit 127;
    if ($pid == 0) {
      $SIG{TERM} = $SIG{INT} = $SIG{HUP} = $SIG{ALRM} = "DEFAULT";
      setpgrp(0, 0);
      exec @ARGV or exit 127;
    }
    alarm $secs;
    my $r;
    do { $r = waitpid($pid, 0); } while ($r == -1 && $! == EINTR);
    my $st = $?;
    exit(($st & 127) ? 128 + ($st & 127) : ($st >> 8));
  ' "$secs" "$@")
  # When launched via `with_timeout ... &`, replace the subshell with perl so
  # $! is the supervisor PID directly and receives SIGTERM from cleanup().
  if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
    exec "${cmd[@]}"
  else
    "${cmd[@]}"
  fi
}

# Require at least one passed CI check, zero failing/pending/unrecognized CI checks,
# and a non-conflicting (determined) mergeable status before running AI or notifying.
# Sets PR_WAIT_REASON on failure (returns 1).
pr_is_ready() {
  local detail_json="$1" expected_head="${2:-}" status_line
  PR_WAIT_REASON="could not inspect PR readiness"
  if [ -z "$detail_json" ]; then
    return 1
  fi
  if ! status_line="$(jq -r --arg expected_head "$expected_head" --arg bot_name "${BOT_CHECK_NAME:-}" '
      def check_name: (.name // .context // "unnamed check");
      def is_check_run:
        ((.__typename // "") == "CheckRun")
        or ((.__typename // "") == "" and (has("status") or (has("name") and (has("context") | not))));
      def is_status_context:
        ((.__typename // "") == "StatusContext")
        or ((.__typename // "") == "" and (has("context") or (has("state") and (has("status") | not))));
      def is_passed:
        (is_check_run and .status == "COMPLETED" and .conclusion == "SUCCESS")
        or (is_status_context and .state == "SUCCESS");
      def is_neutral_or_skipped:
        is_check_run and .status == "COMPLETED"
        and (.conclusion == "NEUTRAL" or .conclusion == "SKIPPED");
      def is_pending:
        (is_check_run and (.status == "QUEUED" or .status == "IN_PROGRESS" or .status == "PENDING"
                           or .status == "REQUESTED" or .status == "WAITING"))
        or (is_status_context and (.state == "PENDING" or .state == "EXPECTED"));
      def is_failing:
        (is_check_run and .status == "COMPLETED"
         and (.conclusion == "FAILURE" or .conclusion == "TIMED_OUT" or .conclusion == "ACTION_REQUIRED"
              or .conclusion == "CANCELLED" or .conclusion == "STARTUP_FAILURE" or .conclusion == "STALE"))
        or (is_status_context and (.state == "FAILURE" or .state == "ERROR"));

      if (type != "object") then
        "WAIT:invalid PR details payload"
      elif ((.headRefOid // "") | length) == 0 then
        "WAIT:missing head commit"
      elif ($expected_head != "" and .headRefOid != $expected_head) then
        "WAIT:PR head commit changed"
      elif .state != "OPEN" then
        "WAIT:PR is not open (state=\(.state // "unknown"))"
      elif (.isDraft // false) == true then
        "WAIT:PR is a draft"
      elif (.reviewDecision // "") == "APPROVED" then
        "WAIT:PR is already approved"
      elif (.mergeable // "") == "CONFLICTING" or (.mergeStateStatus // "") == "DIRTY" then
        "WAIT:PR has merge conflicts (mergeable=\(.mergeable // ""), mergeStateStatus=\(.mergeStateStatus // ""))"
      elif (.mergeable // "") != "MERGEABLE" or (.mergeStateStatus // "") == "UNKNOWN"
           or (.mergeStateStatus // "") == "DRAFT" or ((.mergeStateStatus // "") | length) == 0 then
        "WAIT:PR mergeability is not ready (mergeable=\(.mergeable // ""), mergeStateStatus=\(.mergeStateStatus // ""))"
      elif ((.statusCheckRollup // []) | type) != "array" then
        "WAIT:invalid CI statusCheckRollup payload"
      else
        [ (.statusCheckRollup // [])[]
          | select($bot_name == "" or (check_name != $bot_name))
        ] as $checks
        | [ $checks[] | select(is_failing) | "\(check_name) (\(.conclusion // .state))" ] as $failing
        | [ $checks[] | select(is_pending) | "\(check_name) (\(.status // .state))" ] as $pending
        | [ $checks[] | select((is_passed or is_neutral_or_skipped or is_pending or is_failing) | not) | check_name ] as $unknown
        | [ $checks[] | select(is_passed) ] as $passed
        | if ($failing | length) > 0 then
            "WAIT:failing CI checks: \($failing | join(", "))"
          elif ($pending | length) > 0 then
            "WAIT:CI checks still pending: \($pending | join(", "))"
          elif ($unknown | length) > 0 then
            "WAIT:unrecognized CI check status: \($unknown | join(", "))"
          elif ($passed | length) == 0 then
            "WAIT:no passed CI checks yet"
          else
            "READY"
          end
      end
    ' <<<"$detail_json" 2>/dev/null)"; then
    return 1
  fi
  if [ "$status_line" = "READY" ]; then
    PR_WAIT_REASON=""
    return 0
  fi
  PR_WAIT_REASON="${status_line#WAIT:}"
  [ -n "$PR_WAIT_REASON" ] || PR_WAIT_REASON="PR is not ready"
  return 1
}

# --- Lock (mkdir-based; no flock on macOS) ---
LOCK_ACQUIRED=0
if mkdir "$LOCK_DIR" 2>/dev/null; then
  LOCK_ACQUIRED=1
else
  old_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    log "check already in flight (pid $old_pid); exiting"
    exit 0
  fi
  log "stale lock detected; removing and retrying"
  rm -rf "$LOCK_DIR"
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_ACQUIRED=1
  else
    log "ERROR: failed to acquire lock; exiting"
    exit 1
  fi
fi
printf '%s\n' "$$" > "$PID_FILE"

ai_pid=""
ai_diff=""
ai_out=""
ai_err=""

stop_ai_child() {
  if [ -n "${ai_pid:-}" ] && kill -0 "$ai_pid" 2>/dev/null; then
    kill "$ai_pid" 2>/dev/null || true
    local waited=0
    while kill -0 "$ai_pid" 2>/dev/null && [ "$waited" -lt 40 ]; do
      sleep 0.1
      waited=$((waited + 1))
    done
    if kill -0 "$ai_pid" 2>/dev/null; then
      kill -9 "$ai_pid" 2>/dev/null || true
    fi
    wait "$ai_pid" 2>/dev/null || true
  fi
  ai_pid=""
}

cleanup() {
  # Only the top-level worker owns the lock and child cleanup.
  [ "${BASH_SUBSHELL:-0}" -eq 0 ] || return 0
  stop_ai_child
  rm -f "${ai_diff:-}" "${ai_out:-}" "${ai_err:-}"
  if [ "$LOCK_ACQUIRED" = "1" ] && [ "$(cat "$PID_FILE" 2>/dev/null || true)" = "$$" ]; then
    rm -rf "$LOCK_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# --- Preflight ---
# --- Preflight: gh must reach the API with the effective credential ---
# gh auth status exits 1 under cron because the macOS keyring is unreadable
# there, even when GH_TOKEN (gh_token.env) is valid; validate with a real call.
if ! gh api rate_limit -q .resources.core.remaining >/dev/null 2>&1; then
  log "ERROR: gh API check failed (invalid GH_TOKEN from gh_token.env, or no network); full error follows:"
  gh api rate_limit 2>&1 | while IFS= read -r line; do log "  | $line"; done
  exit 1
fi

# --- Fetch all open PRs (one paginated call chain per run) ---
log "fetching open PRs from $REPO"
prs="$(gh api --paginate "repos/$REPO/pulls?state=open&per_page=100" | jq -s 'add // [] | map({number, author: {login: (.user.login // "")}, isDraft: (.draft // false)})')"
log "fetched $(jq 'length' <<<"$prs") open PRs"

# --- Load state (missing/empty/corrupt -> {}) ---
state="{}"
if [ -s "$STATE_FILE" ] && jq -e . "$STATE_FILE" >/dev/null 2>&1; then
  state="$(cat "$STATE_FILE")"
fi
retries="{}"
if [ -s "$RETRY_FILE" ] && jq -e . "$RETRY_FILE" >/dev/null 2>&1; then
  retries="$(cat "$RETRY_FILE")"
fi

# --- Stale report cleanup: PRN.md files are only useful while their PR is
# actionable. Silently remove them when the PR is closed, merged, or has been
# approved by a peer meanwhile; failures keep the file and only log. ---
open_numbers=",$(jq -r '[.[].number | tostring] | join(",")' <<<"$prs"),"
shopt -s nullglob
for report in "$SCRIPT_DIR"/PR*.md; do
  [[ "$report" =~ PR([0-9]+)\.md$ ]] || continue
  n="${BASH_REMATCH[1]}"
  if [[ "$open_numbers" != *",$n,"* ]]; then
    rm -f "$report"
    if jq -e --arg n "$n" 'has($n)' <<<"$state" >/dev/null 2>&1; then
      state="$(jq --arg n "$n" '.[$n].findings_file = null | del(.[$n].notified_reply_ids)' <<<"$state")"
    fi
    log "removed stale report PR${n}.md (PR #$n is closed or merged)"
    continue
  fi
  if stale_json="$(gh pr view "$n" -R "$REPO" --json state,reviewDecision 2>/dev/null)"; then
    stale_state="$(jq -r '.state // ""' <<<"$stale_json")"
    stale_decision="$(jq -r '.reviewDecision // ""' <<<"$stale_json")"
    if [ "$stale_state" != "OPEN" ] || [ "$stale_decision" = "APPROVED" ]; then
      rm -f "$report"
      if jq -e --arg n "$n" 'has($n)' <<<"$state" >/dev/null 2>&1; then
        state="$(jq --arg n "$n" '.[$n].findings_file = null | del(.[$n].notified_reply_ids)' <<<"$state")"
      fi
      log "removed stale report PR${n}.md (PR #$n state=$stale_state reviewDecision=$stale_decision)"
    fi
  else
    log "WARN: could not fetch PR #$n state; keeping PR${n}.md"
  fi
done
shopt -u nullglob

# Work copy so jq can read state without huge argv (--slurpfile).
tmp_state="$STATE_DIR/.state.work.json"
printf '%s' "$state" > "$tmp_state"

record() {
  # record <number> <author> <decision> <findings_file_json_literal> <retries>
  local number="$1" author="$2" decision="$3" findings_file="$4" r="$5"
  state="$(jq --arg n "$number" --arg a "$author" --arg d "$decision" \
             --arg ts "$(now_iso)" --argjson ff "$findings_file" --argjson r "$r" \
             '.[$n] = {author: $a, decision: $d,
                      recorded_at: $ts, findings_file: $ff, retries: $r}' <<<"$state")"
  log "recorded PR #$number: decision=$decision"
}

record_notified_replies() {
  # record_notified_replies <number> <ids_json_array>
  local number="$1" ids_json="$2"
  state="$(jq --arg n "$number" --argjson ids "$ids_json" '
    .[$n].notified_reply_ids = (((.[$n].notified_reply_ids // []) + $ids) | unique)
  ' <<<"$state")"
}

bump_retry() {
  # bump_retry <number> <kind> -> increments counter; new count in BUMP_RESULT
  local number="$1" kind="$2" r
  r="$(jq -n --argjson retries "$retries" --arg n "$number" '($retries[$n].retries // 0)')"
  r=$((r + 1))
  retries="$(jq -n --argjson retries "$retries" --arg n "$number" --argjson r "$r" --arg k "$kind" \
             '($retries | .[$n] = {retries: $r, kind: $k})')"
  BUMP_RESULT="$r"
}

clear_retry() {
  retries="$(jq -n --argjson retries "$retries" --arg n "$1" '($retries | del(.[$n]))')"
}

# --- Batch-record all unknown non-watched PRs as "ignored" (no extra API calls) ---
before_len="$(jq 'length' <<<"$state")"
state="$(jq --slurpfile S "$tmp_state" --arg ts "$(now_iso)" --argjson authors "$authors_json" '
  reduce (.[] | . as $it | (($it.author.login // "") as $login
           | select(($authors | index($login)) | not))
          | select(($S[0] | has($it.number | tostring)) | not)) as $pr ($S[0];
    . + {($pr.number | tostring): {author: ($pr.author.login // ""),
         decision: "ignored", recorded_at: $ts, findings_file: null, retries: 0}})
' <<<"$prs")"
after_len="$(jq 'length' <<<"$state")"
log "recorded $((after_len - before_len)) non-watched PRs as ignored"

# --- Follow-up on tracked watched-author PRs that still have an active PRN.md ---
# Inspects review threads started by the authenticated GitHub user without re-running AI:
# - All our review threads resolved (+ CI green, no conflicts) -> remove PRN.md & notify ready to approve.
# - Unresolved thread has new peer reply/question -> notify with ❓ and keep PRN.md for next cycle.
authors_followup="$(jq -c --slurpfile S "$tmp_state" --argjson authors "$authors_json" '
  [.[] | . as $pr | ($pr.author.login // "") as $login
   | select(($authors | index($login)) != null)
   | ($S[0][$pr.number | tostring] // null) as $rec
   | select($rec != null
            and ($rec.decision // "") == "ready"
            and (($rec.findings_file // "") | length) > 0)
   | {number: $pr.number, author: $login, findings_file: $rec.findings_file,
      notified_reply_ids: ($rec.notified_reply_ids // [])}]
' <<<"$prs")"
log "watching authors: $AUTHORS"
log "tracked PRs with findings to follow up: $(jq 'length' <<<"$authors_followup")"

repo_owner="${REPO%%/*}"
repo_name="${REPO#*/}"
IFS= read -r -d '' followup_threads_query <<'EOF' || true
query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
  viewer { login }
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          comments(first: 100) {
            nodes {
              id
              author { login }
              url
            }
          }
        }
      }
    }
  }
}
EOF

if [ -n "$repo_owner" ] && [ -n "$repo_name" ] && [ "$repo_owner/$repo_name" = "$REPO" ]; then
  while IFS= read -r fpr; do
    [ -n "$fpr" ] || continue
    number="$(jq -r '.number' <<<"$fpr")"
    pr_author="$(jq -r '.author // ""' <<<"$fpr")"
    findings_file_name="$(jq -r '.findings_file // ""' <<<"$fpr")"
    notified_ids_json="$(jq -c '.notified_reply_ids // []' <<<"$fpr")"
    out_file="$SCRIPT_DIR/$findings_file_name"

    if [ ! -f "$out_file" ]; then
      log "PR #$number (follow-up): $findings_file_name not found on disk; skipping"
      continue
    fi

    if ! threads_raw="$(gh api graphql --paginate \
          -f owner="$repo_owner" -f name="$repo_name" -F number="$number" \
          -f query="$followup_threads_query" 2>/dev/null)" \
       || ! threads_summary="$(jq -s --argjson notified "$notified_ids_json" '
         if (length == 0)
            or any(.[]; type != "object" or ((.errors // []) | length) > 0)
            or ((.[0].data.viewer.login // "") == "")
            or (.[0].data.repository.pullRequest == null)
         then
           error("invalid graphql reviewThreads payload")
         else
           (.[0].data.viewer.login) as $me
           | [ .[].data.repository.pullRequest.reviewThreads.nodes[]? | select(. != null) ] as $all_threads
           | [ $all_threads[]
               | select((.comments.nodes // []) | length > 0)
               | select((.comments.nodes[0].author.login // "") == $me)
             ] as $my_threads
           | [ $my_threads[] | select((.isResolved // false) == false) ] as $unresolved
           | [ $unresolved[]
               | (.comments.nodes // []) as $cs
               | ([ range(0; $cs | length) | select(($cs[.].author.login // "") == $me) ] | max) as $last_me
               | $cs[($last_me + 1):][]
               | select((.author.login // "") != "" and (.author.login // "") != $me and ((.id // "") | length) > 0)
               | {id, author: .author.login, url: (.url // "")}
             ] as $pending_replies
           | [ $pending_replies[] | . as $r | select(($notified | index($r.id)) == null) ] as $new_replies
           | {
               my_threads: ($my_threads | length),
               unresolved: ($unresolved | length),
               new_replies: $new_replies
             }
         end
       ' <<<"$threads_raw" 2>/dev/null)"; then
      log "WARN: PR #$number (follow-up): could not inspect review threads; retrying next cycle"
      continue
    fi

    my_threads="$(jq -r '.my_threads' <<<"$threads_summary")"
    unresolved="$(jq -r '.unresolved' <<<"$threads_summary")"
    if [ "$my_threads" -eq 0 ]; then
      log "PR #$number (follow-up): no review threads by authenticated user; skipping"
      continue
    fi

    if [ "$unresolved" -eq 0 ]; then
      if ! detail="$(gh pr view "$number" -R "$REPO" --json headRefOid,isDraft,statusCheckRollup,mergeable,mergeStateStatus,state,reviewDecision 2>/dev/null)" \
         || [ -z "$detail" ] \
         || ! jq -e 'type == "object"' <<<"$detail" >/dev/null 2>&1; then
        log "WARN: PR #$number (follow-up): could not fetch PR readiness; retrying next cycle"
        continue
      fi
      pr_state="$(jq -r '.state // ""' <<<"$detail")"
      review_decision="$(jq -r '.reviewDecision // ""' <<<"$detail")"
      if [ "$pr_state" = "MERGED" ] || [ "$pr_state" = "CLOSED" ] || [ "$review_decision" = "APPROVED" ]; then
        rm -f "$out_file"
        record "$number" "$pr_author" "ignored" "null" 0
        clear_retry "$number"
        log "PR #$number (follow-up): state=$pr_state reviewDecision=$review_decision; removed $findings_file_name"
        continue
      fi
      if ! pr_is_ready "$detail"; then
        log "PR #$number (follow-up): all $my_threads review thread(s) resolved, waiting silently ($PR_WAIT_REASON)"
        continue
      fi
      rm -f "$out_file"
      log "PR #$number (follow-up): all $my_threads review thread(s) resolved and CI passed; ready to approve"
      notify "✅ PR #$number comments resolved — ready to approve" "https://github.com/$REPO/pull/$number"
      record "$number" "$pr_author" "ready" "null" 0
      clear_retry "$number"
    else
      new_reply_count="$(jq '.new_replies | length' <<<"$threads_summary")"
      if [ "$new_reply_count" -gt 0 ]; then
        new_reply_ids="$(jq -c '[.new_replies[].id]' <<<"$threads_summary")"
        pr_url="https://github.com/$REPO/pull/$number"
        if [ "$new_reply_count" -eq 1 ]; then
          reply_author="$(jq -r '.new_replies[0].author' <<<"$threads_summary")"
          reply_url="$(jq -r '.new_replies[0].url // ""' <<<"$threads_summary")"
          [ -n "$reply_url" ] || reply_url="$pr_url"
          followup_msg="❓ PR #$number: @$reply_author replied to your review comment"
        else
          reply_url="$pr_url"
          followup_msg="❓ PR #$number: $new_reply_count new follow-up comments on your review"
        fi
        log "PR #$number (follow-up): $new_reply_count new reply/replies on unresolved review thread(s); notifying and keeping $findings_file_name"
        notify "$followup_msg" "$reply_url" "$pr_url"
        record_notified_replies "$number" "$new_reply_ids"
      else
        log "PR #$number (follow-up): $unresolved/$my_threads review thread(s) still unresolved; waiting"
      fi
    fi
  done < <(jq -c '.[]' <<<"$authors_followup")
fi

# --- Watched-author PRs not yet decided ---
authors_unknown="$(jq -c --slurpfile S "$tmp_state" --argjson authors "$authors_json" '
  [.[] | . as $pr | (($pr.author.login // "") as $login
    | select(($authors | index($login)) != null))
   | select(($S[0] | has($pr.number | tostring)) | not)]
' <<<"$prs")"
log "new PRs by watched authors to check: $(jq 'length' <<<"$authors_unknown")"

while IFS= read -r pr; do
  [ -n "$pr" ] || continue
  number="$(jq -r '.number' <<<"$pr")"
  pr_author="$(jq -r '.author.login // ""' <<<"$pr")"

  # Drafts: skip until ready for review; leave unknown (no retry budget).
  if [ "$(jq -r '.isDraft // false' <<<"$pr")" = "true" ]; then
    log "PR #$number is a draft; leaving untracked until out of draft"
    continue
  fi

  if ! detail="$(gh pr view "$number" -R "$REPO" --json headRefOid,title,isDraft,statusCheckRollup,reviews,mergeable,mergeStateStatus,files,state,reviewDecision 2>/dev/null)" \
     || [ -z "$detail" ] \
     || ! jq -e 'type == "object"' <<<"$detail" >/dev/null 2>&1; then
    log "WARN: could not fetch details for PR #$number; retrying next cycle"
    continue
  fi

  # --- Already approved or merged/closed: nothing to notify; record as ignored ---
  pr_state="$(jq -r '.state // ""' <<<"$detail")"
  review_decision="$(jq -r '.reviewDecision // ""' <<<"$detail")"
  if [ "$pr_state" = "MERGED" ] || [ "$pr_state" = "CLOSED" ] || [ "$review_decision" = "APPROVED" ]; then
    record "$number" "$pr_author" "ignored" "null" 0
    clear_retry "$number"
    log "PR #$number: state=$pr_state reviewDecision=$review_decision; recorded as ignored"
    continue
  fi

  head_sha="$(jq -r '.headRefOid // ""' <<<"$detail")"
  # Wait silently until CI checks pass and the PR has no merge conflicts,
  # without spending the AI retry budget or permanently ignoring the PR.
  if [ -z "$head_sha" ] || ! pr_is_ready "$detail"; then
    clear_retry "$number"
    log "PR #$number: waiting silently (${PR_WAIT_REASON:-missing head commit})"
    continue
  fi

  # --- CI passed and no conflicts: heuristic scan ---
  findings_file="null"
  notify_msg="✅ PR #$number is ready for review"
  out_file="$SCRIPT_DIR/PR${number}.md"

  changes_requested="$(jq -r '
    [ (.reviews // [])[] | select(.author != null) ]
    | sort_by(.submittedAt)
    | group_by(.author.login)
    | map(.[-1])
    | map(select(.state == "CHANGES_REQUESTED") | "- @" + .author.login)
    | unique
    | join("\n")' <<<"$detail")"

  findings_count=0
  sections=""
  if [ -n "$changes_requested" ]; then
    findings_count=$((findings_count + $(count_lines "$changes_requested")))
    sections+="## Changes requested"$'\n\n'"$changes_requested"$'\n\n'
  fi

  # --- AI counter-check: verify the diff with the local Kilo CLI ---
  ai_status="skipped"
  ai_text=""
  ai_reason=""
  ai_detail=""
  ai_note="skipped (no diff)"
  ai_diff="$(mktemp "${TMPDIR:-/tmp}/pr${number}.diff.XXXXXX")"
  ai_out="$(mktemp "${TMPDIR:-/tmp}/pr${number}.ai.XXXXXX")"
  ai_err="$(mktemp "${TMPDIR:-/tmp}/pr${number}.aierr.XXXXXX")"
  if ! gh pr diff "$number" -R "$REPO" > "$ai_diff" 2>/dev/null; then
    ai_status="failed"
    ai_reason="could not fetch PR diff (gh pr diff failed)"
  elif [ ! -s "$ai_diff" ]; then
    log "PR #$number: diff is empty; skipping AI counter-check"
  else
    # shellcheck disable=SC2086  # AI_BIN may be a two-word command (bunx fallback)
    if ! ai_version="$($AI_BIN --version 2>/dev/null)"; then
      ai_status="failed"
      ai_reason="sanity check failed: $AI_BIN is not runnable"
    # shellcheck disable=SC2086  # AI_BIN may be a two-word command (bunx fallback)
    elif ! ai_models="$($AI_BIN models 2>/dev/null)" || ! grep -qxF "$AI_MODEL" <<<"$ai_models"; then
      ai_status="failed"
      ai_reason="sanity check failed: model $AI_MODEL not resolvable via $AI_BIN models"
    else
      [ -f "$AI_CONFIG" ] || printf '%s\n' \
        '{"$schema":"https://app.kilo.ai/config.json","sandbox":{"enabled":false}}' > "$AI_CONFIG"
      pr_title="$(jq -r '.title // ""' <<<"$detail")"
      ai_prompt_header="$(printf '%s\n' \
        "Counter-verify pull request #${number} titled \"${pr_title}\" in repository ${REPO} (head commit: ${head_sha})." \
        "" \
        "PR context:" \
        "- Repository: ${REPO}" \
        "- PR number: ${number}" \
        "- Head commit SHA: ${head_sha}" \
        "- State check command: gh pr view ${number} -R ${REPO} --json state,isDraft,reviewDecision,headRefOid" \
        "- Review endpoint: repos/${REPO}/pulls/${number}/reviews" \
        "- Existing comments endpoint: repos/${REPO}/pulls/${number}/comments")"
      IFS= read -r -d '' ai_prompt_body <<'EOF' || true
The complete PR diff is attached to this message.

## 1. Review criteria
Verify that the changes are sound and check for real, actionable problems: bugs, security issues, broken functionality, regressions, missing edge cases, or unintended behavior changes. Ignore pure style preferences, formatting nitpicks, or speculative concerns without concrete impact.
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
EOF
      ai_prompt="${ai_prompt_header}"$'\n\n'"${ai_prompt_body}"
      ai_run_args=()
      case "$ai_version $(basename "${AI_BIN%% *}")" in
        *kilo2*|*-v2*)
          ai_run_args=(-m "${AI_MODEL}#${AI_VARIANT}" --auto --archived --format json)
          ;;
        *)
          ai_run_args=(-m "$AI_MODEL" --variant "$AI_VARIANT" --auto --format json)
          ;;
      esac
      log "PR #$number: running AI counter-check with $AI_MODEL via $AI_BIN (reasoning: $AI_VARIANT)"
      # shellcheck disable=SC2086  # AI_BIN may be a two-word command (bunx fallback)
      with_timeout "$AI_TIMEOUT" env KILO_CONFIG="$AI_CONFIG" $AI_BIN run \
        "$ai_prompt" \
        "${ai_run_args[@]}" \
        --title "PR #${number} counter-check" \
        -f "$ai_diff" > "$ai_out" 2> "$ai_err" &
      ai_pid=$!
      wait "$ai_pid" && AI_RC=0 || AI_RC=$?
      ai_pid=""
      AI_TEXT="$(jq -rs '[.[] | select(.type=="text") | .part.text] | join("\n")' "$ai_out" 2>/dev/null)" || AI_TEXT=""
      ai_detail="$(tail -n 8 "$ai_err" 2>/dev/null || true)"
      if [ "$AI_RC" = "124" ]; then
        ai_status="failed"
        ai_reason="kilo run timed out after ${AI_TIMEOUT}s"
      elif [ "$AI_RC" != "0" ]; then
        ai_status="failed"
        ai_reason="kilo run exited with code $AI_RC"
      elif [ -z "$AI_TEXT" ]; then
        ai_status="failed"
        ai_reason="kilo run produced no assistant output"
      else
        ai_verdict=""
        while IFS= read -r ai_line; do
          ai_up="$(printf '%s' "$ai_line" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
          case "$ai_up" in
            OK|OK.|OK:|OK!) ai_verdict="ok"; break ;;
            ISSUES*) ai_verdict="issues"; break ;;
          esac
        done <<<"$AI_TEXT"
        case "$ai_verdict" in
          ok) ai_status="ok"; ai_note="OK" ;;
          issues)
            ai_status="issues"
            ai_text="$AI_TEXT"
            ai_note="issues found (see below)"
            ;;
          *)
            ai_status="failed"
            ai_reason="unexpected AI reply format (no OK/ISSUES verdict line)"
            ;;
        esac
      fi
    fi
  fi
  rm -f "$ai_diff" "$ai_out" "$ai_err"
  ai_diff=""
  ai_out=""
  ai_err=""

  # The AI call can take minutes. Do not notify about an older head, a PR
  # that turned into a draft, developed conflicts, or failed CI, or one that
  # was approved/merged/closed while the counter-check was running.
  if ! recheck_detail="$(gh pr view "$number" -R "$REPO" --json headRefOid,isDraft,statusCheckRollup,mergeable,mergeStateStatus,state,reviewDecision 2>/dev/null)" \
     || [ -z "$recheck_detail" ] \
     || ! jq -e 'type == "object"' <<<"$recheck_detail" >/dev/null 2>&1; then
    log "WARN: PR #$number: could not recheck PR state after counter-check; retrying next cycle"
    continue
  fi
  recheck_state="$(jq -r '.state // ""' <<<"$recheck_detail")"
  recheck_decision="$(jq -r '.reviewDecision // ""' <<<"$recheck_detail")"
  if [ "$recheck_state" = "MERGED" ] || [ "$recheck_state" = "CLOSED" ] || [ "$recheck_decision" = "APPROVED" ]; then
    record "$number" "$pr_author" "ignored" "null" 0
    clear_retry "$number"
    log "PR #$number: state=$recheck_state reviewDecision=$recheck_decision after counter-check; recorded as ignored"
    continue
  fi
  if ! pr_is_ready "$recheck_detail" "$head_sha"; then
    clear_retry "$number"
    log "PR #$number: PR readiness changed during counter-check; waiting silently ($PR_WAIT_REASON)"
    continue
  fi

  if [ "$ai_status" = "failed" ]; then
    bump_retry "$number" "ai-failed"
    if [ "$BUMP_RESULT" -ge "$RETRY_LIMIT" ]; then
      {
        echo "# PR #$number - AI counter-check failed"
        echo
        echo "https://github.com/$REPO/pull/$number"
        echo
        echo "_This is an AI/tooling failure, **not** a verdict on the PR. CI checks: PASSED (no merge conflicts). Scanned: $(now_iso)._"
        echo
        echo "- Model: \`$AI_MODEL\` via \`$AI_BIN\` (reasoning: $AI_VARIANT)"
        echo "- Reason: $ai_reason"
        if [ -n "$ai_detail" ]; then
          echo "- Last CLI output:"
          echo
          echo '```'
          printf '%s\n' "$ai_detail"
          echo '```'
        fi
        printf '%s' "$sections"
      } > "$out_file"
      log "PR #$number: AI counter-check failed after $BUMP_RESULT cycles -> ai-failed (see PR${number}.md)"
      if [ "$findings_count" -gt 0 ]; then
        notify "⚠️ PR #$number - $findings_count finding(s) in PR${number}.md (AI counter-check failed; details inside)" "https://github.com/$REPO/pull/$number"
      else
        notify "☠️ PR #$number needs attention: AI counter-check failed (AI issue, not a PR problem)" "https://github.com/$REPO/pull/$number"
      fi
      record "$number" "$pr_author" "ai-failed" "\"PR${number}.md\"" "$BUMP_RESULT"
      clear_retry "$number"
    else
      log "PR #$number: AI counter-check failed ($ai_reason); retrying (cycle $BUMP_RESULT/$RETRY_LIMIT)"
    fi
    continue
  fi

  if [ "$ai_status" = "issues" ]; then
    findings_count=$((findings_count + 1))
    sections+="## AI counter-check findings"$'\n\n'"$ai_text"$'\n\n'
  fi

  if [ "$findings_count" -gt 0 ]; then
    {
      echo "# PR #$number - findings"
      echo
      echo "https://github.com/$REPO/pull/$number"
      echo
      echo "_CI checks: PASSED (no merge conflicts). AI counter-check: $ai_note. Scanned: $(now_iso)._"
      echo
      printf '%s' "$sections"
    } > "$out_file"
    findings_file="\"PR${number}.md\""
    notify_msg="⚠️ PR #$number is ready for review - $findings_count findings, see PR${number}.md"
  else
    rm -f "$out_file"
  fi

  log "PR #$number: CI passed and no conflicts; AI counter-check: $ai_status; $findings_count finding(s)"
  notify "$notify_msg" "https://github.com/$REPO/pull/$number"
  record "$number" "$pr_author" "ready" "$findings_file" 0
  clear_retry "$number"
done < <(jq -c '.[]' <<<"$authors_unknown")

# --- Persist state atomically ---
jq . <<<"$state" > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
jq . <<<"$retries" > "$RETRY_FILE.tmp" && mv "$RETRY_FILE.tmp" "$RETRY_FILE"
log "state persisted: $(jq 'length' <<<"$state") PRs tracked, $(jq 'length' <<<"$retries") awaiting retry"
log "done"
