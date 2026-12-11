#!/usr/bin/env bash
# Pod: stop this pod (GPU billing ends, /workspace volume kept). setup_pod (runpod/lib.sh) copies it to
# ~/.infra/stop_pod.sh, where the watchdog runs it even if the repo never cloned.
# Uses the pod-scoped API key RunPod injects into the container. SSH and tmux shells may not
# inherit it, so it is read from PID 1's environment as a fallback.
#   stop_pod.sh [reason]
set -uo pipefail
reason="${1:-manual}"
for var in RUNPOD_POD_ID RUNPOD_API_KEY; do
  if [ -z "${!var:-}" ] && [ -r /proc/1/environ ]; then
    val="$(tr '\0' '\n' </proc/1/environ | sed -n "s/^${var}=//p" | head -1)"
    [ -n "$val" ] && export "$var=$val"
  fi
done
# shellcheck disable=SC1090
[ -z "${RUNPOD_POD_ID:-}" ] && [ -f ~/.infra/env ] && . ~/.infra/env
[ -n "${RUNPOD_POD_ID:-}" ] || { echo "stop_pod: RUNPOD_POD_ID unknown" >&2; exit 1; }

say() {
  echo "stop_pod: $1"
  [ -n "${NTFY_TOPIC:-}" ] && curl -sS -m 10 -d "$1" "https://ntfy.sh/${NTFY_TOPIC}" >/dev/null 2>&1
  return 0
}
say "⏹ pod ${RUNPOD_POD_ID} stopping (${reason})"

# runpodctl's syntax changed across versions: try the new form, the old one, then the API directly.
if runpodctl pod stop "$RUNPOD_POD_ID" 2>/dev/null || runpodctl stop pod "$RUNPOD_POD_ID" 2>/dev/null; then
  exit 0
fi
# The key goes in on stdin (-H @-), so it never shows up in `ps`.
if [ -n "${RUNPOD_API_KEY:-}" ] && printf 'Authorization: Bearer %s\n' "$RUNPOD_API_KEY" \
  | curl -sS -m 30 -H @- -H 'Content-Type: application/json' \
      -d "$(printf '{"query":"mutation { podStop(input: {podId: \\"%s\\"}) { id desiredStatus } }"}' "$RUNPOD_POD_ID")" \
      https://api.runpod.io/graphql | grep -q '"desiredStatus"'; then
  exit 0
fi
say "⚠ pod ${RUNPOD_POD_ID} could NOT stop itself (${reason}) — stop it in the RunPod console"
exit 1
