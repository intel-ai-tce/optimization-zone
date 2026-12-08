#!/usr/bin/env bash
set -euo pipefail

CID_FILE=.vllm-recipes-benchmark.cid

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

benchmark() {
  CONTAINER_ID=$(container_id)
  binding=$(docker port "$CONTAINER_ID" 8000/tcp)
  served_model=$(api_model "$binding")
  tokenizer=$(docker inspect --format '{{index .Config.Labels "vllm.recipes.model"}}' "$CONTAINER_ID")

  INPUT_TOKENS=2048
  OUTPUT_TOKENS=128
  MAX_CONCURRENCY=${1:-1}
  if [[ ! "$MAX_CONCURRENCY" =~ ^[1-9][0-9]*$ ]]; then
    echo "Max concurrency must be a positive integer." >&2
    return 2
  fi
  TTFT_SLA_MS=10000
  TPOT_SLA_MS=100
  NUM_PROMPTS=100
  NUM_WARMUPS=3
  SEED=42
  mkdir -p benchmark-results
  work_dir=$(mktemp -d benchmark-results/.run.XXXXXX)
  trap 'rm -rf -- "$work_dir"' EXIT
  remote_file="/tmp/vllm-bench-${work_dir##*.}.json"

  docker exec "$CONTAINER_ID" vllm bench serve \
    --backend vllm \
    --base-url http://127.0.0.1:8000 \
    --endpoint /v1/completions \
    --model "$served_model" \
    --tokenizer "$tokenizer" \
    --dataset-name random \
    --random-input-len "$INPUT_TOKENS" \
    --random-output-len "$OUTPUT_TOKENS" \
    --random-range-ratio 0 \
    --ignore-eos \
    --num-prompts "$NUM_PROMPTS" \
    --num-warmups "$NUM_WARMUPS" \
    --request-rate inf \
    --max-concurrency "$MAX_CONCURRENCY" \
    --percentile-metrics ttft,tpot,itl \
    --metric-percentiles 99 \
    --goodput "ttft:$TTFT_SLA_MS" "tpot:$TPOT_SLA_MS" \
    --seed "$SEED" \
    --save-result \
    --result-dir /tmp \
    --result-filename "${remote_file##*/}"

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
  jq -n -r --slurpfile ref benchmark-results/local.json \
    --slurpfile peer benchmark-results/peer.json '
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
    elif $a.workload.sla_ms != {ttft: 10000, tpot: 100}
      then error("Rerun both benchmarks with the configured SLA")
    elif $a.image_id != $b.image_id then error("Docker image IDs differ")
    elif ($a.metrics.completed != $a.workload.requests or
          $b.metrics.completed != $b.workload.requests)
      then error("One or both runs did not complete all measured requests")
    else
      "A: \($a.host) (\($a.timestamp))",
      "B: \($b.host) (\($b.timestamp))",
      (["Metric", "A", "B", "B vs A"] | @tsv),
      row("SLA goodput (req/s)"; $a.metrics.request_goodput; $b.metrics.request_goodput),
      row("P99 TTFT (ms)"; $a.metrics.p99_ttft_ms; $b.metrics.p99_ttft_ms),
      row("P99 TPOT (ms)"; $a.metrics.p99_tpot_ms; $b.metrics.p99_tpot_ms),
      row("P99 ITL (ms)"; $a.metrics.p99_itl_ms; $b.metrics.p99_itl_ms)
    end'
}

case "${1:-}" in
  check) check ;;
  wait) wait_for_api ;;
  benchmark) benchmark "${2:-1}" ;;
  cleanup) cleanup ;;
  compare) compare ;;
  *)
    echo "Usage: bash vllm-recipes-benchmark.sh {check|wait|benchmark [max-concurrency]|cleanup|compare}" >&2
    exit 2
    ;;
esac
