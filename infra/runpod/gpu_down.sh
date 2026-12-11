#!/usr/bin/env bash
# Laptop: stop (default) or terminate the recorded pod and remove its SSH alias.
#
#   infra/runpod/gpu_down.sh               # stop: GPU released, /workspace volume kept (small storage fee)
#   infra/runpod/gpu_down.sh --terminate   # delete the pod and its volume (network volumes survive)
#
# It refuses if the repo on the pod has uncommitted changes, unpushed commits or stashes, and refuses
# --terminate when it can't reach the pod to check. --force skips both checks.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MODE=stop; FORCE=0
for arg in "$@"; do
  case "$arg" in
    --terminate) MODE=terminate ;;
    --force) FORCE=1 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) die "unknown option $arg" ;;
  esac
done

load_config
load_state

if [ "$FORCE" = 0 ]; then
  if ssh -o ConnectTimeout=5 "$SSH_ALIAS" true 2>/dev/null; then
    # Uncommitted changes, commits on any branch no remote has (upstream or not), and stashes.
    dirty="$(ssh "$SSH_ALIAS" "[ -d '${REPO_DIR}/.git' ] || exit 0; cd '${REPO_DIR}' && \
      { git status --porcelain; git log --oneline --branches --not --remotes; git stash list; } | head -10" \
      || echo "(could not inspect ${REPO_DIR} on the pod)")"
    if [ -n "$dirty" ]; then
      echo "The repo on the pod has uncommitted or unpushed work:"; echo "$dirty"
      echo "Push it first (ssh ${SSH_ALIAS}), or re-run with --force."
      exit 1
    fi
  elif [ "$MODE" = terminate ]; then
    die "can't reach the pod to check for unpushed work, and --terminate deletes its volume. \
Resume it (gpu_status.sh --start) and retry. If it can't resume (no free GPU on its machine), add --force."
  fi
fi

if [ "$MODE" = terminate ]; then
  resp="$(gql "mutation { podTerminate(input: {podId: $(q "$POD_ID")}) }")"
else
  resp="$(gql "mutation { podStop(input: {podId: $(q "$POD_ID")}) { id desiredStatus } }")"
fi
err="$(gql_errors "$resp")"
[ -z "$err" ] || die "RunPod API: $err"

rm -f "$(ssh_config_file)" "$(known_hosts_file)"
if [ "$MODE" = terminate ]; then rm -f "$STATE_FILE"; fi
log "pod $POD_ID: $MODE done"
[ "$MODE" = stop ] && log "resume later with: infra/runpod/gpu_status.sh --start"
exit 0
