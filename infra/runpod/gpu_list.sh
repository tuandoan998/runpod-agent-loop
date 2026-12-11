#!/usr/bin/env bash
# Laptop: list the RunPod GPU types in stock right now, cheapest first. * = in GPU_CANDIDATES.
# The gpuTypes query is public, so this works without an API key (or with a broken one).
#
#   infra/runpod/gpu_list.sh         # in stock on Secure or Community cloud
#   infra/runpod/gpu_list.sh --all   # every GPU type
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ALL=false
case "${1:-}" in --all) ALL=true ;; "") ;; -h|--help) sed -n '2,6p' "$0"; exit 0 ;; *) die "unknown option $1" ;; esac
load_config; need curl "https://curl.se"; need jq "https://jqlang.org"

Q='query { gpuTypes { id memoryInGb
  s: lowestPrice(input: {gpuCount: 1, secureCloud: true})  { stockStatus uninterruptablePrice }
  c: lowestPrice(input: {gpuCount: 1, secureCloud: false}) { stockStatus uninterruptablePrice } } }'
resp="$(curl -sS -H 'Content-Type: application/json' -d "$(jq -n --arg q "$Q" '{query: $q}')" \
  "${RUNPOD_GRAPHQL_URL:-https://api.runpod.io/graphql}")"
jq -e '.data.gpuTypes' >/dev/null 2>&1 <<<"$resp" || die "RunPod API: unexpected reply: ${resp:0:200}"

# Candidates RunPod doesn't know can never deploy: say so.
jq -r --arg c "$GPU_CANDIDATES" '($c | split(",") | map(gsub("^\\s+|\\s+$"; ""))) - [.data.gpuTypes[].id]
  | .[] | "WARN: GPU_CANDIDATES has \"\(.)\", which is not a RunPod GPU id (use the first column below)"' \
  <<<"$resp" >&2

jq -r --arg c "$GPU_CANDIDATES" --argjson all "$ALL" '
  def offer($o): if $o.stockStatus then "\($o.stockStatus) $\($o.uninterruptablePrice)/h" else "-" end;
  ($c | split(",") | map(gsub("^\\s+|\\s+$"; ""))) as $cands
  | ["", "GPU id (for GPU_CANDIDATES)", "VRAM", "SECURE", "COMMUNITY"],
    ( [.data.gpuTypes[] | select($all or .s.stockStatus or .c.stockStatus)]
      | sort_by([.s, .c] | map(select(.stockStatus) | .uninterruptablePrice) | min // 1e9)
      | .[] | [(if (.id | IN($cands[])) then "*" else "" end), .id, "\(.memoryInGb) GB", offer(.s), offer(.c)] )
  | @tsv' <<<"$resp" | column -t -s $'\t'
