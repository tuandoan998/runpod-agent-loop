#!/usr/bin/env bash
# Laptop: show the recorded pod (status, cost, SSH endpoint).
#
#   infra/runpod/gpu_status.sh                 # status of the recorded pod
#   infra/runpod/gpu_status.sh --refresh-ssh   # re-read IP/port (after a restart) and rewrite the SSH alias
#   infra/runpod/gpu_status.sh --start         # resume a stopped pod, rewrite the SSH alias, set it up again
#   infra/runpod/gpu_status.sh --all           # every pod on the account
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_config

if [ "${1:-}" = "--all" ]; then
  gql "query { myself { pods { id name desiredStatus costPerHr } } }" \
    | jq -r '.data.myself.pods[] | "\(.id)\t\(.desiredStatus)\t$\(.costPerHr)/h\t\(.name)"'
  exit 0
fi

load_state
if [ "${1:-}" = "--start" ]; then   # resume a stopped pod (Community hosts may no longer have the GPU free)
  r="$(gql "mutation { podResume(input: {podId: $(q "$POD_ID"), gpuCount: 1}) { id desiredStatus } }")"
  err="$(gql_errors "$r")"; [ -z "$err" ] || die "resume failed: $err
  It can't be reached to check for unpushed work, so: gpu_down.sh --terminate --force (deletes its /workspace), then gpu_up.sh"
  log "resuming $POD_ID — waiting for its SSH port (≤ ${BOOT_TIMEOUT_SEC}s)"
  ipport="$(wait_for_ssh_port "$POD_ID")"
  [ -n "$ipport" ] || die "no public SSH port after ${BOOT_TIMEOUT_SEC}s — check the pod in the console"
  read -r IP PORT <<<"$ipport"
  save_state "POD_ID=$POD_ID" "GPU=\"$GPU\"" "CLOUD=$CLOUD" "IP=$IP" "PORT=$PORT"
  write_ssh_config "$IP" "$PORT"
  wait_for_sshd
  setup_pod   # the stop wiped tools, ~/.infra (env, keys) and the watchdog; /workspace survived
  log "ready: ssh ${SSH_ALIAS}. Stop it with infra/runpod/gpu_down.sh"
  exit 0
fi
resp="$(pod_query "$POD_ID")"
err="$(gql_errors "$resp")"; [ -z "$err" ] || die "RunPod API: $err"
jq -r '.data.pod | "pod \(.id)  \(.desiredStatus)  $\(.costPerHr)/h  uptime \(.runtime.uptimeInSeconds // 0)s"' <<<"$resp"
ipport="$(jq -r '.data.pod.runtime.ports[]? | select(.privatePort == 22 and .isIpPublic == true)
                 | "\(.ip) \(.publicPort)"' <<<"$resp" | head -1)"
echo "ssh endpoint: ${ipport:-none (pod not running?)}"

if [ "${1:-}" = "--refresh-ssh" ]; then
  [ -n "$ipport" ] || die "no public SSH port right now"
  read -r IP PORT <<<"$ipport"
  save_state "POD_ID=$POD_ID" "GPU=\"$GPU\"" "CLOUD=$CLOUD" "IP=$IP" "PORT=$PORT"
  write_ssh_config "$IP" "$PORT"
  log "ssh ${SSH_ALIAS} → $IP:$PORT"
fi
