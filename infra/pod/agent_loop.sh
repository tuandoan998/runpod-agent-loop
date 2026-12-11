#!/usr/bin/env bash
# Pod: unattended feature loop. One fresh `claude -p` session per feature, driven by the repo's harness
# (feature_list.json, scripts/harness.py, scripts/verify.sh, CLAUDE.md, .claude/skills).
#
#   cd $REPO_DIR && infra/pod/agent_loop.sh          # usually started by gpu_up.sh --loop inside tmux, day or night
#   RUN_BRANCH=agent/run-20261205-0900 infra/pod/agent_loop.sh   # continue that run's branch (e.g. after an early exit)
#
# Per iteration: pick feature → claude -p → (usage limit? sleep until reset, retry) → auto-commit leftovers →
# review (no protected changes?) → scripts/verify.sh quick → push branch. Stops on: no workable feature,
# MAX_FEATURES, MAX_HOURS, MAX_CONSECUTIVE_FAILS, too many limit waits, a weekly limit, or a protected change.
# Then: push, summary by notification, pod stop. The pod can only push branches: you open the PR.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 1
# shellcheck disable=SC1090
[ -f ~/.infra/env ] && . ~/.infra/env
export PATH="$HOME/.local/bin:$PATH"
# Pods run as root; Claude Code refuses --dangerously-skip-permissions as root outside a declared sandbox.
# The pod IS the sandbox (disposable container, push-only deploy key, protected main branch).
[ "$(id -u)" = 0 ] && export IS_SANDBOX=1

CLAUDE_BIN="${CLAUDE_BIN:-claude}"
CLAUDE_MODEL="${CLAUDE_MODEL:-sonnet}"
DEFAULT_BRANCH="${DEFAULT_BRANCH:-main}"
MAX_FEATURES="${MAX_FEATURES:-5}"
MAX_HOURS="${MAX_HOURS:-8}"
MAX_TURNS="${MAX_TURNS:-200}"
WAIT_ON_LIMIT_MIN="${WAIT_ON_LIMIT_MIN:-60}"
MAX_LIMIT_WAITS="${MAX_LIMIT_WAITS:-6}"
MAX_CONSECUTIVE_FAILS="${MAX_CONSECUTIVE_FAILS:-2}"
MAX_TRIES_PER_FEATURE="${MAX_TRIES_PER_FEATURE:-3}"
STOP_POD_AT_END="${STOP_POD_AT_END:-1}"
PROTECTED_RE="${PROTECTED_RE:-^(infra/|\.claude/)}"   # project.env sets the full list

# Pod-local time (TZ in project.env). One branch per run, so a day run and a night run never share one.
STAMP="$(date +%Y%m%d-%H%M)"
BRANCH="${RUN_BRANCH:-${BRANCH_PREFIX:-agent/run}-${STAMP}}"
LOG_DIR="logs/agent"; mkdir -p "$LOG_DIR"
SUMMARY="$LOG_DIR/summary-${STAMP}.md"
DEADLINE=$(( $(date +%s) + MAX_HOURS * 3600 ))
CHECKS="infra/pod/loop_checks.py"

log()    { printf '[loop %s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
notify() { [ -n "${NTFY_TOPIC:-}" ] && curl -sS -m 10 -d "$1" "https://ntfy.sh/${NTFY_TOPIC}" >/dev/null 2>&1; return 0; }
feature_status() { python3 -c "import json,sys; print({f['id']: f['status'] for f in json.load(open('feature_list.json'))['features']}.get(sys.argv[1], ''))" "$1"; }

# Any exit before the wrap-up (preflight failure, crash) still tells you and stops the pod.
# A signal means you are attached (Ctrl-C) or the pod is already going down: exit without stopping it.
early_exit() {
  local rc=$?
  log "loop exited early (rc=$rc) — see $LOG_DIR/loop.log"
  notify "⚠ ${PROJECT_NAME:-agent}: agent loop exited early (rc=$rc). Log: $ROOT/$LOG_DIR/loop.log"
  [ "$STOP_POD_AT_END" = 1 ] && "$ROOT/infra/pod/stop_pod.sh" "loop exited early (rc=$rc)"
}
trap early_exit EXIT
trap 'trap - EXIT; log "signal: exiting, pod left running"; exit 130' INT HUP TERM

prompt_for() {  # prompt_for <id> <name> <human 0|1>
  local human_rule=""
  [ "$3" = 1 ] && human_rule="This feature requires human sign-off, which nobody can give during this run. Do all other work and verification, record evidence, then run: python3 scripts/harness.py block $1 \"awaiting human sign-off: <what the human must review, with file paths>\""
  cat <<EOF
You are running UNATTENDED on a GPU pod. No human will answer questions during this run.

Work on exactly one feature: $1 — $2. Follow CLAUDE.md strictly.
1. Read progress.md (Current State) and run: python3 scripts/harness.py show $1
2. If $1 is not in_progress, run: python3 scripts/harness.py start $1
   If it already is in_progress, continue from its notes and the last session entry; check git status first.
3. Implement it within scope. If the SPEC is ambiguous, choose the most conservative reading and write the
   assumption into the feature's notes and progress.md (you cannot ask).
4. Verify it by following .claude/skills/verify-feature/SKILL.md. Never weaken tests, tolerances or verification steps.
   ${human_rule}
5. If the same check fails 3 times, or you need something you don't have (secret, data, decision), run:
   python3 scripts/harness.py block $1 "<reason and what is needed>"
6. Finish by following .claude/skills/end-session/SKILL.md: progress.md updated, feature state correct, committed
   on the current branch. Do NOT push, do NOT switch branches, do NOT start another feature — the runner does that.
Never change paths matching ${PROTECTED_RE}, feature definitions in feature_list.json (only harness.py may change
status, evidence and notes), or sign-offs: the runner checks every session and ends the run if you do.
EOF
}

# ---- preflight ------------------------------------------------------------------------------
command -v "$CLAUDE_BIN" >/dev/null || { log "claude CLI not found"; exit 1; }
[ -f feature_list.json ] || { log "feature_list.json not found — this loop needs the harness"; exit 1; }
if [ -n "$(git status --porcelain)" ]; then
  log "working tree is dirty — commit or stash before starting the loop"; git status --short; exit 1
fi
git fetch -q origin 2>/dev/null || log "WARN: git fetch failed"
MAIN_START="$(git rev-parse -q --verify "origin/$DEFAULT_BRANCH")"
if git show-ref --verify --quiet "refs/heads/$BRANCH"; then
  git checkout -q "$BRANCH"
elif git show-ref --verify --quiet "refs/remotes/origin/$BRANCH"; then
  git checkout -q -b "$BRANCH" "origin/$BRANCH"
else
  git checkout -q -b "$BRANCH" "origin/$DEFAULT_BRANCH" 2>/dev/null || git checkout -q -b "$BRANCH"
fi
START_HEAD="$(git rev-parse HEAD)"
log "branch $BRANCH, model $CLAUDE_MODEL, max $MAX_FEATURES features / ${MAX_HOURS}h"

declare -A TRIES=()
DONE=(); BLOCKED=(); NOTES=()
fails=0; limit_waits=0; attempts=0; skip=""; reason=""

# ---- loop ------------------------------------------------------------------------------------
while :; do
  now="$(date +%s)"
  [ "$now" -ge "$DEADLINE" ] && { reason="time budget (${MAX_HOURS}h) used"; break; }
  [ "$attempts" -ge "$MAX_FEATURES" ] && { reason="MAX_FEATURES=$MAX_FEATURES reached"; break; }

  pick="$(python3 "$CHECKS" pick "$skip")"
  [ -n "$pick" ] || { reason="no workable feature left (all done, blocked, or waiting on dependencies)"; break; }
  IFS=$'\t' read -r fid fstatus fhuman fname <<<"$pick"

  TRIES[$fid]=$(( ${TRIES[$fid]:-0} + 1 ))
  if [ "${TRIES[$fid]}" -gt "$MAX_TRIES_PER_FEATURE" ]; then
    NOTES+=("$fid skipped after $MAX_TRIES_PER_FEATURE sessions without finishing")
    skip="${skip:+$skip,}$fid"; continue
  fi

  head_before="$(git rev-parse HEAD)"
  logf="$LOG_DIR/$(date +%m%d-%H%M)-${fid}.log"
  budget=$(( DEADLINE - now )); [ "$budget" -gt 14400 ] && budget=14400
  log "▶ $fid ($fstatus) $fname — session log $logf"

  timeout "$budget" "$CLAUDE_BIN" -p "$(prompt_for "$fid" "$fname" "$fhuman")" --output-format json \
    --model "$CLAUDE_MODEL" --max-turns "$MAX_TURNS" --dangerously-skip-permissions >"$logf" 2>&1
  rc=$?

  # usage limit → wait for the reset and retry the same feature (does not count as an attempt)
  wait_s="$(python3 "$CHECKS" limit "$logf" "$WAIT_ON_LIMIT_MIN")"
  if [ -n "$wait_s" ]; then
    TRIES[$fid]=$(( TRIES[$fid] - 1 ))
    [ "$wait_s" = weekly ] && { reason="weekly usage limit hit"; break; }
    limit_waits=$(( limit_waits + 1 ))
    [ "$limit_waits" -gt "$MAX_LIMIT_WAITS" ] && { reason="usage limit hit $MAX_LIMIT_WAITS times"; break; }
    [ $(( $(date +%s) + wait_s )) -ge "$DEADLINE" ] && { reason="usage limit resets after the deadline"; break; }
    log "⏸ usage limit (wait $limit_waits/$MAX_LIMIT_WAITS) — sleeping $(( wait_s / 60 )) min"
    notify "⏸ ${PROJECT_NAME:-agent}: usage limit on $fid, sleeping $(( wait_s / 60 )) min"
    sleep "$wait_s"
    continue
  fi
  attempts=$(( attempts + 1 ))
  [ "$rc" -eq 124 ] && NOTES+=("$fid: session hit the time budget")

  # never lose work: commit whatever the session left behind, except files over 5 MB (renders,
  # weights), which stay on the pod: excluded locally so they are never pushed.
  while IFS= read -r -d '' f; do
    if [ "$(stat -c %s "$f")" -gt $(( 5 * 1024 * 1024 )) ]; then
      printf '/%s\n' "$f" >>.git/info/exclude; NOTES+=("$fid: left $f on the pod (over 5 MB, not committed)")
    fi
  done < <(git ls-files -oz --exclude-standard)
  if [ -n "$(git status --porcelain)" ]; then
    git add -A && git commit -qm "$fid: wip (auto-commit by agent_loop — session ended with uncommitted changes)" \
      && NOTES+=("$fid: runner auto-committed leftovers")
  fi

  # nobody approved anything during this run: protected files, feature definitions and sign-offs must be untouched
  review="$(python3 "$CHECKS" review "$head_before" "$PROTECTED_RE")"; review_rc=$?
  while IFS= read -r line; do [ -n "$line" ] && NOTES+=("$fid: $line"); done <<<"$review"
  if [ "$review_rc" -ne 0 ]; then
    reason="⚠ $fid changed what an unattended session must not (see Runner notes; review check rc=$review_rc)"
    break
  fi

  vlog="$LOG_DIR/$(date +%m%d-%H%M)-${fid}-verify.log"
  scripts/verify.sh quick >"$vlog" 2>&1; vrc=$?
  st="$(feature_status "$fid")"
  head_after="$(git rev-parse HEAD)"

  case "$st" in
    passing) DONE+=("$fid $fname"); fails=0; log "✔ $fid passing" ;;
    blocked) BLOCKED+=("$fid $fname"); fails=0; log "■ $fid blocked" ;;
    *)
      if [ "$head_after" != "$head_before" ] && [ "$vrc" -eq 0 ]; then
        fails=0; log "… $fid still $st, progress committed"
      else
        fails=$(( fails + 1 )); log "✗ $fid: no usable progress (rc=$rc, verify=$vrc)"
      fi ;;
  esac
  [ "$vrc" -ne 0 ] && { NOTES+=("verify quick RED after $fid — see $vlog"); fails=$(( fails + 1 )); }

  git push -q -u origin "$BRANCH" 2>>"$LOG_DIR/push.log" || NOTES+=("push failed after $fid — see $LOG_DIR/push.log")
  [ "$fails" -ge "$MAX_CONSECUTIVE_FAILS" ] && { reason="$fails consecutive sessions without progress"; break; }
done

# ---- wrap up ---------------------------------------------------------------------------------
trap - EXIT
commits="$(git log --oneline "$START_HEAD"..HEAD | wc -l | tr -d ' ')"
if [ "$commits" -gt 0 ]; then
  git push -q -u origin "$BRANCH" 2>>"$LOG_DIR/push.log" || NOTES+=("final push failed — see $LOG_DIR/push.log")
fi
# main may be unprotected (private repo on GitHub Free): the deploy key could push to it, so flag any move during the run.
git fetch -q origin 2>/dev/null || NOTES+=("final fetch failed — could not check $DEFAULT_BRANCH")
main_now="$(git rev-parse -q --verify "origin/$DEFAULT_BRANCH")"
if [ "$main_now" != "$MAIN_START" ]; then
  NOTES+=("⚠ $DEFAULT_BRANCH on GitHub moved during this run (${MAIN_START:0:7} → ${main_now:0:7}): check \`git log origin/$DEFAULT_BRANCH\`")
fi
{
  echo "# Agent run $STAMP — $BRANCH"
  echo
  echo "- Stopped because: **${reason}**"
  echo "- Sessions: $attempts · usage-limit waits: $limit_waits · commits: $commits"
  echo
  echo "## Passing"; for x in "${DONE[@]:-}"; do [ -n "$x" ] && echo "- $x"; done
  echo; echo "## Blocked (need you)"; for x in "${BLOCKED[@]:-}"; do [ -n "$x" ] && echo "- $x"; done
  echo; echo "## Runner notes"; for x in "${NOTES[@]:-}"; do [ -n "$x" ] && echo "- $x"; done
  echo; echo "## Commits"; git log --oneline "$START_HEAD"..HEAD | sed 's/^/- /'
  if [ "$commits" -gt 0 ]; then
    echo; echo "## Open the PR (on your laptop)"
    # ponytail: --body, not --fill: --fill needs the head branch checked out locally
    echo "\`git fetch -q && gh pr create --draft --base $DEFAULT_BRANCH --head $BRANCH --title \"Agent run $STAMP\" --body \"\$(git log --reverse --format='- %s' origin/$DEFAULT_BRANCH..origin/$BRANCH)\"\`"
  fi
  echo; echo "Logs on the pod: \`$ROOT/$LOG_DIR\`. Review checklist: evidence in feature_list.json, progress.md session entries, test diffs."
} >"$SUMMARY"
log "summary: $SUMMARY"; cat "$SUMMARY"

# The whole summary goes to your phone: the pod has no GitHub API access to put it in a PR.
if [ -n "${NTFY_TOPIC:-}" ]; then
  curl -sS -m 20 -H "Title: ${PROJECT_NAME:-agent}: agent run finished" -H "Markdown: yes" \
    --data-binary @"$SUMMARY" "https://ntfy.sh/${NTFY_TOPIC}" >/dev/null 2>&1 || true
fi
if [ "$STOP_POD_AT_END" = 1 ]; then "$ROOT/infra/pod/stop_pod.sh" "loop finished: $reason"; fi
