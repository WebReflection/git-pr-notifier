#!/usr/bin/env bash
# Run with: bash tests/check_bot_gate.sh
# Exercise a temporary copy of the worker, never the checkout's config or state.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/check-bot-gate.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp "$ROOT/check_prs.sh" "$TEST_ROOT/check_prs.sh"
cp "$ROOT/prompt.md" "$TEST_ROOT/prompt.md"

HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
TOTAL=0
FAILED=0

mock_reject() {
  printf 'unexpected command:' >> "$TEST_CASE_DIR/forbidden.log"
  printf ' %q' "$@" >> "$TEST_CASE_DIR/forbidden.log"
  printf '\n' >> "$TEST_CASE_DIR/forbidden.log"
  return 97
}

mock_response() {
  local kind="$1" phase=before fixture
  [ ! -f "$TEST_CASE_DIR/diff-fetched" ] || phase=after
  printf '%s:%s:%s\n' "$TEST_CYCLE" "$phase" "$kind" >> "$TEST_CASE_DIR/calls.log"
  fixture="$TEST_CASE_DIR/fixtures/$phase/$kind.json"
  [ -f "$fixture" ] || fixture="$TEST_CASE_DIR/fixtures/before/$kind.json"
  if [ ! -f "$fixture" ]; then
    mock_reject "missing fixture: $kind ($phase)"
    return 97
  fi
  command cat "$fixture"
  # A nonzero gh exit must fail closed even with otherwise valid JSON on stdout.
  if [ -f "$TEST_CASE_DIR/fixtures/$phase/$kind.fail" ]; then
    printf 'synthetic GitHub failure\n' >&2
    return 42
  fi
}

gh() {
  local endpoint="" paginated=0 arg
  case "${1:-} ${2:-}" in
    'pr view')
      if [ "$#" -ne 7 ] || [ "$3" != 17 ] || [ "$4" != -R ] ||
          [ "$5" != example/project ] || [ "$6" != --json ]; then
        mock_reject gh "$@"
        return 97
      fi
      if [ "$7" = "headRefOid,isDraft,statusCheckRollup,mergeable,mergeStateStatus,state,reviewDecision" ]; then
        mock_response recheck
      elif [ "$7" = "headRefOid,title,isDraft,statusCheckRollup,reviews,mergeable,mergeStateStatus,files,state,reviewDecision" ]; then
        mock_response detail
      elif [ "$7" = "state,reviewDecision" ]; then
        mock_response stale
      else
        mock_reject gh "$@"
        return 97
      fi
      ;;
    'pr diff')
      if [ "$#" -ne 5 ] || [ "$3" != 17 ] || [ "$4" != -R ] || [ "$5" != example/project ]; then
        mock_reject gh "$@"
        return 97
      fi
      printf '%s:before:diff\n' "$TEST_CYCLE" >> "$TEST_CASE_DIR/calls.log"
      : > "$TEST_CASE_DIR/diff-fetched"
      if [ -f "$TEST_CASE_DIR/fixtures/before/diff.patch" ]; then
        command cat "$TEST_CASE_DIR/fixtures/before/diff.patch"
      fi
      ;;
    api\ *)
      local has_owner=0 has_name=0 has_number=0 has_threads_query=0
      for arg in "$@"; do
        case "$arg" in
          --paginate) paginated=1 ;;
          rate_limit|graphql|repos/*) endpoint="$arg" ;;
          owner=example) has_owner=1 ;;
          name=project) has_name=1 ;;
          number=17) has_number=1 ;;
          query=*reviewThreads*) has_threads_query=1 ;;
        esac
      done
      case "$endpoint" in
        rate_limit) printf '5000\n' ;;
        'repos/example/project/pulls?state=open&per_page=100')
          [ "$paginated" = 1 ] || { mock_reject gh "$@"; return 97; }
          mock_response pulls
          ;;
        graphql)
          if [ "$paginated" = 1 ] && [ "$has_owner" = 1 ] && [ "$has_name" = 1 ] &&
              [ "$has_number" = 1 ] && [ "$has_threads_query" = 1 ] &&
              [ -f "$TEST_CASE_DIR/fixtures/before/threads.json" ]; then
            mock_response threads
          else
            mock_reject gh "$@"
          fi
          ;;
        # Bot check-runs, issue comments, and unexpected GraphQL endpoints must never be called.
        *) mock_reject gh "$@" ;;
      esac
      ;;
    *) mock_reject gh "$@" ;;
  esac
}

mock_notification() {
  local channel="$1"
  shift
  jq -cn --arg channel "$channel" --args \
    '{channel: $channel, args: $ARGS.positional}' -- "$@" >> "$TEST_CASE_DIR/notifications.jsonl"
}
terminal-notifier() { mock_notification terminal-notifier "$@"; }
osascript() { mock_notification osascript "$@"; }
bunx() { mock_reject bunx "$@"; }

# Functions outrank the worker's real PATH prepending, including on macOS.
export -f gh terminal-notifier osascript bunx mock_reject mock_response mock_notification

start_case() {
  TOTAL=$((TOTAL + 1))
  CASE_NAME="$1"
  CASE_FAILED=0
  ALLOW_AI_CONFIG=0
  CYCLE=0
  CASE_DIR="$TEST_ROOT/$TOTAL"
  WORKER="$CASE_DIR/worker"
  mkdir -p "$WORKER" "$CASE_DIR/fixtures/before" "$CASE_DIR/fixtures/after" "$CASE_DIR/home" "$CASE_DIR/tmp"
  cp "$TEST_ROOT/check_prs.sh" "$WORKER/check_prs.sh"
  cp "$TEST_ROOT/prompt.md" "$WORKER/prompt.md"
  printf '%s\n' \
    'REPO="example/project"' 'AUTHORS="alice"' 'BOT_CHECK_NAME="Review Bot"' \
    'RETRY_LIMIT=1' 'SOUND="default"' 'AI_PROVIDER="test-provider"' \
    'AI_MODEL_ID="test-model"' 'AI_VARIANT="test"' 'AI_TIMEOUT=1' > "$WORKER/config.env"
  : > "$CASE_DIR/notifications.jsonl"
  : > "$CASE_DIR/forbidden.log"
  : > "$CASE_DIR/calls.log"
  jq -n '[{number: 17, user: {login: "alice"}, draft: false}]' > "$CASE_DIR/fixtures/before/pulls.json"
  jq -n --arg head "$HEAD" '{
    headRefOid: $head, title: "Synthetic PR", isDraft: false, state: "OPEN",
    reviewDecision: "REVIEW_REQUIRED", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
    files: [], reviews: [],
    statusCheckRollup: [{__typename: "CheckRun", name: "unit-tests", status: "COMPLETED", conclusion: "SUCCESS"}]
  }' > "$CASE_DIR/fixtures/before/detail.json"
  jq -n --arg head "$HEAD" '{
    headRefOid: $head, isDraft: false, state: "OPEN",
    reviewDecision: "REVIEW_REQUIRED", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
    statusCheckRollup: [{__typename: "CheckRun", name: "unit-tests", status: "COMPLETED", conclusion: "SUCCESS"}]
  }' > "$CASE_DIR/fixtures/after/recheck.json"
}

edit_fixture() {
  local phase="$1" kind="$2" filter="$3" file
  shift 3
  file="$CASE_DIR/fixtures/$phase/$kind.json"
  [ -f "$file" ] || cp "$CASE_DIR/fixtures/before/$kind.json" "$file"
  jq "$@" "$filter" "$file" > "$file.tmp"
  mv "$file.tmp" "$file"
}

run_worker() {
  CYCLE=$((CYCLE + 1))
  rm -f "$CASE_DIR/diff-fetched"
  WORKER_RC=0
  HOME="$CASE_DIR/home" TMPDIR="$CASE_DIR/tmp" GH_CONFIG_DIR="$CASE_DIR/home/gh" \
    GH_TOKEN=synthetic GITHUB_TOKEN=synthetic TEST_CASE_DIR="$CASE_DIR" TEST_CYCLE="$CYCLE" \
    /bin/bash "$WORKER/check_prs.sh" > "$CASE_DIR/worker.$CYCLE.log" 2>&1 || WORKER_RC=$?
}

fail() {
  printf '  FAIL %s: %s\n' "$CASE_NAME" "$*" >&2
  CASE_FAILED=1
}

assert_json() {
  local label="$1" filter="$2" file="$3"
  shift 3
  if ! jq -e "$@" "$filter" "$file" >/dev/null 2>&1; then
    fail "$label"
  fi
}

assert_calls() {
  local phase="$1" kind="$2" count="$3"
  assert_json "expected $count $phase $kind call(s) in cycle $CYCLE" \
    'split("\n") | map(select(. == $call)) | length == $count' "$CASE_DIR/calls.log" \
    -Rs --arg call "$CYCLE:$phase:$kind" --argjson count "$count"
}

assert_common() {
  [ "$WORKER_RC" = 0 ] || fail "worker exit was $WORKER_RC, expected 0"
  [ ! -s "$CASE_DIR/forbidden.log" ] || fail 'an unknown gh, bot API, model, or other forbidden call occurred'
  [ ! -e "$WORKER/state/locks/.check.lock" ] || fail 'worker lock was not cleaned up'
  if [ "$ALLOW_AI_CONFIG" = 0 ]; then
    [ ! -e "$WORKER/kilo-ai.json" ] || fail 'unexpected AI configuration generation'
  fi
  assert_json 'retry budget must remain empty' '. == {}' "$WORKER/state/retries.json"
}

assert_blocked() {
  assert_common
  [ ! -e "$WORKER/PR17.md" ] || fail 'unexpected generated findings report'
  assert_json 'blocked PR must not be recorded or permanently ignored' '. == {}' "$WORKER/state/parsed_prs.json"
  assert_json 'blocked PR must produce no notification of any kind' 'length == 0' "$CASE_DIR/notifications.jsonl" -s
}

assert_ignored() {
  assert_common
  [ ! -e "$WORKER/PR17.md" ] || fail 'unexpected generated findings report'
  assert_json 'PR must be recorded ignored' '
    keys == ["17"] and .["17"].author == "alice" and .["17"].decision == "ignored"
    and .["17"].findings_file == null and .["17"].retries == 0
  ' "$WORKER/state/parsed_prs.json"
  assert_json 'ignored PR must produce no notification' 'length == 0' "$CASE_DIR/notifications.jsonl" -s
}

assert_ready() {
  assert_common
  [ ! -e "$WORKER/PR17.md" ] || fail 'unexpected generated findings report'
  assert_json 'clean PR must be recorded ready without findings or retries' '
    keys == ["17"] and .["17"].author == "alice" and .["17"].decision == "ready"
    and .["17"].findings_file == null and .["17"].retries == 0
    and (.["17"].recorded_at | type == "string" and length > 0)
  ' "$WORKER/state/parsed_prs.json"
  assert_json 'exactly one ready notification must target the synthetic PR' '
    length == 1 and .[0].channel == "terminal-notifier"
    and any(.[0].args[]; contains("PR #17 is ready for review"))
    and (.[0].args | index("https://github.com/example/project/pull/17")) != null
  ' "$CASE_DIR/notifications.jsonl" -s
}

finish_case() {
  if [ "$CASE_FAILED" = 0 ]; then
    printf 'ok %s - %s\n' "$TOTAL" "$CASE_NAME"
  else
    FAILED=$((FAILED + 1))
    printf 'not ok %s - %s\n' "$TOTAL" "$CASE_NAME"
    for diagnostic in "$CASE_DIR"/worker.*.log "$CASE_DIR/forbidden.log" "$CASE_DIR/notifications.jsonl" \
        "$WORKER/state/parsed_prs.json" "$WORKER/state/retries.json" "$WORKER/PR17.md"; do
      [ ! -f "$diagnostic" ] || { printf '  %s\n' "${diagnostic#"$CASE_DIR"/}"; command cat "$diagnostic"; }
    done
  fi
}

# --- Blocked before diff/AI: missing/pending/failing CI, conflicts, unknown mergeability, draft, API error ---
for scenario in \
    no-checks null-checks only-skipped-and-neutral only-ignored-bot-check \
    ci-queued ci-in-progress ci-pending ci-requested ci-waiting \
    ci-failure ci-timed-out ci-action-required ci-cancelled ci-startup-failure ci-stale \
    ci-completed-null-conclusion ci-unknown-entry \
    status-context-pending status-context-expected status-context-failure status-context-error \
    merge-conflicting-dirty merge-conflicting-only merge-dirty-only \
    merge-unknown merge-state-unknown merge-state-draft merge-state-empty \
    draft-in-detail missing-head-commit detail-api-failure detail-empty-response; do
  start_case "$scenario"
  case "$scenario" in
    no-checks) edit_fixture before detail '.statusCheckRollup = []' ;;
    null-checks) edit_fixture before detail '.statusCheckRollup = null' ;;
    only-skipped-and-neutral)
      edit_fixture before detail '.statusCheckRollup = [
        {__typename: "CheckRun", name: "optional", status: "COMPLETED", conclusion: "SKIPPED"},
        {__typename: "CheckRun", name: "CodeQL", status: "COMPLETED", conclusion: "NEUTRAL"}
      ]'
      ;;
    only-ignored-bot-check)
      edit_fixture before detail '.statusCheckRollup = [
        {__typename: "CheckRun", name: "Review Bot", status: "COMPLETED", conclusion: "SUCCESS"}
      ]'
      ;;
    ci-queued)
      edit_fixture before detail '.statusCheckRollup += [{name: "lint", status: "QUEUED", conclusion: null}]'
      ;;
    ci-in-progress)
      edit_fixture before detail '.statusCheckRollup += [{name: "lint", status: "IN_PROGRESS", conclusion: null}]'
      ;;
    ci-pending)
      edit_fixture before detail '.statusCheckRollup += [{name: "lint", status: "PENDING", conclusion: null}]'
      ;;
    ci-requested)
      edit_fixture before detail '.statusCheckRollup += [{name: "lint", status: "REQUESTED", conclusion: null}]'
      ;;
    ci-waiting)
      edit_fixture before detail '.statusCheckRollup += [{name: "lint", status: "WAITING", conclusion: null}]'
      ;;
    ci-failure)
      edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "FAILURE"}]'
      ;;
    ci-timed-out)
      edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "TIMED_OUT"}]'
      ;;
    ci-action-required)
      edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "ACTION_REQUIRED"}]'
      ;;
    ci-cancelled)
      edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "CANCELLED"}]'
      ;;
    ci-startup-failure)
      edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "STARTUP_FAILURE"}]'
      ;;
    ci-stale)
      edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "STALE"}]'
      ;;
    ci-completed-null-conclusion)
      edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: null}]'
      ;;
    ci-unknown-entry)
      edit_fixture before detail '.statusCheckRollup += [{}]'
      ;;
    status-context-pending)
      edit_fixture before detail '.statusCheckRollup += [{__typename: "StatusContext", context: "ci/build", state: "PENDING"}]'
      ;;
    status-context-expected)
      edit_fixture before detail '.statusCheckRollup += [{__typename: "StatusContext", context: "ci/build", state: "EXPECTED"}]'
      ;;
    status-context-failure)
      edit_fixture before detail '.statusCheckRollup += [{__typename: "StatusContext", context: "ci/build", state: "FAILURE"}]'
      ;;
    status-context-error)
      edit_fixture before detail '.statusCheckRollup += [{__typename: "StatusContext", context: "ci/build", state: "ERROR"}]'
      ;;
    merge-conflicting-dirty)
      edit_fixture before detail '.mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"'
      ;;
    merge-conflicting-only)
      edit_fixture before detail '.mergeable = "CONFLICTING" | .mergeStateStatus = "CLEAN"'
      ;;
    merge-dirty-only)
      edit_fixture before detail '.mergeable = "MERGEABLE" | .mergeStateStatus = "DIRTY"'
      ;;
    merge-unknown)
      edit_fixture before detail '.mergeable = "UNKNOWN" | .mergeStateStatus = "CLEAN"'
      ;;
    merge-state-unknown)
      edit_fixture before detail '.mergeable = "MERGEABLE" | .mergeStateStatus = "UNKNOWN"'
      ;;
    merge-state-draft)
      edit_fixture before detail '.mergeable = "MERGEABLE" | .mergeStateStatus = "DRAFT"'
      ;;
    merge-state-empty)
      edit_fixture before detail '.mergeable = "MERGEABLE" | .mergeStateStatus = ""'
      ;;
    draft-in-detail) edit_fixture before detail '.isDraft = true' ;;
    missing-head-commit) edit_fixture before detail '.headRefOid = ""' ;;
    detail-api-failure) : > "$CASE_DIR/fixtures/before/detail.fail" ;;
    detail-empty-response) : > "$CASE_DIR/fixtures/before/detail.json" ;;
  esac
  run_worker
  assert_blocked
  assert_calls before detail 1
  assert_calls before diff 0
  finish_case
done

# Draft PRs in the open pulls list are skipped without calling detail or diff.
start_case draft-pr-skipped
edit_fixture before pulls '.[0].draft = true'
run_worker
assert_blocked
assert_calls before detail 0
assert_calls before diff 0
finish_case

# --- Ready: at least one passed CI check, no failures/pending, no conflicts ---
for scenario in \
    ci-passed-clean ci-passed-blocked-by-review ci-passed-behind ci-passed-has-hooks ci-passed-unstable \
    ci-passed-with-skipped-and-neutral status-context-success \
    bot-check-failed-ignored bot-check-pending-ignored bot-check-name-unset; do
  start_case "$scenario"
  case "$scenario" in
    ci-passed-clean) ;;
    ci-passed-blocked-by-review)
      edit_fixture before detail '.mergeStateStatus = "BLOCKED"'
      edit_fixture after recheck '.mergeStateStatus = "BLOCKED"'
      ;;
    ci-passed-behind)
      edit_fixture before detail '.mergeStateStatus = "BEHIND"'
      edit_fixture after recheck '.mergeStateStatus = "BEHIND"'
      ;;
    ci-passed-has-hooks)
      edit_fixture before detail '.mergeStateStatus = "HAS_HOOKS"'
      edit_fixture after recheck '.mergeStateStatus = "HAS_HOOKS"'
      ;;
    ci-passed-unstable)
      edit_fixture before detail '.mergeStateStatus = "UNSTABLE"'
      edit_fixture after recheck '.mergeStateStatus = "UNSTABLE"'
      ;;
    ci-passed-with-skipped-and-neutral)
      edit_fixture before detail '.statusCheckRollup += [
        {__typename: "CheckRun", name: "Proof", status: "COMPLETED", conclusion: "SKIPPED"},
        {__typename: "CheckRun", name: "CodeQL", status: "COMPLETED", conclusion: "NEUTRAL"}
      ]'
      edit_fixture after recheck '.statusCheckRollup += [
        {__typename: "CheckRun", name: "Proof", status: "COMPLETED", conclusion: "SKIPPED"},
        {__typename: "CheckRun", name: "CodeQL", status: "COMPLETED", conclusion: "NEUTRAL"}
      ]'
      ;;
    status-context-success)
      edit_fixture before detail '.statusCheckRollup = [{__typename: "StatusContext", context: "ci/build", state: "SUCCESS"}]'
      edit_fixture after recheck '.statusCheckRollup = [{__typename: "StatusContext", context: "ci/build", state: "SUCCESS"}]'
      ;;
    bot-check-failed-ignored)
      edit_fixture before detail '.statusCheckRollup += [{__typename: "CheckRun", name: "Review Bot", status: "COMPLETED", conclusion: "FAILURE"}]'
      edit_fixture after recheck '.statusCheckRollup += [{__typename: "CheckRun", name: "Review Bot", status: "COMPLETED", conclusion: "FAILURE"}]'
      ;;
    bot-check-pending-ignored)
      edit_fixture before detail '.statusCheckRollup += [{__typename: "CheckRun", name: "Review Bot", status: "IN_PROGRESS", conclusion: null}]'
      edit_fixture after recheck '.statusCheckRollup += [{__typename: "CheckRun", name: "Review Bot", status: "IN_PROGRESS", conclusion: null}]'
      ;;
    bot-check-name-unset)
      printf '%s\n' \
        'REPO="example/project"' 'AUTHORS="alice"' \
        'RETRY_LIMIT=1' 'SOUND="default"' 'AI_PROVIDER="test-provider"' \
        'AI_MODEL_ID="test-model"' 'AI_VARIANT="test"' 'AI_TIMEOUT=1' > "$WORKER/config.env"
      ;;
  esac
  run_worker
  assert_ready
  assert_calls before detail 1
  assert_calls before diff 1
  assert_calls after recheck 1
  finish_case
done

# Changes requested by a peer still produce a findings report once CI passes and there are no conflicts.
start_case changes-requested-still-reported
edit_fixture before detail '.reviews = [{author: {login: "bob"}, state: "CHANGES_REQUESTED", submittedAt: "2026-11-27T10:00:00Z"}]'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'expected PR17.md findings report'
if [ -f "$WORKER/PR17.md" ]; then
  grep -qF '@bob' "$WORKER/PR17.md" || fail 'expected @bob in PR17.md'
  grep -qF 'CI checks: PASSED (no merge conflicts)' "$WORKER/PR17.md" || fail 'expected CI header in PR17.md'
fi
assert_json 'PR with changes requested must be recorded ready with findings_file' '
  keys == ["17"] and .["17"].decision == "ready" and .["17"].findings_file == "PR17.md"
' "$WORKER/state/parsed_prs.json"
assert_json 'warning notification must mention 1 findings' '
  length == 1 and any(.[0].args[]; contains("1 findings, see PR17.md"))
' "$CASE_DIR/notifications.jsonl" -s
finish_case

# Already approved/merged/closed PRs are ignored before diff/AI.
for scenario in already-approved already-merged already-closed; do
  start_case "$scenario"
  case "$scenario" in
    already-approved) edit_fixture before detail '.reviewDecision = "APPROVED"' ;;
    already-merged) edit_fixture before detail '.state = "MERGED"' ;;
    already-closed) edit_fixture before detail '.state = "CLOSED"' ;;
  esac
  run_worker
  assert_ignored
  assert_calls before diff 0
  finish_case
done

# Post-AI recheck blocks notification when the PR changes, develops conflicts, fails CI, or recheck fails.
for scenario in \
    head-changes-after-diff draft-after-diff conflict-after-diff merge-unknown-after-diff \
    ci-failing-after-diff ci-pending-after-diff recheck-api-failure recheck-empty-response; do
  start_case "$scenario"
  case "$scenario" in
    head-changes-after-diff) edit_fixture after recheck '.headRefOid = $head' --arg head "$OTHER_HEAD" ;;
    draft-after-diff) edit_fixture after recheck '.isDraft = true' ;;
    conflict-after-diff) edit_fixture after recheck '.mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"' ;;
    merge-unknown-after-diff) edit_fixture after recheck '.mergeable = "UNKNOWN" | .mergeStateStatus = "UNKNOWN"' ;;
    ci-failing-after-diff)
      edit_fixture after recheck '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "FAILURE"}]'
      ;;
    ci-pending-after-diff)
      edit_fixture after recheck '.statusCheckRollup += [{name: "e2e", status: "IN_PROGRESS", conclusion: null}]'
      ;;
    recheck-api-failure) : > "$CASE_DIR/fixtures/after/recheck.fail" ;;
    recheck-empty-response) : > "$CASE_DIR/fixtures/after/recheck.json" ;;
  esac
  run_worker
  assert_blocked
  assert_calls before diff 1
  assert_calls after recheck 1
  finish_case
done

# Post-AI recheck records ignored if the PR was approved, merged, or closed while AI ran.
for scenario in approved-after-diff merged-after-diff closed-after-diff; do
  start_case "$scenario"
  case "$scenario" in
    approved-after-diff) edit_fixture after recheck '.reviewDecision = "APPROVED"' ;;
    merged-after-diff) edit_fixture after recheck '.state = "MERGED"' ;;
    closed-after-diff) edit_fixture after recheck '.state = "CLOSED"' ;;
  esac
  run_worker
  assert_ignored
  assert_calls before diff 1
  assert_calls after recheck 1
  finish_case
done

# Failing CI skips & retries silently across cycles, clearing stale retries, then succeeds once CI passes.
start_case failing-ci-becomes-clean-next-cycle
edit_fixture before detail '.statusCheckRollup += [{name: "e2e", status: "COMPLETED", conclusion: "FAILURE"}]'
mkdir -p "$WORKER/state"
printf '%s\n' '{"17":{"retries":1,"kind":"bot-failed"}}' > "$WORKER/state/retries.json"
run_worker
assert_blocked
assert_calls before diff 0
edit_fixture before detail '.statusCheckRollup = [{name: "unit-tests", status: "COMPLETED", conclusion: "SUCCESS"}]'
run_worker
assert_ready
assert_calls before diff 1
assert_calls after recheck 1
finish_case

# Conflicting PR skips & retries silently, then succeeds once conflicts are resolved.
start_case conflict-resolved-next-cycle
edit_fixture before detail '.mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"'
run_worker
assert_blocked
assert_calls before diff 0
edit_fixture before detail '.mergeable = "MERGEABLE" | .mergeStateStatus = "BLOCKED"'
edit_fixture after recheck '.mergeable = "MERGEABLE" | .mergeStateStatus = "BLOCKED"'
run_worker
assert_ready
assert_calls before diff 1
assert_calls after recheck 1
finish_case

# Blocked PR stays silent beyond RETRY_LIMIT without being permanently ignored.
start_case blocked-remains-silent-beyond-retry-limit
edit_fixture before detail '.statusCheckRollup = [{name: "unit-tests", status: "COMPLETED", conclusion: "FAILURE"}]'
run_worker
assert_blocked
run_worker
assert_blocked
assert_calls before detail 1
assert_calls before diff 0
finish_case

# Clean PR notifies only once and is skipped on subsequent cycles.
start_case clean-notifies-only-once
run_worker
assert_ready
assert_calls before diff 1
assert_calls after recheck 1
cp "$WORKER/state/parsed_prs.json" "$CASE_DIR/first-state.json"
run_worker
assert_ready
cmp -s "$CASE_DIR/first-state.json" "$WORKER/state/parsed_prs.json" || fail 'ready state changed on repeated cycle'
assert_calls before detail 0
assert_calls before diff 0
assert_calls after recheck 0
finish_case

# Mock kilo2 CLI invocation: models takes no args, run uses -m provider/model#variant and --archived.
make_mock_kilo2() {
  local reply="$1" models_out="${2:-test-provider/test-model}" bin="$CASE_DIR/bin/kilo2"
  mkdir -p "$CASE_DIR/bin"
  cat > "$bin" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  --version)
    printf 'kilo2 v0.0.0-v2-synthetic\n'
    ;;
  models)
    if [ "\$#" -ne 1 ]; then
      printf 'ERROR: Unexpected positional argument\n' >&2
      exit 1
    fi
    printf '%s\n' "$models_out"
    ;;
  run)
    shift
    printf '%s' "\${1:-}" > "$CASE_DIR/kilo2.prompt"
    printf '%s\n' "\$@" > "$CASE_DIR/kilo2.args"
    has_model=0 has_archived=0 has_variant_flag=0
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        -m) [ "\${2:-}" = "test-provider/test-model#test" ] && has_model=1; shift 2 ;;
        --archived) has_archived=1; shift ;;
        --variant) has_variant_flag=1; shift 2 ;;
        *) shift ;;
      esac
    done
    [ "\$has_model" = 1 ] || { printf 'wrong -m arg\n' >&2; exit 2; }
    [ "\$has_archived" = 1 ] || { printf 'missing --archived\n' >&2; exit 2; }
    [ "\$has_variant_flag" = 0 ] || { printf 'unexpected --variant flag for kilo2\n' >&2; exit 2; }
    jq -cn --arg text "$reply" '{type:"text",part:{text:\$text}}'
    ;;
  *) exit 2 ;;
esac
EOF
  chmod +x "$bin"
  printf 'AI_BIN="%s"\n' "$bin" >> "$WORKER/config.env"
  printf 'diff --git a/a.txt b/a.txt\n+hello\n' > "$CASE_DIR/fixtures/before/diff.patch"
}

start_case ai-kilo2-ok
ALLOW_AI_CONFIG=1
make_mock_kilo2 "OK"
run_worker
assert_ready
assert_calls before diff 1
assert_calls after recheck 1
finish_case

start_case ai-kilo2-issues
ALLOW_AI_CONFIG=1
make_mock_kilo2 $'ISSUES\n- a.txt:1 synthetic bug'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'expected PR17.md with AI findings'
if [ -f "$WORKER/PR17.md" ]; then
  grep -qF 'synthetic bug' "$WORKER/PR17.md" || fail 'expected AI finding text in PR17.md'
fi
assert_json 'PR with AI issues must be recorded ready with findings_file' '
  keys == ["17"] and .["17"].decision == "ready" and .["17"].findings_file == "PR17.md"
' "$WORKER/state/parsed_prs.json"
finish_case

start_case ai-kilo2-prompt-inline-review
ALLOW_AI_CONFIG=1
edit_fixture before detail '.title = "Fix $(uname) `id` %s \"quotes\""'
make_mock_kilo2 "OK"
run_worker
assert_ready
[ -f "$CASE_DIR/kilo2.prompt" ] || fail 'expected captured AI prompt'
if [ -f "$CASE_DIR/kilo2.prompt" ]; then
  grep -qF 'Fix $(uname) `id` %s "quotes"' "$CASE_DIR/kilo2.prompt" || fail 'PR title was not preserved literally in prompt'
  grep -qF "Head commit SHA: $HEAD" "$CASE_DIR/kilo2.prompt" || fail 'missing head commit SHA in prompt'
  grep -qF 'repos/example/project/pulls/17/reviews' "$CASE_DIR/kilo2.prompt" || fail 'missing PR reviews endpoint in prompt'
  grep -qF 'repos/example/project/pulls/17/comments' "$CASE_DIR/kilo2.prompt" || fail 'missing PR comments endpoint in prompt'
  grep -qF '"event": "COMMENT"' "$CASE_DIR/kilo2.prompt" || fail 'missing COMMENT review event instruction in prompt'
  grep -qF 'gh api -X POST' "$CASE_DIR/kilo2.prompt" || fail 'missing gh api POST instruction in prompt'
  grep -qF '*.test.*' "$CASE_DIR/kilo2.prompt" || fail 'missing test-file guidance from prompt.md'
  grep -qF 'test intention' "$CASE_DIR/kilo2.prompt" || fail 'missing milder test intention guidance from prompt.md'
fi
finish_case

start_case ai-kilo2-custom-prompt-file
ALLOW_AI_CONFIG=1
printf 'Custom prompt body with $(literal) `ticks` and %%s.\n' > "$WORKER/custom-prompt.md"
printf 'AI_PROMPT_FILE="custom-prompt.md"\n' >> "$WORKER/config.env"
make_mock_kilo2 "OK"
run_worker
assert_ready
[ -f "$CASE_DIR/kilo2.prompt" ] || fail 'expected captured custom AI prompt'
if [ -f "$CASE_DIR/kilo2.prompt" ]; then
  grep -qF 'Custom prompt body with $(literal) `ticks` and %s.' "$CASE_DIR/kilo2.prompt" || fail 'custom prompt body was not loaded literally'
fi
finish_case

start_case ai-kilo2-missing-prompt-file
ALLOW_AI_CONFIG=1
rm -f "$WORKER/prompt.md"
make_mock_kilo2 "OK"
run_worker
assert_common
[ ! -e "$CASE_DIR/kilo2.prompt" ] || fail 'missing prompt file must not invoke kilo2 run'
[ -f "$WORKER/PR17.md" ] || fail 'expected PR17.md for missing prompt failure'
if [ -f "$WORKER/PR17.md" ]; then
  grep -qF 'prompt file' "$WORKER/PR17.md" || fail 'expected missing prompt file reason in PR17.md'
fi
assert_json 'missing prompt file must record ai-failed after retry limit' '
  keys == ["17"] and .["17"].decision == "ai-failed" and .["17"].findings_file == "PR17.md"
' "$WORKER/state/parsed_prs.json"
finish_case

start_case ai-kilo2-model-missing
ALLOW_AI_CONFIG=1
make_mock_kilo2 "OK" "test-provider/other-model"
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'expected PR17.md for ai-failed'
assert_json 'missing model must record ai-failed after retry limit' '
  keys == ["17"] and .["17"].decision == "ai-failed" and .["17"].findings_file == "PR17.md"
' "$WORKER/state/parsed_prs.json"
finish_case

# Mock v1 CLI invocation: still passes -m provider/model --variant <v> without --archived.
start_case ai-v1-ok
ALLOW_AI_CONFIG=1
mkdir -p "$CASE_DIR/bin"
cat > "$CASE_DIR/bin/kilo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --version) printf '7.8.40\n' ;;
  models)
    [ "$#" -eq 1 ] || exit 1
    printf 'test-provider/test-model\n'
    ;;
  run)
    shift
    has_model=0 has_variant=0 has_archived=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -m) [ "${2:-}" = "test-provider/test-model" ] && has_model=1; shift 2 ;;
        --variant) [ "${2:-}" = "test" ] && has_variant=1; shift 2 ;;
        --archived) has_archived=1; shift ;;
        *) shift ;;
      esac
    done
    [ "$has_model" = 1 ] && [ "$has_variant" = 1 ] && [ "$has_archived" = 0 ] || exit 2
    printf '{"type":"text","part":{"text":"OK"}}\n'
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$CASE_DIR/bin/kilo"
printf 'AI_BIN="%s"\n' "$CASE_DIR/bin/kilo" >> "$WORKER/config.env"
printf 'diff --git a/a.txt b/a.txt\n+hello\n' > "$CASE_DIR/fixtures/before/diff.patch"
run_worker
assert_ready
assert_calls before diff 1
assert_calls after recheck 1
finish_case

# Stopping an in-flight worker tears down its AI child process group, temp files, and lock.
start_case stop-kills-ai-process-group
ALLOW_AI_CONFIG=1
cp "$ROOT/stop.sh" "$WORKER/stop.sh"
mkdir -p "$CASE_DIR/bin"
cat > "$CASE_DIR/bin/kilo2" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  --version) printf 'kilo2 v0.0.0-v2-synthetic\n' ;;
  models) printf 'test-provider/test-model\n' ;;
  run)
    sleep 30 &
    grandchild=\$!
    printf '%s\n' "\$\$" > "$CASE_DIR/ai.pid"
    printf '%s\n' "\$grandchild" > "$CASE_DIR/grandchild.pid"
    wait "\$grandchild"
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$CASE_DIR/bin/kilo2"
printf 'AI_BIN="%s"\nAI_TIMEOUT=30\n' "$CASE_DIR/bin/kilo2" >> "$WORKER/config.env"
printf 'diff --git a/a.txt b/a.txt\n+hello\n' > "$CASE_DIR/fixtures/before/diff.patch"
CYCLE=1
HOME="$CASE_DIR/home" TMPDIR="$CASE_DIR/tmp" GH_CONFIG_DIR="$CASE_DIR/home/gh" \
  GH_TOKEN=synthetic GITHUB_TOKEN=synthetic TEST_CASE_DIR="$CASE_DIR" TEST_CYCLE="$CYCLE" \
  /bin/bash "$WORKER/check_prs.sh" > "$CASE_DIR/worker.1.log" 2>&1 &
worker_pid=$!
waited=0
while [ ! -s "$CASE_DIR/grandchild.pid" ] && [ "$waited" -lt 100 ]; do
  sleep 0.1
  waited=$((waited + 1))
done
if [ ! -s "$CASE_DIR/ai.pid" ] || [ ! -s "$CASE_DIR/grandchild.pid" ]; then
  kill -9 "$worker_pid" 2>/dev/null || true
  wait "$worker_pid" 2>/dev/null || true
  fail 'mock kilo2 did not start in time'
else
  ai_child_pid="$(command cat "$CASE_DIR/ai.pid")"
  grandchild_pid="$(command cat "$CASE_DIR/grandchild.pid")"
  # Run stop.sh with a mocked crontab so the real user crontab is untouched.
  crontab() {
    case "${1:-}" in
      -l) printf '# git-pr-notifier-job\n*/2 * * * * %s/check_prs.sh\n' "$WORKER" ;;
      -) command cat >/dev/null ;;
    esac
  }
  export -f crontab
  stop_rc=0
  /bin/bash "$WORKER/stop.sh" > "$CASE_DIR/stop.log" 2>&1 || stop_rc=$?
  unset -f crontab
  wait "$worker_pid" 2>/dev/null || true
  [ "$stop_rc" = 0 ] || fail "stop.sh exit was $stop_rc, expected 0"
  if kill -0 "$worker_pid" 2>/dev/null; then
    kill -9 "$worker_pid" 2>/dev/null || true
    fail "worker pid $worker_pid survived stop.sh"
  fi
  if kill -0 "$ai_child_pid" 2>/dev/null; then
    kill -9 "$ai_child_pid" 2>/dev/null || true
    fail "AI child pid $ai_child_pid survived stop.sh"
  fi
  if kill -0 "$grandchild_pid" 2>/dev/null; then
    kill -9 "$grandchild_pid" 2>/dev/null || true
    fail "AI grandchild pid $grandchild_pid survived stop.sh"
  fi
  [ ! -e "$WORKER/state/locks/.check.lock" ] || fail 'worker lock was not cleaned up after stop.sh'
  if compgen -G "$CASE_DIR/tmp/pr17.*" >/dev/null; then
    fail 'temp AI files leaked after stop.sh'
  fi
fi
finish_case

# --- Follow-up on tracked PRs with an active PRN.md findings report ---
setup_followup_pr() {
  mkdir -p "$WORKER/state"
  jq -n '{
    "17": {
      author: "alice",
      decision: "ready",
      recorded_at: "2026-11-30T10:00:00Z",
      findings_file: "PR17.md",
      retries: 0
    }
  }' > "$WORKER/state/parsed_prs.json"
  printf '# PR #17 - findings\n\nISSUES\n- a.txt:1 previous issue\n' > "$WORKER/PR17.md"
  jq -n '{state: "OPEN", reviewDecision: "REVIEW_REQUIRED"}' > "$CASE_DIR/fixtures/before/stale.json"
  cp "$CASE_DIR/fixtures/after/recheck.json" "$CASE_DIR/fixtures/before/recheck.json"
}

set_threads_fixture() {
  local nodes_json
  nodes_json="$(jq -n "$1")"
  jq -n --argjson nodes "$nodes_json" '{
    data: {
      viewer: {login: "reviewer"},
      repository: {
        pullRequest: {
          reviewThreads: {
            pageInfo: {hasNextPage: false, endCursor: null},
            nodes: $nodes
          }
        }
      }
    }
  }' > "$CASE_DIR/fixtures/before/threads.json"
}

start_case followup-resolved-ready-to-approve
setup_followup_pr
set_threads_fixture '[
  {
    id: "T1",
    isResolved: true,
    comments: {
      nodes: [
        {id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"},
        {id: "C2", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r2"}
      ]
    }
  }
]'
run_worker
assert_common
[ ! -e "$WORKER/PR17.md" ] || fail 'expected PR17.md to be removed once comments are resolved'
assert_calls before threads 1
assert_calls before diff 0
assert_json 'resolved PR must clear findings_file and remain ready' '
  keys == ["17"] and .["17"].decision == "ready" and .["17"].findings_file == null
  and (.["17"] | has("notified_reply_ids") | not)
' "$WORKER/state/parsed_prs.json"
assert_json 'exactly one ready-to-approve notification must fire' '
  length == 1 and .[0].channel == "terminal-notifier"
  and any(.[0].args[]; contains("PR #17 comments resolved") and contains("ready to approve"))
  and (.[0].args | index("https://github.com/example/project/pull/17")) != null
' "$CASE_DIR/notifications.jsonl" -s
# Next cycle must skip follow-up completely and not notify again.
run_worker
assert_common
assert_calls before threads 0
assert_calls before diff 0
assert_json 'resolved PR must not notify again on subsequent cycle' 'length == 1' "$CASE_DIR/notifications.jsonl" -s
finish_case

start_case followup-resolved-waits-for-ci
setup_followup_pr
set_threads_fixture '[
  {
    id: "T1",
    isResolved: true,
    comments: {nodes: [{id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"}]}
  }
]'
edit_fixture before recheck '.statusCheckRollup += [{name: "lint", status: "IN_PROGRESS", conclusion: null}]'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'PR17.md must remain while CI on fix commit is pending'
assert_calls before threads 1
assert_calls before diff 0
assert_json 'must stay silent while CI is pending' 'length == 0' "$CASE_DIR/notifications.jsonl" -s
# Once CI passes, PR17.md is removed and ready-to-approve notification fires.
edit_fixture before recheck '.statusCheckRollup = [{__typename: "CheckRun", name: "unit-tests", status: "COMPLETED", conclusion: "SUCCESS"}]'
run_worker
assert_common
[ ! -e "$WORKER/PR17.md" ] || fail 'PR17.md should be removed once CI passes'
assert_calls before diff 0
assert_json 'ready-to-approve notification must fire once CI passes' '
  length == 1 and any(.[0].args[]; contains("PR #17 comments resolved"))
' "$CASE_DIR/notifications.jsonl" -s
finish_case

start_case followup-question-notifies-and-deduplicates-then-resolves
setup_followup_pr
# Cycle 1: unresolved thread with no peer reply yet -> silent.
set_threads_fixture '[
  {
    id: "T1",
    isResolved: false,
    comments: {nodes: [{id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"}]}
  }
]'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'PR17.md must remain while thread is unresolved'
assert_calls before diff 0
assert_json 'no notification before peer replies' 'length == 0' "$CASE_DIR/notifications.jsonl" -s
# Cycle 2: peer posts a follow-up question -> question-mark notification, PR17.md kept.
set_threads_fixture '[
  {
    id: "T1",
    isResolved: false,
    comments: {
      nodes: [
        {id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"},
        {id: "C2", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r2"}
      ]
    }
  }
]'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'PR17.md must remain after follow-up question'
assert_calls before diff 0
assert_json 'question notification must fire with comment url and PR group' '
  length == 1
  and any(.[0].args[]; contains("❓ PR #17: @alice replied to your review comment"))
  and (.[0].args | index("https://github.com/example/project/pull/17#discussion_r2")) != null
  and (.[0].args | index("https://github.com/example/project/pull/17")) != null
' "$CASE_DIR/notifications.jsonl" -s
assert_json 'reply id must be recorded for deduplication' '
  .["17"].findings_file == "PR17.md" and .["17"].notified_reply_ids == ["C2"]
' "$WORKER/state/parsed_prs.json"
# Cycle 3: unchanged thread -> deduplicated, no duplicate notification.
run_worker
assert_common
assert_json 'duplicate question notification must not fire' 'length == 1' "$CASE_DIR/notifications.jsonl" -s
# Cycle 4: reviewer answers the peer -> silent.
set_threads_fixture '[
  {
    id: "T1",
    isResolved: false,
    comments: {
      nodes: [
        {id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"},
        {id: "C2", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r2"},
        {id: "C3", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r3"}
      ]
    }
  }
]'
run_worker
assert_common
assert_json 'viewer reply must not trigger notification' 'length == 1' "$CASE_DIR/notifications.jsonl" -s
# Cycle 5: peer asks a second follow-up question -> notifies again, PR17.md still kept.
set_threads_fixture '[
  {
    id: "T1",
    isResolved: false,
    comments: {
      nodes: [
        {id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"},
        {id: "C2", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r2"},
        {id: "C3", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r3"},
        {id: "C4", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r4"}
      ]
    }
  }
]'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'PR17.md must remain while thread is unresolved'
assert_json 'second peer question must notify again' '
  length == 2
  and any(.[1].args[]; contains("❓ PR #17: @alice replied to your review comment"))
  and (.[1].args | index("https://github.com/example/project/pull/17#discussion_r4")) != null
' "$CASE_DIR/notifications.jsonl" -s
# Cycle 6: thread resolved -> PR17.md removed, ready-to-approve notification fires.
set_threads_fixture '[
  {
    id: "T1",
    isResolved: true,
    comments: {
      nodes: [
        {id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"},
        {id: "C2", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r2"},
        {id: "C3", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r3"},
        {id: "C4", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r4"}
      ]
    }
  }
]'
run_worker
assert_common
[ ! -e "$WORKER/PR17.md" ] || fail 'PR17.md should be removed after resolution'
assert_json 'resolved state must clear findings_file and notified_reply_ids' '
  .["17"].findings_file == null and (.["17"] | has("notified_reply_ids") | not)
' "$WORKER/state/parsed_prs.json"
assert_json 'ready-to-approve notification must fire after resolution' '
  length == 3 and any(.[2].args[]; contains("✅ PR #17 comments resolved"))
' "$CASE_DIR/notifications.jsonl" -s
finish_case

start_case followup-multiple-new-replies
setup_followup_pr
set_threads_fixture '[
  {
    id: "T1",
    isResolved: false,
    comments: {
      nodes: [
        {id: "C1", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r1"},
        {id: "C2", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r2"}
      ]
    }
  },
  {
    id: "T2",
    isResolved: false,
    comments: {
      nodes: [
        {id: "C3", author: {login: "reviewer"}, url: "https://github.com/example/project/pull/17#discussion_r3"},
        {id: "C4", author: {login: "alice"}, url: "https://github.com/example/project/pull/17#discussion_r4"}
      ]
    }
  }
]'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'PR17.md must remain while threads are unresolved'
assert_json 'multiple replies must send one combined question notification' '
  length == 1
  and any(.[0].args[]; contains("❓ PR #17: 2 new follow-up comments on your review"))
' "$CASE_DIR/notifications.jsonl" -s
finish_case

start_case followup-no-viewer-threads-ignored
setup_followup_pr
set_threads_fixture '[
  {
    id: "T1",
    isResolved: true,
    comments: {nodes: [{id: "C1", author: {login: "bob"}, url: "https://github.com/example/project/pull/17#discussion_r1"}]}
  }
]'
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'PR17.md must not be removed when viewer has zero review threads'
assert_json 'zero viewer threads must not trigger ready notification' 'length == 0' "$CASE_DIR/notifications.jsonl" -s
finish_case

start_case followup-approved-cleans-stale-report
setup_followup_pr
jq -n '{state: "OPEN", reviewDecision: "APPROVED"}' > "$CASE_DIR/fixtures/before/stale.json"
run_worker
assert_common
[ ! -e "$WORKER/PR17.md" ] || fail 'stale cleanup must remove PR17.md for approved PR'
assert_calls before threads 0
assert_json 'approved PR must clear findings_file in state' '
  .["17"].findings_file == null
' "$WORKER/state/parsed_prs.json"
assert_json 'approved PR must produce no notification' 'length == 0' "$CASE_DIR/notifications.jsonl" -s
finish_case

start_case followup-graphql-error-fails-closed
setup_followup_pr
jq -n '{errors: [{message: "API rate limit exceeded"}]}' > "$CASE_DIR/fixtures/before/threads.json"
run_worker
assert_common
[ -f "$WORKER/PR17.md" ] || fail 'PR17.md must remain on GraphQL error'
assert_json 'GraphQL error must not notify' 'length == 0' "$CASE_DIR/notifications.jsonl" -s
finish_case

printf '%s tests, %s failed\n' "$TOTAL" "$FAILED"
[ "$FAILED" = 0 ]
