#!/usr/bin/env bash
set -euo pipefail

CID_FILE=.vllm-recipes-benchmark.cid
TTFT_SLA_MS=${TTFT_SLA_MS:-3000}
TPOT_SLA_MS=${TPOT_SLA_MS:-100}

container_id() {
  if [[ ! -s "$CID_FILE" ]]; then
    echo "Start the notebook's vLLM container first." >&2
    return 1
  fi
  cat "$CID_FILE"
}

api_model() {
  curl --noproxy '*' -fsS --max-time 5 "http://$1/v1/models" |
    jq -er '.data[0].id | select(type == "string" and length > 0)'
}

check() {
  command -v curl
  command -v jq
  docker info --format 'Docker server {{.ServerVersion}}'
}

wait_for_api() {
  CONTAINER_ID=$(container_id)
  STARTUP_TIMEOUT_S=${STARTUP_TIMEOUT_S:-1800}
  deadline=$((SECONDS + STARTUP_TIMEOUT_S))

  while (( SECONDS < deadline )); do
    status=$(docker inspect --format '{{.State.Status}}' "$CONTAINER_ID")
    if [[ "$status" != running ]]; then
      echo "The container is $status." >&2
      break
    fi
    if binding=$(docker port "$CONTAINER_ID" 8000/tcp 2>/dev/null) &&
      served_model=$(api_model "$binding" 2>/dev/null); then
      echo "Serving $served_model at http://$binding"
      return 0
    fi
    sleep 5
  done

  echo "vLLM did not become ready." >&2
  docker logs --tail 80 "$CONTAINER_ID"
  return 1
}

prepare_benchmark() {
  if [[ ! "$TTFT_SLA_MS" =~ ^[1-9][0-9]*$ || ! "$TPOT_SLA_MS" =~ ^[1-9][0-9]*$ ]]; then
    echo "TTFT_SLA_MS and TPOT_SLA_MS must be positive integers in milliseconds." >&2
    return 2
  fi
  CONTAINER_ID=$(container_id)
  binding=$(docker port "$CONTAINER_ID" 8000/tcp)
  served_model=$(api_model "$binding")
  tokenizer=$(docker inspect --format '{{index .Config.Labels "vllm.recipes.model"}}' "$CONTAINER_ID")

  if [[ ! "$MAX_CONCURRENCY" =~ ^[1-9][0-9]*$ ]]; then
    echo "Max concurrency must be a positive integer." >&2
    return 2
  fi
  NUM_WARMUPS=3
  SEED=42
  mkdir -p benchmark-results
  work_dir=$(mktemp -d benchmark-results/.run.XXXXXX)
  trap 'rm -rf -- "$work_dir"' EXIT
  remote_file="/tmp/vllm-bench-${work_dir##*.}.json"

}

save_benchmark_result() {
  docker cp "$CONTAINER_ID:$remote_file" "$work_dir/metrics.json"
  docker exec "$CONTAINER_ID" rm -f "$remote_file"
  image_id=$(docker inspect --format '{{.Image}}' "$CONTAINER_ID")
  jq -n \
    --arg host "$(hostname)" --arg timestamp "$(date -u +%FT%TZ)" \
    --arg model "$tokenizer" --arg image_id "$image_id" \
    --argjson input "$INPUT_TOKENS" --argjson output "$OUTPUT_TOKENS" \
    --argjson concurrency "$MAX_CONCURRENCY" --argjson prompts "$NUM_PROMPTS" \
    --argjson warmups "$NUM_WARMUPS" --argjson seed "$SEED" \
    --argjson ttft_sla "$TTFT_SLA_MS" --argjson tpot_sla "$TPOT_SLA_MS" \
    --slurpfile metrics "$work_dir/metrics.json" '
    {
      host: $host, timestamp: $timestamp, image_id: $image_id,
      workload: {
        model: $model, dataset: "random", input_tokens: $input,
        output_tokens: $output, max_concurrency: $concurrency,
        requests: $prompts, warmups: $warmups, seed: $seed,
        request_rate: "inf", ignore_eos: true,
        sla_ms: {ttft: $ttft_sla, tpot: $tpot_sla}
      },
      metrics: $metrics[0]
    }' > "$work_dir/result.json"
  mv "$work_dir/result.json" benchmark-results/local.json
  printf 'Saved %s/benchmark-results/local.json\n' "$PWD"
}

cleanup() {
  if [[ -s "$CID_FILE" ]]; then
    docker rm --force "$(cat "$CID_FILE")"
  fi
  rm -f -- "$CID_FILE"
}

compare() {
  local latency_stat=${LATENCY_STAT:-median}
  local latency_label comparison
  case "$latency_stat" in
    median) latency_label=Median ;;
    p99) latency_label=P99 ;;
    *) echo "LATENCY_STAT must be median or p99." >&2; return 2 ;;
  esac
  comparison=$(jq -n -r --slurpfile ref benchmark-results/local.json \
    --slurpfile peer benchmark-results/peer.json \
    --arg stat "$latency_stat" --arg label "$latency_label" '
    def row($label; $a; $b):
      if (($a | type) != "number" or ($b | type) != "number") then
        error("Missing numeric metric: " + $label)
      else
        [$label, $a, $b, (if $a == 0 then "n/a"
          else (((($b - $a) / $a * 10000) | round) / 100 | tostring) + "%"
          end)] | @tsv
      end;
    $ref[0] as $a | $peer[0] as $b |
    if $a.workload != $b.workload then error("Benchmark workloads differ")
    elif ([$a.workload.sla_ms.ttft, $a.workload.sla_ms.tpot] |
          any(type != "number" or . <= 0))
      then error("Both exports must include valid SLA thresholds")
    elif $a.image_id != $b.image_id then error("Docker image IDs differ")
    elif ($a.metrics.completed != $a.workload.requests or
          $b.metrics.completed != $b.workload.requests)
      then error("One or both runs did not complete all measured requests")
    else
      ([$a.workload.sla_ms.ttft, $a.workload.sla_ms.tpot] | @tsv),
      "A: \($a.host) (\($a.timestamp))",
      "B: \($b.host) (\($b.timestamp))",
      (["Metric", "A", "B", "B vs A"] | @tsv),
      row("SLA goodput (req/s)"; $a.metrics.request_goodput; $b.metrics.request_goodput),
      row("\($label) TTFT (ms)"; $a.metrics[$stat + "_ttft_ms"]; $b.metrics[$stat + "_ttft_ms"]),
      row("\($label) TPOT (ms)"; $a.metrics[$stat + "_tpot_ms"]; $b.metrics[$stat + "_tpot_ms"]),
      row("P99 ITL (ms)"; $a.metrics.p99_itl_ms; $b.metrics.p99_itl_ms)
    end')
  render_comparison "$comparison"
}

render_comparison() {
  python3 - "$1" <<'PYTHON'
import sys
from pathlib import Path
from xml.sax.saxutils import escape

sla, instance_a, instance_b, _, *rows = sys.argv[1].splitlines()
ttft, tpot = sla.split("\t")
svg = ['<svg xmlns="http://www.w3.org/2000/svg" width="780" height="475" viewBox="0 0 780 475">',
       '<rect width="780" height="475" fill="white"/>',
       '<g font-family="sans-serif" fill="#172b4d">']

def label(x, y, value, size=14):
    svg.append(f'<text x="{x}" y="{y}" font-size="{size}">{escape(value)}</text>')

label(20, 28, "vLLM benchmark comparison", 20)
label(20, 52, f"Goodput SLA: TTFT ≤ {ttft} ms, TPOT ≤ {tpot} ms")
label(20, 75, instance_a)
label(20, 96, instance_b)
for index, row in enumerate(rows):
    metric, a, b, delta = row.split("\t")
    values = (float(a), float(b))
    scale = max(values) or 1
    y = 123 + index * 88
    label(20, y, f"{metric}   |   B vs A: {delta}", 16)
    for offset, (name, color, value) in enumerate(zip(("A", "B"), ("#2463a3", "#008579"), values)):
        bar_y = y + 9 + offset * 22
        width = 570 * value / scale
        label(20, bar_y + 13, name)
        svg.append(f'<rect x="46" y="{bar_y}" width="{width:.2f}" height="16" fill="{color}"/>')
        label(56 + width, bar_y + 13, f"{value:.6g}")
svg.append("</g></svg>")
output = Path("benchmark-results/comparison.svg")
output.write_text("\n".join(svg) + "\n", encoding="utf-8")
print(f"Open {output} in Jupyter's file browser to view the bar charts.")
PYTHON
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    check) check ;;
    wait) wait_for_api ;;
    cleanup) cleanup ;;
    compare) compare ;;
    *)
      echo "Usage: bash vllm-recipes-benchmark.sh {check|wait|cleanup|compare}" >&2
      exit 2
      ;;
  esac
fi
