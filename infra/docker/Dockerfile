# Optional prebuilt pod image: cuts pod setup from minutes to seconds.
# Build on your laptop and push to a registry, then set IMAGE in infra/project.env:
#   docker build -t ghcr.io/<you>/agent-gpu:cu128 -f infra/docker/Dockerfile .
#   docker push ghcr.io/<you>/agent-gpu:cu128
# Keeps RunPod's base image so its SSH/Jupyter start script still works.
FROM runpod/pytorch:1.0.2-cu1281-torch280-ubuntu2404

ENV DEBIAN_FRONTEND=noninteractive PATH=/root/.local/bin:$PATH

RUN apt-get update -qq && apt-get install -y -qq git jq tmux curl ca-certificates gnupg \
 && curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
 && apt-get install -y -qq nodejs \
 && npm install -g pnpm \
 && rm -rf /var/lib/apt/lists/*

RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
 && curl -fsSL https://claude.ai/install.sh | bash
