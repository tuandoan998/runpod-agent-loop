# runpod-agent-loop

Bash scripts that start, set up, use and stop a [RunPod](https://www.runpod.io) GPU pod from your laptop, with no clicking in the console. There is an optional unattended loop that runs Claude Code on the pod, one feature per session, then pushes a branch and stops the pod.

Walkthrough: [Auto start, use and stop RunPod GPU pods from the terminal](https://tuandoan998.github.io/posts/2026/12/runpod-automation/)

```
laptop                                   RunPod pod (disposable)
──────                                   ───────────────────────
gpu_up.sh [--loop] ─── GraphQL ──▶ try A5000 → 3090 → A4500 → L4 → 4090 (Secure, then Community)
   │  writes ~/.ssh/config.d/runpod-<alias> (host key pinned per pod)
   │  sends ~/.infra/{env, stop_pod.sh, deploy_key} (mode 600)
   └─ ssh: bootstrap.sh ──────────▶ watchdog · tools · deploy key · clone/fetch · pre-push guard · ./init.sh
                                     --loop: tmux "agent" → agent_loop.sh
                                        pick feature → claude -p → (usage limit? sleep to reset)
                                        → auto-commit → review → verify → push branch
                                        end: summary via ntfy → stop_pod.sh
gpu_down.sh  (stop or --terminate)    gpu_status.sh --start  (resume + set up again)
```

## Install

Copy `infra/` into the root of your project repo, so the scripts live at `<repo>/infra/`.

```bash
cp -r infra /path/to/your-repo/
cp /path/to/your-repo/infra/project.env.example /path/to/your-repo/infra/project.env
```

On the laptop you need `bash`, `curl` ≥ 7.55, `jq`, `ssh`, and `gh` (for the deploy key and branch protection).

## Layout

| Path | Runs on | Purpose |
|---|---|---|
| `infra/project.env.example` → `project.env` | laptop | Per-project settings (no secrets) |
| `infra/runpod/gpu_list.sh` | laptop | GPUs in stock now with price. No API key needed |
| `infra/runpod/gpu_up.sh` | laptop | Create a pod, trying each GPU type and cloud in turn, then write the SSH alias and run bootstrap. `--loop` starts the agent loop, `--rc` adds a Claude Remote Control session |
| `infra/runpod/gpu_status.sh` | laptop | Status and cost. `--start` resumes a stopped pod and sets it up again. `--refresh-ssh`, `--all` |
| `infra/runpod/gpu_down.sh` | laptop | Stop (default) or `--terminate`. Refuses if the pod has unpushed work |
| `infra/runpod/lib.sh` | laptop | Shared helpers: GraphQL, SSH config, pod setup, ntfy |
| `infra/pod/bootstrap.sh` | pod | Idempotent setup: watchdog, tools, deploy key, clone, pre-push guard, `./init.sh` |
| `infra/pod/stop_pod.sh` | pod | The pod stops itself with its own pod-scoped key |
| `infra/pod/agent_loop.sh` | pod | Unattended Claude Code loop, one branch per run |
| `infra/pod/loop_checks.py` | pod | Picks the next feature, detects usage limits, reviews each session. Run `self-test` to check it |
| `infra/github/protect_branch.sh` | laptop | Branch protection: changes reach `main` only through PRs |
| `infra/docker/Dockerfile` | build once | Optional prebuilt image so pods boot faster |

## One-time setup

1. **RunPod:** create an API key with Read/Write permission (Settings → API Keys). Add your SSH public key in Settings → SSH Public Keys. It must match `SSH_KEY` in `project.env`.
2. **Deploy key:** gives the pod write access to this one repo and nothing else.
   ```bash
   mkdir -p ~/.config/infra && chmod 700 ~/.config/infra
   ssh-keygen -t ed25519 -N '' -C 'GPU pod' -f ~/.config/infra/myproject-deploy
   gh repo deploy-key add ~/.config/infra/myproject-deploy.pub --repo <you>/<repo> --allow-write --title 'GPU pod'
   ```
3. **Claude token** (only for the loop): run `claude setup-token` on the laptop.
4. **Secrets**, never committed: `~/.config/infra/secrets.env`, mode 600.
   ```bash
   RUNPOD_API_KEY=...
   CLAUDE_CODE_OAUTH_TOKEN=...   # step 3
   HF_TOKEN=hf_...               # optional, for gated models
   ```
5. **Edit `infra/project.env`:** `REPO_URL` (SSH form), `DEPLOY_KEY`, `SSH_ALIAS`, git identity, `GPU_CANDIDATES`, limits.
6. **Protect `main`:** `infra/github/protect_branch.sh <you>/<repo>`. A private repo needs GitHub Pro or Team for this.
7. Commit and push `infra/`. The pod runs the scripts from its own clone.

## Daily use

```bash
infra/runpod/gpu_list.sh             # what's in stock (copy ids into GPU_CANDIDATES)
infra/runpod/gpu_up.sh               # 2–10 min
ssh myproject-gpu                    # or VS Code → Remote-SSH
infra/runpod/gpu_down.sh             # stop; /workspace is kept
infra/runpod/gpu_status.sh --start   # resume later and set up again
infra/runpod/gpu_down.sh --terminate # delete it
```

Unattended run:

```bash
git push                                     # the pod clones what is on GitHub
infra/runpod/gpu_up.sh --loop
ssh myproject-gpu -t tmux attach -t agent    # optional: watch it, detach with Ctrl-b d
```

## The agent loop needs a harness

`agent_loop.sh` expects these files in the repo: `feature_list.json`, `scripts/harness.py` (it imports `load` and `eligible`), `scripts/verify.sh`, `progress.md`, `CLAUDE.md`, and the skills `.claude/skills/verify-feature` and `end-session`. Set `PROTECTED_RE` to the paths an unattended session must not touch. `gpu_up.sh`, `gpu_down.sh` and `bootstrap.sh` work without the harness.

## Troubleshooting

- **`HTTP 401, RUNPOD_API_KEY was rejected`:** make a new key with Read/Write permission.
- **"no candidate GPU could be deployed":** run `gpu_list.sh` and add an in-stock id to `GPU_CANDIDATES`.
- **A stopped Community pod won't resume** ("This machine does not have the resources"): `gpu_down.sh --terminate --force`, then `gpu_up.sh`. Anything not pushed from its `/workspace` is lost.
- **"Host key verification failed"** after a restart: `gpu_status.sh --refresh-ssh`.
- **Not tested on a live pod yet:** `--rc` (Remote Control) and `NETWORK_VOLUME_ID`.

## License

MIT
