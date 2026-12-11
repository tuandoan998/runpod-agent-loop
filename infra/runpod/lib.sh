#!/usr/bin/env bash
# Shared helpers for the laptop-side RunPod scripts. Source it; don't run it.
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$INFRA_DIR/.." && pwd)"; export REPO_ROOT
STATE_DIR="$INFRA_DIR/.state"
STATE_FILE="$STATE_DIR/pod.env"

die()  { echo "ERROR: $*" >&2; exit 1; }
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required — $2"; }

load_config() {
  local cfg="$INFRA_DIR/project.env"
  [ -f "$cfg" ] || die "missing infra/project.env — copy infra/project.env.example and edit it"
  set -a; # shellcheck disable=SC1090
  . "$cfg"
  local secrets="${INFRA_SECRETS_FILE:-$HOME/.config/infra/secrets.env}"
  # shellcheck disable=SC1090
  [ -f "$secrets" ] && . "$secrets"
  set +a
  SSH_KEY="${SSH_KEY/#\~/$HOME}"
  DEPLOY_KEY="${DEPLOY_KEY:-}"; DEPLOY_KEY="${DEPLOY_KEY/#\~/$HOME}"
}

# gql <graphql query string> → prints the JSON response; fails with a message on transport or non-JSON replies.
gql() {
  need curl "https://curl.se"; need jq "https://jqlang.org"
  [ -n "${RUNPOD_API_KEY:-}" ] || die "RUNPOD_API_KEY is not set (put it in ~/.config/infra/secrets.env)"
  local resp code
  # The key goes in on stdin (-H @-), not in argv or the URL, so it never shows up in `ps`.
  resp="$(printf 'Authorization: Bearer %s\n' "$RUNPOD_API_KEY" \
    | curl -sS -w '\n%{http_code}' -H @- -H 'Content-Type: application/json' \
        -d "$(jq -n --arg q "$1" '{query: $q}')" "${RUNPOD_GRAPHQL_URL:-https://api.runpod.io/graphql}")" || return 1
  code="${resp##*$'\n'}"; resp="${resp%$'\n'*}"
  case "$code" in 401|403)
    echo "RunPod API: HTTP $code, RUNPOD_API_KEY was rejected. Make a new key with Read/Write (\"All\") permission in RunPod → Settings → API Keys and put it in secrets.env" >&2
    return 1 ;;
  esac
  # A 401-style body like {"error":{}} is valid JSON too, so require a GraphQL reply.
  jq -e 'has("data") or has("errors")' >/dev/null 2>&1 <<<"$resp" \
    || { echo "RunPod API: HTTP $code, unexpected reply: ${resp:0:200}" >&2; return 1; }
  printf '%s\n' "$resp"
}

# gql_errors <json> → prints error messages (empty when none)
gql_errors() { jq -r '[.errors[]?.message] | join("; ")' <<<"$1"; }

# q <string> → GraphQL/JSON string literal with quotes escaped
q() { jq -Rn --arg s "$1" '$s'; }

save_state() { mkdir -p "$STATE_DIR"; printf '%s\n' "$@" >"$STATE_FILE"; }
load_state() {
  [ -f "$STATE_FILE" ] || die "no pod recorded in infra/.state/pod.env — run gpu_up.sh first"
  # shellcheck disable=SC1090
  . "$STATE_FILE"
}

pod_query() {  # pod_query <pod_id> → JSON
  gql "query { pod(input: {podId: $(q "$1")}) { id name desiredStatus costPerHr
        runtime { uptimeInSeconds ports { ip isIpPublic privatePort publicPort type } } } }"
}

wait_for_ssh_port() {  # wait_for_ssh_port <pod_id> → prints "ip port", or nothing on timeout
  local pod="$1" deadline=$(( $(date +%s) + BOOT_TIMEOUT_SEC )) resp line
  while [ "$(date +%s)" -lt "$deadline" ]; do
    resp="$(pod_query "$pod")" || true
    line="$(jq -r '.data.pod.runtime.ports[]? | select(.privatePort == 22 and .isIpPublic == true)
                   | "\(.ip) \(.publicPort)"' <<<"$resp" 2>/dev/null | head -1)"
    [ -n "$line" ] && { echo "$line"; return 0; }
    sleep "${POLL_SEC:-10}"
  done
}

wait_for_sshd() {
  log "waiting for sshd"
  for _ in $(seq 1 30); do ssh -o ConnectTimeout=5 "$SSH_ALIAS" true 2>/dev/null && return 0; sleep 5; done
  ssh -o ConnectTimeout=5 "$SSH_ALIAS" true || die "sshd not reachable via ${SSH_ALIAS} — check the pod in the console"
}

ssh_config_file()  { echo "$HOME/.ssh/config.d/runpod-${SSH_ALIAS}"; }
known_hosts_file() { echo "$HOME/.ssh/known_hosts.d/runpod-${SSH_ALIAS}"; }

ensure_ssh_include() {
  mkdir -p "$HOME/.ssh/config.d"; chmod 700 "$HOME/.ssh"
  local cfg="$HOME/.ssh/config"
  touch "$cfg"
  if ! grep -qE '^[[:space:]]*Include[[:space:]]+(~/.ssh/)?config\.d/\*' "$cfg"; then
    local backup; backup="$cfg.bak.$(date +%s)"
    cp "$cfg" "$backup"
    # Include must come before any Host block, so prepend it.
    { echo "Include config.d/*"; echo; cat "$backup"; } >"$cfg"
    chmod 600 "$cfg"
    log "added 'Include config.d/*' to ~/.ssh/config (backup: $backup)"
  fi
}

write_ssh_config() {  # write_ssh_config <ip> <port>
  ensure_ssh_include
  # A new pod, or a resumed one (new container), has a new host key: forget the old one, accept the
  # first key seen, then pin it. A recycled IP:port that now belongs to someone else's pod is refused.
  mkdir -p "$(dirname "$(known_hosts_file)")"; rm -f "$(known_hosts_file)"
  cat >"$(ssh_config_file)" <<EOF
# Written by infra/runpod/lib.sh — pod ${POD_ID:-?} (${GPU:-?}, ${CLOUD:-?})
Host ${SSH_ALIAS}
  HostName $1
  Port $2
  User root
  IdentityFile ${SSH_KEY}
  IdentitiesOnly yes
  ServerAliveInterval 30
  StrictHostKeyChecking accept-new
  UserKnownHostsFile $(known_hosts_file)
  LogLevel ERROR
EOF
  chmod 600 "$(ssh_config_file)"
}

# setup_pod: send config, secrets, the deploy key and the stop script to the pod, then run bootstrap.sh there.
# Needed after every resume too: a stop wipes the container disk (everything outside /workspace).
setup_pod() {
  log "sending config + secrets to the pod (~/.infra, mode 600)"
  {
    for k in PROJECT_NAME REPO_URL REPO_DIR DEFAULT_BRANCH BRANCH_PREFIX GIT_USER_NAME GIT_USER_EMAIL \
             WATCHDOG_HOURS CLAUDE_MODEL MAX_FEATURES MAX_HOURS MAX_TURNS WAIT_ON_LIMIT_MIN MAX_LIMIT_WAITS \
             MAX_CONSECUTIVE_FAILS STOP_POD_AT_END PROTECTED_RE NTFY_TOPIC CLAUDE_CODE_OAUTH_TOKEN \
             HF_TOKEN HF_HOME HF_HUB_DISABLE_XET TZ; do
      printf 'export %s=%q\n' "$k" "${!k:-}"
    done
    printf 'export RUNPOD_POD_ID=%q\n' "$POD_ID"
  } | ssh "$SSH_ALIAS" 'umask 077 && mkdir -p ~/.infra && cat >~/.infra/env'
  ssh "$SSH_ALIAS" 'umask 077 && cat >~/.infra/stop_pod.sh' <"$INFRA_DIR/pod/stop_pod.sh"
  if [ -f "$DEPLOY_KEY" ]; then
    ssh "$SSH_ALIAS" 'umask 077 && cat >~/.infra/deploy_key' <"$DEPLOY_KEY"
  else
    log "WARN: no deploy key at '${DEPLOY_KEY}' — the pod can't clone a private repo or push (README → One-time setup)"
  fi
  log "bootstrapping (watchdog, tools, deploy key, clone, ./init.sh)"
  ssh "$SSH_ALIAS" 'bash -s' <"$INFRA_DIR/pod/bootstrap.sh"
}

notify() {  # notify <message>
  [ -n "${NTFY_TOPIC:-}" ] || return 0
  curl -sS -m 10 -d "$1" "https://ntfy.sh/${NTFY_TOPIC}" >/dev/null || true
}
