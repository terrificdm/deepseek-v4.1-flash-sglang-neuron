#!/bin/bash
# agentx_c16.sh <work dir> <evidence dir> [duration s = 900] [concurrency = 16]: an AgentX point through the ALB, run
# from a client machine (not a node), against the deployment as it serves (real acceptance; the README's AL=3.51
# benchmark mode needs a decode restart and is not used here, so the numbers are a record, not comparable row by row
# with the README table).
#   ALB_URL      http://<ALB DNS name> (required)
#   MODEL_META   a directory with the checkpoint's non-weight files (tokenizer, config; aws s3 sync of the model
#                prefix with --exclude '*.safetensors'), used as the client tokenizer (required)
#   PF_METRICS / DEC_METRICS  optional /metrics URLs of prefill and decode (for example through kubectl port-forward);
#                unset = no server metrics (the cache hit rate is then missing)
# The client is built the way scripts/setup_agentx.sh builds it (InferenceX at the pinned commit, a uv venv with the
# requirements resolved as of AGX_EXCLUDE_NEWER, the trace dataset at the pinned revision; config/versions.env), under
# <work dir> instead of the node layout. Then agentx profile, InferenceX's aggregation and scripts/summarize_agentx.py.
# Ends with AGENTX_DONE c<N> <evidence dir> or AGENTX_FAILED <what>.
set -uo pipefail
WORK=${1:?work dir}; OUT=${2:?evidence dir}; DUR=${3:-900}; C=${4:-16}
: "${ALB_URL:?set ALB_URL}"; : "${MODEL_META:?set MODEL_META (checkpoint non-weight files)}"
TUT_DIR=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck disable=SC1091
source "$TUT_DIR/config/versions.env"
log() { echo "[$(date -u +%H:%M:%SZ)] $*"; }
fail() { log "AGENTX_FAILED $*"; exit 1; }
RT=$WORK/runtime-$INFERENCEX_COMMIT; IX=$WORK/InferenceX
mkdir -p "$RT/uv/bin" "$RT/uv-cache" "$RT/python" "$OUT/aiperf_artifacts" || fail mkdir
[ -d "$IX/.git" ] || git clone -q "$INFERENCEX_URL" "$IX" || fail "clone InferenceX"
git -C "$IX" checkout -q "$INFERENCEX_COMMIT" || fail "checkout $INFERENCEX_COMMIT"
[ "$(git -C "$IX" rev-parse HEAD)" = "$INFERENCEX_COMMIT" ] || fail "InferenceX not at $INFERENCEX_COMMIT"
cp "$IX/inferencex-e2e/infx/bench/agentic/requirements.txt" "$RT/requirements.txt" || fail requirements
export UV_CACHE_DIR=$RT/uv-cache UV_PYTHON_INSTALL_DIR=$RT/python UV_HTTP_TIMEOUT=120 UV_HTTP_RETRIES=3
[ -x "$RT/uv/bin/uv" ] || curl -LsSf "https://astral.sh/uv/$UV_VERSION/install.sh" \
  | env UV_INSTALL_DIR="$RT/uv/bin" UV_NO_MODIFY_PATH=1 sh > /dev/null || fail "uv install"
UV=$RT/uv/bin/uv
if [ ! -x "$RT/venv/bin/agentx" ]; then
  rm -rf "$RT/venv"
  $UV venv -q --python "$AGX_PYTHON" "$RT/venv" || fail venv
  $UV pip install -q --python "$RT/venv/bin/python" --no-config --exclude-newer "$AGX_EXCLUDE_NEWER" \
    -r "$RT/requirements.txt" || fail "pip install"
fi
FREEZE=$($UV pip freeze --python "$RT/venv/bin/python")
for p in $EXPECT_AGX_PKGS; do echo "$FREEZE" | grep -qixF "$p" || fail "$p not installed"; done
echo "$FREEZE" > "$OUT/client-freeze.txt"
"$RT/venv/bin/hf" download --repo-type dataset "$AGX_DATASET" --revision "$AGX_DATASET_REVISION" > /dev/null \
  || fail "dataset download"
METRICS=()
[ -n "${PF_METRICS:-}" ] && METRICS+=("$PF_METRICS")
[ -n "${DEC_METRICS:-}" ] && METRICS+=("$DEC_METRICS")
[ ${#METRICS[@]} -gt 0 ] && for u in "${METRICS[@]}"; do curl -s -m 20 "$u" > "$OUT/metrics_start_$(echo "$u" | md5sum | cut -c1-6).txt"; done
log "START c$C duration $DUR url $ALB_URL" | tee "$OUT/run.log"
date -u +%s > "$OUT/client.started"
env -u LC_ALL LANG=C.UTF-8 "$RT/venv/bin/agentx" profile --url "$ALB_URL" \
  --model "$SERVED_MODEL_NAME" --tokenizer "$MODEL_META" \
  --concurrency "$C" --benchmark-duration "$DUR" --tokenizer-trust-remote-code \
  $( [ ${#METRICS[@]} -gt 0 ] && echo --server-metrics "${METRICS[@]}" ) \
  --output-artifact-dir "$OUT/aiperf_artifacts" --public-dataset "$AGX_LOADER" \
  $( [ "$DUR" -lt 900 ] && echo --unsafe-override ) > "$OUT/client.log" 2>&1
rc=$?
echo "EXIT=$rc" >> "$OUT/client.log"; date -u +%s > "$OUT/client.done"
log "client exit $rc" | tee -a "$OUT/run.log"
[ ${#METRICS[@]} -gt 0 ] && for u in "${METRICS[@]}"; do curl -s -m 20 "$u" > "$OUT/metrics_end_$(echo "$u" | md5sum | cut -c1-6).txt"; done
TAG=c$C
env -u LC_ALL LANG=C.UTF-8 RESULT_DIR="$OUT" RESULT_FILENAME="agg_$TAG" AGENTIC_OUTPUT_DIR="$OUT" \
  MODEL="$SERVED_MODEL_NAME" MODEL_PREFIX=dsv41flash HARDWARE=trn2 FRAMEWORK=sglang PRECISION=fp8 \
  IMAGE="sglang-neuron ${SGLANG_NEURON_COMMIT:0:7} (dsv41 1P1D on EKS, through the ALB)" TP=16 EP=16 PP=1 DCP=1 PCP=1 \
  DP_ATTENTION=false SPEC_DECODING=dspark SPEC_ALGORITHM=dspark DISAGG=true PREFILL_NUM_WORKERS=1 PREFILL_TP=16 \
  PREFILL_EP=16 DECODE_NUM_WORKERS=1 DECODE_TP=16 DECODE_EP=16 KV_OFFLOADING=dram KV_OFFLOAD_BACKEND=hicache \
  KV_OFFLOAD_BACKEND_METADATA='{"name":"hicache"}' TOTAL_CPU_DRAM_GB=780 KV_P2P_TRANSFER=nixl IS_MULTINODE=true \
  CONC="$C" PYTHONSAFEPATH=1 PYTHONPATH="$IX/inferencex-e2e" \
  "$RT/venv/bin/python" -m infx.results.agentic.process_agentic_result > "$OUT/aggregate.log" 2>&1
log "aggregate exit $?" | tee -a "$OUT/run.log"
[ -f "$OUT/agg_$TAG.json" ] || fail "no agg_$TAG.json (see $OUT/aggregate.log, $OUT/client.log)"
python3 "$TUT_DIR/scripts/summarize_agentx.py" "$OUT/agg_$TAG.json" --conc "$C" | tee "$OUT/summary.txt"
[ "$rc" = 0 ] || fail "client exit $rc (summary written)"
log "AGENTX_DONE $TAG $OUT"
