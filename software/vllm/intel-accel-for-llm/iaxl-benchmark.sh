#!/usr/bin/env bash
set -euo pipefail

configure() (
    local name
    for name in MAX_MODEL_LEN INPUT_TOKENS OUTPUT_TOKENS MAX_CONCURRENCY; do
        [[ ${!name} =~ ^[1-9][0-9]*$ ]] || { echo "$name must be a positive integer." >&2; return 2; }
    done
    for name in PREFIX_TOKENS WARMUP_REQUESTS SEED; do
        [[ ${!name} =~ ^(0|[1-9][0-9]*)$ ]] || { echo "$name must be a nonnegative integer." >&2; return 2; }
    done
    [[ -n $MODEL ]] || { echo 'Set MODEL to the serving model ID.' >&2; return 2; }
[[ -f "$IAXL_REPO/start.sh" && -f "$IAXL_REPO/examples/kvshrink-vllm-serve.sh" ]] || {
    printf 'Cannot find the IAXL launcher scripts under %s\n' "$IAXL_REPO" >&2
    printf 'Edit IAXL_REPO to the checkout path on the Jupyter host (HOME=%s).\n' "$HOME" >&2
    exit 1
}
[[ $GPU =~ ^[0-7]$ && $REPETITIONS =~ ^[1-9][0-9]*$ && $PROMPTS =~ ^[1-9][0-9]*$ ]] || exit 2
IAXL_REPO=$(cd "$IAXL_REPO" && pwd -P)
mkdir -p "$OUTPUT_ROOT"
OUTPUT=$(mktemp -d "$(cd "$OUTPUT_ROOT" && pwd -P)/run.XXXXXX")

# Each %%bash cell starts a fresh shell, so save the configuration here.
{
    for name in IAXL_REPO CONTAINER GPU REPETITIONS PROMPTS SEED OUTPUT MODEL MAX_MODEL_LEN PREFIX_TOKENS INPUT_TOKENS OUTPUT_TOKENS WARMUP_REQUESTS MAX_CONCURRENCY KVSHRINK_DSA_DEVICES KVSHRINK_QAT_DEVICES; do
        printf '%s=%q\n' "$name" "${!name}"
    done
} > .iaxl-32b.env
printf 'For the Docker launch terminal: export IAXL_REPO=%q\n' "$IAXL_REPO"
printf 'Output: %s\n' "$OUTPUT"
cat > "$OUTPUT/metrics.awk" <<'AWK'
function metric(i) {
    if ($2 !~ /^[[:space:]]*[0-9]+([.][0-9]+)?[[:space:]]*$/) {
        invalid=1
    }
    value[i]=$2+0
}
/^Successful requests:/ {ok=$2+0}
/^Failed requests:/ {failed=$2+0; seen_failed=1}
/^Output token throughput [(]tok\/s[)]:/ {metric(1)}
/^Mean TTFT [(]ms[)]:/ {metric(2)}
/^P95 TTFT [(]ms[)]:/ {metric(3)}
/^Mean TPOT [(]ms[)]:/ {metric(4)}
/^P95 TPOT [(]ms[)]:/ {metric(5)}
END {
    if (invalid || ok != expected || !seen_failed || failed || length(value) != 5) exit 1
    printf "%.6f\t%.6f\t%.6f\t%.6f\t%.6f\n", value[1], value[2], value[3], value[4], value[5]
}
AWK
cat > "$OUTPUT/summary.awk" <<'AWK'
FNR == 1 {group++}
NF != 5 {bad=1; next}
{
    n[group]++
    for (i=1; i<=5; i++) {
        delta=$i-avg[group,i]
        avg[group,i]+=delta/n[group]
        m2[group,i]+=delta*($i-avg[group,i])
    }
}
END {
    if (bad || n[1] != runs || n[2] != runs) exit 1
    split("output_tok_s mean_ttft_ms p95_ttft_ms mean_tpot_ms p95_tpot_ms", label)
    for (i=1; i<=5; i++) {
        a=avg[1,i]; b=avg[2,i]
        if (a <= 0 || b <= 0) exit 1
        ratio=(i==1 ? b/a : a/b)
        sa=(runs>1 ? sqrt(m2[1,i]/(runs-1)) : 0)
        sb=(runs>1 ? sqrt(m2[2,i]/(runs-1)) : 0)
        printf "%s\t%s\t%.2f\t%.2f\t%.2f\t%.2f\t%.6f\n", section, label[i], a, sa, b, sb, ratio
    }
}
AWK
)

inventory_gpu() (

docker exec "$CONTAINER" nvidia-smi -L
docker exec "$CONTAINER" nvidia-smi topo -m
)

inventory_dsa() (

shopt -s nullglob
found=0
printf '%-12s %-8s %-10s %-12s %s\n' Queue NUMA Type Mode 'In Docker'
for queue in /sys/bus/dsa/devices/wq*.*; do
    [[ -r "$queue/state" ]] || continue
    [[ $(<"$queue/state") == enabled ]] || continue

    name=${queue##*/}
    device=${name#wq}
    numa=$(cat "/sys/bus/dsa/devices/dsa${device%%.*}/numa_node" 2>/dev/null || printf '?')
    visible=no
    if docker exec "$CONTAINER" test -c "/dev/dsa/$name"; then
        visible=yes
    fi
    printf '%-12s %-8s %-10s %-12s %s\n' \
        "$name" "$numa" "$(<"$queue/type")" "$(<"$queue/mode")" "$visible"
    found=1
done
if (( ! found )); then echo 'No enabled DSA work queues found on the host.'; fi
)

inventory_qat() (

shopt -s nullglob
printf '%-16s %-6s %s\n' 'QAT PF (PCI)' NUMA Driver
found=0
for dev in /sys/bus/pci/devices/*; do
    [[ -L "$dev/physfn" ]] && continue
    driver=$(readlink "$dev/driver" 2>/dev/null || true)
    driver=${driver##*/}
    if [[ ! -d "$dev/qat" && "$driver" != 4xxx && "$driver" != qat_* ]]; then
        continue
    fi
    numa=$(cat "$dev/numa_node" 2>/dev/null || printf '?')
    printf '%-16s %-6s %s\n' "${dev##*/}" "$numa" "${driver:-unbound}"
    found=1
done
if (( ! found )); then echo 'No QAT physical functions detected.'; fi
)

server_dir() {
    local mode=$1 gpu=${2:-} name=auto
    if [[ -n $gpu ]]; then name="gpu-$gpu"; fi
    printf '%s/_data/b200-bench/notebook-server/%s/%s-%s\n' \
        "$IAXL_REPO" "${OUTPUT##*/}" "$name" "$mode"
}

start_server() {
    local mode=$1 gpu=${2:-} dir port
    [[ $mode =~ ^[01]$ && ( -z $gpu || $gpu =~ ^[0-7]$ ) ]] || return 2
    dir=$(server_dir "$mode" "$gpu")
    port=$((8000 + ${gpu:-0}))
    docker exec -w "$IAXL_REPO" "$CONTAINER" bash -c '
        if (echo >/dev/tcp/127.0.0.1/"$2") 2>/dev/null; then
            echo "Port $2 is already in use" >&2
            exit 1
        fi
        mkdir -p "$1"
        command -v setsid >/dev/null
    ' bash "$dir" "$port" || return
    docker exec -d -w "$IAXL_REPO" "$CONTAINER" setsid bash -c '
        set -e -o pipefail
        repo=$PWD mode=$1 dir=$2 gpu=$3 port=$4
        cd "$dir"
        exec >server.log 2>&1
        printf "%s\n" "$$" > server.pid
        unset CUDA_VISIBLE_DEVICES VLLM_CPU_OMP_THREADS_BIND
        unset KVSHRINK_CPU_OMP_THREADS_BIND KVSHRINK_DSA_DEVICES IAXL_DSA_WQS
        unset KVSHRINK_QAT_DEVICES IAXL_QAT_DEVICES
        export MODEL="$5" TP_SIZE=8 DP_SIZE=1
        export PORT="$port" MAX_MODEL_LEN="$6"
        export IAXL_DSA_GD_ENABLE="$7" IAXL_QAT_ZIP_ENABLE="$8"
        export IAXL_KV_COMPRESSION="$9" IAXL_CPU_ZIP_ENABLE=0 IAXL_IAA_ZIP_ENABLE=0
        if [[ -n "$gpu" ]]; then
            nodes=(0 0 1 1 2 2 3 3)
            queues=(wq0.0 wq2.0 wq4.0 wq6.0 wq8.0 wq10.0 wq12.0 wq14.0)
            uuid=$(nvidia-smi -i "$gpu" --query-gpu=uuid --format=csv,noheader)
            numa=$(LC_ALL=C nvidia-smi topo -C -i "$gpu" | awk "NF {n=\$NF} END {print n}")
            if [[ $uuid != GPU-* || $numa != "${nodes[gpu]}" ]]; then
                printf "Unexpected GPU UUID or CPU NUMA node for GPU %s\n" "$gpu" >&2
                exit 1
            fi
            cpus="$((gpu * 16))-$((gpu * 16 + 15))"
            export CUDA_VISIBLE_DEVICES="$uuid" TP_SIZE=1
            export IAXL_API_CONTROLLER_PORT="$((18700 + gpu))"
            export IAXL_API_WORKER_BASE_PORT="$((18800 + gpu))"
            export VLLM_CPU_OMP_THREADS_BIND="$cpus" KVSHRINK_CPU_OMP_THREADS_BIND="$cpus"
            export IAXL_DDR_POOL_SIZE_GB=16 IAXL_DDR_POOL_TOTAL_SIZE_GB=16
            if (( IAXL_DSA_GD_ENABLE )); then
                export KVSHRINK_DSA_DEVICES="${10:-${queues[gpu]}}"
                export IAXL_DSA_WQS="$KVSHRINK_DSA_DEVICES"
            fi
            if (( IAXL_QAT_ZIP_ENABLE )); then
                export KVSHRINK_QAT_DEVICES="${11:-$gpu}"
                export IAXL_QAT_DEVICES="$KVSHRINK_QAT_DEVICES"
            fi
        else
            if (( IAXL_DSA_GD_ENABLE )) && [[ -n ${10} ]]; then
                export KVSHRINK_DSA_DEVICES="${10}"
            fi
            if (( IAXL_QAT_ZIP_ENABLE )) && [[ -n ${11} ]]; then
                export KVSHRINK_QAT_DEVICES="${11}"
            fi
        fi
        bash "$repo/examples/kvshrink-vllm-serve.sh"
        status=$?
        exit "$status"
    ' "iaxl-notebook:$dir" "$mode" "$dir" "$gpu" "$port" \
        "$MODEL" "$MAX_MODEL_LEN" "$dsa" "$qat" "$compression" \
        "$KVSHRINK_DSA_DEVICES" "$KVSHRINK_QAT_DEVICES" || return
    printf 'Server log: %s/server.log\n' "$dir"
}

wait_server() {
    local gpu=${2:-} dir port
    dir=$(server_dir "$1" "$gpu")
    port=$((8000 + ${gpu:-0}))
    if ! docker exec "$CONTAINER" curl -fs --retry 72 --retry-delay 5 \
        --retry-connrefused --connect-timeout 2 --max-time 5 \
        "http://127.0.0.1:$port/v1/models" >/dev/null 2>&1; then
        printf 'Server did not become ready on port %s. Log: %s/server.log\n' \
            "$port" "$dir" >&2
        if [[ -r "$dir/server.log" ]]; then
            tail -n 20 "$dir/server.log" >&2
        fi
        return 1
    fi
    printf 'Server ready on port %s\n' "$port"
}

stop_server() {
    local dir
    dir=$(server_dir "$1" "${2:-}")
    docker exec "$CONTAINER" bash -c '
        set -e
        read -r pid < "$1/server.pid"
        [[ $pid =~ ^[1-9][0-9]*$ ]] || exit 1
        if [[ ! -d /proc/$pid ]]; then
            if kill -0 -- "-$pid" 2>/dev/null; then
                echo "Server leader exited but its process group still exists. Inspect the container before restarting." >&2
                exit 1
            fi
            exit 0
        fi
        if ! grep -Fzxq -- "iaxl-notebook:$1" "/proc/$pid/cmdline"; then
            echo "PID no longer matches the notebook server" >&2
            exit 1
        fi
        kill -TERM -- "-$pid"
        for ((attempt=0; attempt<60; attempt++)); do
            if ! kill -0 -- "-$pid" 2>/dev/null; then exit 0; fi
            sleep 1
        done
        echo "Server process group still exists after 60 seconds" >&2
        exit 1
    ' bash "$dir"
}

benchmark() (
    set -euo pipefail
    local section=$1 mode=$2 port=$3 rep log
    local -a exec_cmd=(docker exec -w "$IAXL_REPO" "$CONTAINER")
    local results="$OUTPUT/$section-$mode.tsv"

    "${exec_cmd[@]}" curl -fsS --max-time 10 "http://127.0.0.1:$port/v1/models"
    printf '\n'

    for ((rep=1; rep<=REPETITIONS; rep++)); do
        log="$OUTPUT/$section-$mode-run$rep.log"
        "${exec_cmd[@]}" vllm bench serve --backend vllm \
            --host 127.0.0.1 --port "$port" --model "$MODEL" --tokenizer "$MODEL" \
            --dataset-name random --random-prefix-len "$PREFIX_TOKENS" --random-input-len "$INPUT_TOKENS" \
            --random-output-len "$OUTPUT_TOKENS" --ignore-eos --num-warmups "$WARMUP_REQUESTS" --num-prompts "$PROMPTS" \
            --max-concurrency "$MAX_CONCURRENCY" --request-rate inf --seed "$SEED" --trust-remote-code \
            --percentile-metrics ttft,tpot --metric-percentiles 95 > "$log" 2>&1 || {
            printf 'Benchmark failed. See %s\n' "$log" >&2
            exit 1
        }
        printf 'Run %s saved to %s\n' "$rep" "$log"
        awk -F: -v expected="$PROMPTS" -f "$OUTPUT/metrics.awk" "$log" > "$log.tsv" || {
            printf 'Incomplete metrics or failed requests. See %s\n' "$log" >&2
            exit 1
        }
    done
    : > "$results"
    for ((rep=1; rep<=REPETITIONS; rep++)); do
        cat "$OUTPUT/$section-$mode-run$rep.log.tsv"
    done >> "$results"
    printf 'Results saved to %s\n' "$results"
)

compare() (
summary="$OUTPUT/summary.tsv"
draft=$(mktemp "$OUTPUT/.summary.XXXXXX")
trap 'rm -f "$draft"' EXIT
included=0
{
    printf 'section\tmetric\tbaseline_mean\tbaseline_sd\taccelerated_mean\taccelerated_sd\tspeedup\n'
    for section in auto-tp8 "gpu$GPU-tp1"; do
        baseline="$OUTPUT/$section-off.tsv"
        accelerated="$OUTPUT/$section-dsa-qat.tsv"
        if [[ ! -s "$baseline" || ! -s "$accelerated" ]]; then
            printf 'Skipping %s: baseline or configured comparison results are missing.\n' "$section" >&2
            continue
        fi
        if [[ $(awk 'END {print NR}' "$baseline") != "$REPETITIONS" ||
              $(awk 'END {print NR}' "$accelerated") != "$REPETITIONS" ]]; then
            printf 'Skipping %s: expected %s runs in each result file.\n' "$section" "$REPETITIONS" >&2
            continue
        fi
        awk -v section="$section" -v runs="$REPETITIONS" \
            -f "$OUTPUT/summary.awk" "$baseline" "$accelerated"
        included=$((included + 1))
    done
} > "$draft"
mv -- "$draft" "$summary"
if (( included == 0 )); then
    echo 'Complete both benchmark modes for TP=1 or TP=8 before comparing.' >&2
    exit 1
fi
cat "$summary"
cd "$OUTPUT"
awk -F '\t' '
    $2=="output_tok_s" || $2=="mean_ttft_ms" || $2=="mean_tpot_ms" {
        if ($1=="auto-tp8") auto[$2]=$7; else single[$2]=$7
    }
    END {
        printf "Throughput\t%s\t%s\n", auto["output_tok_s"], single["output_tok_s"]
        printf "Mean TTFT\t%s\t%s\n", auto["mean_ttft_ms"], single["mean_ttft_ms"]
        printf "Mean TPOT\t%s\t%s\n", auto["mean_tpot_ms"], single["mean_tpot_ms"]
    }
' summary.tsv > plot.tsv
cd "$OUTPUT"
awk -F '\t' '
    {
        labels[NR]=$1
        for (j=2; j<=3; j++) {
            if ($j == "") continue
            present[j]=1
            value[NR,j]=$j+0
            if (value[NR,j]>max) max=value[NR,j]
        }
    }
    END {
        if (NR!=3 || (!present[2] && !present[3])) {
            print "No complete benchmark pair to chart." > "/dev/stderr"
            exit 1
        }
        scale=280/((max>1 ? max : 1)*1.2)
        colors[2]="#21618c"; colors[3]="#39846a"
        print "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 780 425\" font-family=\"sans-serif\">"
        print "<rect width=\"780\" height=\"425\" fill=\"white\"/>"
        print "<text x=\"390\" y=\"30\" text-anchor=\"middle\" font-size=\"20\">Configured accelerator speedup</text>"
        print "<path d=\"M70 340H730\" stroke=\"#666\"/>"
        y=340-scale
        printf "<path d=\"M70 %.1fH730\" stroke=\"#888\" stroke-dasharray=\"6 4\"/><text x=\"64\" y=\"%.1f\" text-anchor=\"end\">1×</text>\n",y,y+5
        for (i=1; i<=NR; i++) {
            x=70+(i-.5)*220
            for (j=2; j<=3; j++) {
                if (!((i,j) in value)) continue
                h=scale*value[i,j]
                left=x+(present[2] && present[3] ? (j==2 ? -61 : 5) : -28)
                printf "<rect x=\"%.1f\" y=\"%.1f\" width=\"56\" height=\"%.1f\" fill=\"%s\"/>\n",left,340-h,h,colors[j]
                printf "<text x=\"%.1f\" y=\"%.1f\" text-anchor=\"middle\" font-size=\"14\">%.2f×</text>\n",left+28,334-h,value[i,j]
            }
            printf "<text x=\"%.1f\" y=\"366\" text-anchor=\"middle\">%s</text>\n",x,labels[i]
        }
        if (present[2]) print "<rect x=\"190\" y=\"390\" width=\"15\" height=\"15\" fill=\"#21618c\"/><text x=\"214\" y=\"403\">Automatic TP=8</text>"
        if (present[3]) print "<rect x=\"410\" y=\"390\" width=\"15\" height=\"15\" fill=\"#39846a\"/><text x=\"434\" y=\"403\">Selected GPU TP=1</text>"
        print "</svg>"
    }
' plot.tsv > speedup-ratios.svg
printf 'Chart: %s/speedup-ratios.svg\n' "$OUTPUT"
)

validate_accelerators() {
    local name
    for name in IAXL_DSA_GD_ENABLE IAXL_QAT_ZIP_ENABLE IAXL_KV_COMPRESSION; do
        [[ ${!name-} =~ ^[01]$ ]] || { echo "$name must be exported as 0 or 1 in the launch cell." >&2; return 2; }
    done
}

action=${1:-}
# Capture launch settings before reading persisted workload settings.
dsa=${IAXL_DSA_GD_ENABLE-}
qat=${IAXL_QAT_ZIP_ENABLE-}
compression=${IAXL_KV_COMPRESSION-}
if [[ $action == configure ]]; then
    configure
    exit
fi
source ./.iaxl-32b.env
shift
case "$action" in
    docker-start)
        cd "$IAXL_REPO"
        systemctl is-active qat
        unset IAXL_RECIPE NVIDIA_RUNTIME CUDA_VISIBLE_DEVICES
        DEVICE=cuda IAXL_QATLIB=intree IAXL_QATLIB_VERSION=24.02.0 \
            IAXL_DEV_DOCKER_IMAGE=vllm-iaxl-dev:1.6.0-qat24.02 \
            MODEL="$MODEL" TP_SIZE=8 bash ./start.sh
        ;;
    inventory) inventory_gpu; inventory_dsa; inventory_qat ;;
    compare) compare ;;
    run)
        layout=${1:?Specify tp8 or tp1}
        step=${2:?Specify a benchmark step}
        case "$layout" in
            tp8) gpu=; section=auto-tp8 ;;
            tp1) gpu=$GPU; section="gpu$GPU-tp1" ;;
            *) echo "Unknown layout: $layout" >&2; exit 2 ;;
        esac
        port=$((8000 + ${gpu:-0}))
        if [[ $step == start-baseline || $step == switch ]]; then
            IAXL_DSA_GD_ENABLE="$dsa" IAXL_QAT_ZIP_ENABLE="$qat" \
                IAXL_KV_COMPRESSION="$compression" validate_accelerators
        fi
        case "$step" in
            start-baseline) start_server 0 "$gpu"; wait_server 0 "$gpu" ;;
            benchmark-baseline) benchmark "$section" off "$port" ;;
            switch) stop_server 0 "$gpu"; start_server 1 "$gpu"; wait_server 1 "$gpu" ;;
            benchmark-configured) benchmark "$section" dsa-qat "$port" ;;
            stop) stop_server 1 "$gpu" ;;
            *) echo "Unknown benchmark step: $step" >&2; exit 2 ;;
        esac
        ;;
    *) echo 'Use configure, docker-start, inventory, run, or compare.' >&2; exit 2 ;;
esac
