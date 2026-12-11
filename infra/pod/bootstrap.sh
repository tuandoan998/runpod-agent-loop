#!/usr/bin/env bash
# Pod: idempotent setup. setup_pod (runpod/lib.sh) writes ~/.infra/{env,stop_pod.sh,deploy_key}, then pipes
# this over SSH. Safe to re-run, and re-run after every resume: a stop wipes everything outside /workspace.
set -euo pipefail
# shellcheck disable=SC1090
[ -f ~/.infra/env ] && . ~/.infra/env
: "${REPO_URL:?REPO_URL missing in ~/.infra/env}" "${REPO_DIR:?REPO_DIR missing}"

log() { printf '[pod %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
export DEBIAN_FRONTEND=noninteractive

# 1. Watchdog first: a hard cap on pod lifetime, in place before anything below can fail. ------------
# It runs the copy in ~/.infra, so it works even if the clone fails.
if [ -n "${WATCHDOG_HOURS:-}" ] && [ -n "${RUNPOD_POD_ID:-}" ] && ! pgrep -f infra-watchdog >/dev/null; then
  if [ -f ~/.infra/stop_pod.sh ]; then
    # "infra-watchdog" becomes $0, so pgrep can find it and bootstrap never starts two.
    nohup bash -c "sleep $(( WATCHDOG_HOURS * 3600 )); bash \"\$HOME/.infra/stop_pod.sh\" watchdog" infra-watchdog \
      >/dev/null 2>&1 &
    log "watchdog: pod stops itself in ${WATCHDOG_HOURS}h"
  else
    log "WARN: ~/.infra/stop_pod.sh missing — no watchdog"
  fi
fi

# 2. Base tools ---------------------------------------------------------------------
missing=""
for p in git jq tmux curl; do have "$p" || missing="$missing $p"; done
if [ -n "$missing" ]; then log "apt install$missing"; apt-get update -qq && apt-get install -y -qq $missing >/dev/null; fi

if ! have uv; then log "installing uv"; curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null; fi
if ! have node; then
  log "installing Node.js 22"
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null && apt-get install -y -qq nodejs >/dev/null
fi
if ! have pnpm && have npm; then npm install -g pnpm >/dev/null 2>&1 || true; fi
if ! have claude; then log "installing Claude Code"; curl -fsSL https://claude.ai/install.sh | bash >/dev/null; fi
export PATH="$HOME/.local/bin:$PATH"

# Load the env in every future shell (ssh, tmux, VS Code terminal).
grep -q 'infra/env' ~/.bashrc 2>/dev/null || cat >>~/.bashrc <<'EOF'
[ -f ~/.infra/env ] && . ~/.infra/env
export PATH="$HOME/.local/bin:$PATH"
EOF

# 3. GitHub: a write deploy key for this one repo. It pushes branches; it has no API access, so it can't
#    open or merge a PR, and branch protection keeps it off main. ---------------------------------
if [ -f ~/.infra/deploy_key ]; then
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  # GitHub's host keys from its API (over HTTPS), so the first fetch isn't a blind trust-on-first-use.
  grep -q '^github.com ' ~/.ssh/known_hosts 2>/dev/null \
    || curl -fsSL https://api.github.com/meta | jq -r '.ssh_keys[] | "github.com " + .' >>~/.ssh/known_hosts
  git config --global core.sshCommand 'ssh -i ~/.infra/deploy_key -o IdentitiesOnly=yes'
  log "GitHub: deploy key"
else
  log "WARN: no ~/.infra/deploy_key — clone and push will fail for a private repo (infra/README.md → One-time setup)"
fi
git config --global user.name  "${GIT_USER_NAME:-Claude agent}"
git config --global user.email "${GIT_USER_EMAIL:-agent@example.com}"
git config --global pull.rebase true

# 4. Repo -------------------------------------------------------------------------------------
if [ -d "$REPO_DIR/.git" ]; then
  log "updating $REPO_DIR"
  git -C "$REPO_DIR" remote set-url origin "$REPO_URL"   # also moves an older https clone to the deploy key
  git -C "$REPO_DIR" fetch -q origin
else
  log "cloning $REPO_URL → $REPO_DIR"
  git clone -q "$REPO_URL" "$REPO_DIR"
fi
cd "$REPO_DIR"

# Client-side guard: refuse direct pushes to the default branch from this pod.
# (Server-side branch protection is the real guard — see infra/github/protect_branch.sh.)
cat >.git/hooks/pre-push <<EOF
#!/usr/bin/env bash
while read -r _ _ remote_ref _; do
  if [ "\$remote_ref" = "refs/heads/${DEFAULT_BRANCH:-main}" ]; then
    echo "pre-push: pushing to ${DEFAULT_BRANCH:-main} from the GPU pod is blocked — use a branch + PR" >&2
    exit 1
  fi
done
EOF
chmod +x .git/hooks/pre-push

# 5. Claude auth ---------------------------------------------------------------------------
if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
  log "Claude: using CLAUDE_CODE_OAUTH_TOKEN"
elif [ -d ~/.claude ] && ls ~/.claude/.credentials* >/dev/null 2>&1; then
  log "Claude: existing login found"
else
  log "WARN: Claude is not logged in. Either set CLAUDE_CODE_OAUTH_TOKEN (run 'claude setup-token' on your laptop),"
  log "      or: ssh in, run 'claude' once and complete the login."
fi

# 6. Project init (non-fatal: a red baseline is the agent's first task) --------------------------
if [ -x ./init.sh ]; then
  log "running ./init.sh"
  ./init.sh || log "WARN: ./init.sh failed — the baseline is red"
fi
log "bootstrap done: $(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>/dev/null || echo 'no GPU visible')"
