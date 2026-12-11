#!/usr/bin/env bash
# Laptop: protect the default branch so tokens (including the agent's) can't push to it directly.
# Changes land only through pull requests, which you merge in the GitHub UI.
#
#   infra/github/protect_branch.sh <owner>/<repo> [branch]
#
# Needs `gh auth login` as the repo owner. Private repos need GitHub Pro/Team for branch protection;
# on GitHub Free with a private repo this fails, and the pod's pre-push hook is the only guard.
set -euo pipefail
repo="${1:?usage: protect_branch.sh <owner>/<repo> [branch]}"
branch="${2:-main}"
command -v gh >/dev/null || { echo "install GitHub CLI: https://cli.github.com" >&2; exit 1; }

gh api -X PUT "repos/${repo}/branches/${branch}/protection" \
  -H "Accept: application/vnd.github+json" --input - <<'EOF'
{
  "required_status_checks": null,
  "enforce_admins": true,
  "required_pull_request_reviews": { "required_approving_review_count": 0 },
  "restrictions": null,
  "allow_force_pushes": false,
  "allow_deletions": false
}
EOF
echo "protected ${repo}@${branch}: PR required (also for admins), no force-push, no deletion"
