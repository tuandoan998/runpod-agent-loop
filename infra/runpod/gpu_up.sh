#!/usr/bin/env bash
# Laptop: get a GPU pod, wire up SSH, prepare the repo on it.
#
#   infra/runpod/gpu_up.sh            # pod + ssh config + bootstrap (daytime: then `ssh <alias>`)
#   infra/runpod/gpu_up.sh --loop     # same, then start the unattended agent loop in tmux (day or night; --night = --loop)
#   infra/runpod/gpu_up.sh --loop --rc  # also Remote Control: ask about the run from the Claude app (Code tab)
#   infra/runpod/gpu_up.sh --no-bootstrap
#
# Tries every GPU in GPU_CANDIDATES on every cloud in CLOUD_ORDER until a pod is running
# with a public SSH port. Candidates that never get a public port are terminated.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOOP=0; BOOTSTRAP=1; RC=0
for arg in "$@"; do
  case "$arg" in
    --loop|--night) LOOP=1 ;;
    --rc) RC=1 ;;
    --no-bootstrap) BOOTSTRAP=0 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "unknown option $arg" ;;
  esac
done

load_config
need ssh "OpenSSH client"
[ -f "${SSH_KEY}.pub" ] || die "SSH key ${SSH_KEY}.pub not found (and add it in RunPod → Settings → SSH Public Keys)"
if [ -f "$STATE_FILE" ]; then
  # shellcheck disable=SC1090
  . "$STATE_FILE"
  die "a pod is already recorded ($POD_ID). Run gpu_down.sh first, or delete infra/.state/pod.env if it is gone."
fi

gql "query { myself { id } }" >/dev/null || die "RunPod API check failed (message above); nothing was deployed"

POD_ID=""; GPU=""; CLOUD=""; IP=""; PORT=""
# Once a pod exists it bills until stopped, so any failure from here on must say so loudly.
trap 'rc=$?; if [ "$rc" -ne 0 ] && [ -n "$POD_ID" ]; then
  log "pod $POD_ID is still running and billing. Check it, or: infra/runpod/gpu_down.sh --terminate (add --force if SSH never worked)"
  notify "⚠ ${PROJECT_NAME}: gpu_up failed; pod $POD_ID is still running"; fi' EXIT

deploy() {  # deploy <cloud> <gpu> → prints pod id, or nothing
  local cloud="$1" gpu="$2" extra="" resp err
  [ -n "${NETWORK_VOLUME_ID:-}" ] && [ "$cloud" = SECURE ] && extra="networkVolumeId: $(q "$NETWORK_VOLUME_ID"),"
  [ -z "$extra" ] && extra="volumeInGb: ${VOLUME_GB}, volumeMountPath: \"/workspace\","
  # supportPublicIp + startSsh: without them Community pods often get no public SSH port (RunPod's SDK sets both).
  resp="$(gql "mutation { podFindAndDeployOnDemand(input: {
      cloudType: ${cloud}, gpuCount: 1, gpuTypeId: $(q "$gpu"),
      name: $(q "${PROJECT_NAME}-$(date +%m%d-%H%M)"), imageName: $(q "$IMAGE"),
      containerDiskInGb: ${CONTAINER_DISK_GB}, ${extra}
      supportPublicIp: true, startSsh: true,
      ports: \"22/tcp\", dockerArgs: \"\"
    }) { id machineId } }")" || return 0
  err="$(gql_errors "$resp")"
  if [ -n "$err" ]; then log "  ✗ $cloud / $gpu: $err"; return 0; fi
  jq -r '.data.podFindAndDeployOnDemand.id // empty' <<<"$resp"
}

IFS=',' read -r -a GPUS <<<"$GPU_CANDIDATES"
for cloud in $CLOUD_ORDER; do
  for gpu in "${GPUS[@]}"; do
    gpu="$(echo "$gpu" | xargs)"
    log "trying $cloud / $gpu"
    id="$(deploy "$cloud" "$gpu")"
    [ -n "$id" ] || continue
    log "  pod $id created — waiting for a public SSH port (≤ ${BOOT_TIMEOUT_SEC}s)"
    POD_ID="$id"; GPU="$gpu"; CLOUD="$cloud"
    save_state "POD_ID=$POD_ID" "GPU=\"$GPU\"" "CLOUD=$CLOUD"   # so gpu_down.sh works even if we fail below
    ipport="$(wait_for_ssh_port "$id")"
    if [ -n "$ipport" ]; then
      read -r IP PORT <<<"$ipport"; break 2
    fi
    log "  no public SSH port in time — terminating $id"
    gql "mutation { podTerminate(input: {podId: $(q "$id")}) }" >/dev/null || true
    rm -f "$STATE_FILE"; POD_ID=""
  done
done
[ -n "$POD_ID" ] || { notify "gpu_up: no GPU available"; die "no candidate GPU could be deployed — try later or widen GPU_CANDIDATES/CLOUD_ORDER"; }

save_state "POD_ID=$POD_ID" "GPU=\"$GPU\"" "CLOUD=$CLOUD" "IP=$IP" "PORT=$PORT"
write_ssh_config "$IP" "$PORT"
log "pod $POD_ID ($GPU, $CLOUD) at $IP:$PORT → ssh ${SSH_ALIAS}"
wait_for_sshd
if [ "$BOOTSTRAP" = 1 ]; then setup_pod; fi

if [ "$LOOP" = 1 ]; then
  ssh "$SSH_ALIAS" "source ~/.infra/env && cd \"\$REPO_DIR\" && mkdir -p logs/agent && \
    tmux new-session -d -s agent 'infra/pod/agent_loop.sh 2>&1 | tee -a logs/agent/loop.log'"
  # Preflight takes seconds; a session that is gone by then died at once (and stopped the pod, if it could).
  sleep 15
  ssh "$SSH_ALIAS" "source ~/.infra/env && tmux has-session -t agent 2>/dev/null \
    || { tail -n 20 \"\$REPO_DIR/logs/agent/loop.log\" 2>/dev/null; exit 1; }" \
    || die "the agent loop exited at once (log above, if the pod was still reachable)"
  log "agent loop started. Watch: ssh ${SSH_ALIAS} -t tmux attach -t agent"
  notify "🤖 ${PROJECT_NAME}: agent loop started on $GPU ($CLOUD)"
else
  log "ready: ssh ${SSH_ALIAS}  (or VS Code → Remote-SSH → ${SSH_ALIAS}). Stop it with infra/runpod/gpu_down.sh"
fi

if [ "$RC" = 1 ]; then
  # Remote Control: a plan-mode (read-only) Claude session on the pod, opened from the Claude app → Code or
  # claude.ai/code. It can't attach to the loop's `claude -p` sessions; it reads logs/agent, git and the tree.
  # It needs a claude.ai login: CLAUDE_CODE_OAUTH_TOKEN (setup-token) can't open Remote Control, so it is unset.
  # ponytail: one interactive login per pod (a stop wipes ~/.claude); keep it on /workspace if that gets old.
  rc_cmd="env -u CLAUDE_CODE_OAUTH_TOKEN \$HOME/.local/bin/claude remote-control --name ${PROJECT_NAME}-$(date +%m%d-%H%M) --spawn session --permission-mode plan || sleep 600"
  log "Remote Control: log in to claude.ai if asked, answer its prompts (trust, enable), then detach with Ctrl-b d"
  ssh -t "$SSH_ALIAS" "source ~/.infra/env && cd \"\$REPO_DIR\" && \
    { ls ~/.claude/.credentials* >/dev/null 2>&1 || env -u CLAUDE_CODE_OAUTH_TOKEN ~/.local/bin/claude auth login; } && \
    { tmux has-session -t rc 2>/dev/null || tmux new-session -d -s rc $(printf %q "$rc_cmd"); } && \
    tmux attach -t rc" \
    || log "WARN: Remote Control did not start (the agent loop is not affected)"
  log "Remote Control: Claude app → Code → ${PROJECT_NAME}-…  (reattach: ssh ${SSH_ALIAS} -t tmux attach -t rc)"
fi
