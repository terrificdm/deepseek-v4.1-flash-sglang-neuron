#!/bin/bash
# run_agentx_point.sh <concurrency> [duration s = 3600] [tag = c<concurrency>] (decode node, as root): one AgentX point
# measured the way the published and our numbers were measured:
#   1. a fresh pair in the AgentX benchmark mode: AL=3.51 scripts/start_pd.sh <tag> (the decode log must show
#      "decode launches queued at depth 2")
#   2. agentx profile against the balancer, <duration> s, the semianalysis_cc_traces_weka_062126 traces, both servers'
#      /metrics scraped
#   3. InferenceX's aggregation (infx.results.agentic.process_agentic_result) -> agg_<tag>.json
#   4. scripts/summarize_agentx.py: the main metrics against our measured 1214 numbers
# A watcher marks the point VOID if the prefill restarts or logs a Traceback, or the decode logs a Traceback.
# Results: $DSV41_ROOT/results/agentx/<tag>/. About 1 h 35 min for a 3600 s point. Ends with
# POINT_DONE <tag> VALID|VOID or POINT_FAILED <what>. The pair is left running in the benchmark mode: start it again
# without AL (scripts/start_pd.sh <tag>) before serving real requests.
set -uo pipefail
source "$(dirname "$0")/common.sh"
need_root
C=${1:?concurrency (8, 16, 24 or 32)}; DUR=${2:-3600}; TAG=${3:-c$C}
[ -x "$AGX_RUNTIME/venv/bin/agentx" ] || die "AgentX client missing: run scripts/setup_agentx.sh"
cd "$PD_DIR"
# shellcheck disable=SC1091
source load_env.sh && pd_require PREFILL_IP DECODE_IP MODEL_DIR PF_ROOT DEC_ROOT || exit 1
R=$RESULTS_DIR/agentx/$TAG
[ -e "$R" ] && mv "$R" "$R.old_$(date -u +%m%dT%H%M%S)"
mkdir -p "$R/aiperf_artifacts"
PFL=$PF_ROOT/logs/pf_$TAG.log; DCL=$DEC_ROOT/logs/dec_$TAG.log
log "START $TAG concurrency $C duration $DUR model $MODEL_DIR"
AL=$AGX_AL bash "$TUT_DIR/scripts/start_pd.sh" "$TAG" > "$R/fresh.log" 2>&1
grep -q "FRESH_PD_READY $TAG" "$R/fresh.log" || { log "POINT_FAILED start: $(tail -2 "$R/fresh.log" | tr '\n' ' ')"; exit 1; }
grep -a -E "queued at depth|runs at depth|synthetic AL" "$DCL" | cut -c1-300 > "$R/depth.txt"
grep -q "decode launches queued at depth 2" "$DCL" || log "WARNING: no 'decode launches queued at depth 2' in $DCL"
curl -s -m 20 "http://$PREFILL_IP:30000/metrics" > "$R/pf_metrics_start.txt"
curl -s -m 20 "http://$DECODE_IP:30001/metrics" > "$R/dec_metrics_start.txt"
(
  pf=0; dt=0
  while [ ! -e "$R/client.done" ]; do
    f=$(TMO=60 bash pd_remote.sh prefill "grep -a -c 'PD_PREFILL_EXIT\|PREFILL_WATCHDOG\|Traceback (most recent call last)' $PFL" 2>/dev/null | grep -xE '[0-9]+')
    if [ "${f:-0}" -gt "$pf" ]; then echo "$(date -u +%FT%TZ) prefill exit/watchdog/traceback count $f" >> "$R/VOID"; pf=$f; fi
    t=$(grep -a -c 'Traceback (most recent call last)' "$DCL")
    if [ "${t:-0}" -gt "$dt" ]; then echo "$(date -u +%FT%TZ) decode Traceback count $t" >> "$R/VOID"; dt=$t; fi
    sleep 60
  done
) > "$R/watch.log" 2>&1 &
WP=$!
log "client (agentx profile, $DUR s)"
env -u LC_ALL LANG=C.UTF-8 "$AGX_RUNTIME/venv/bin/agentx" profile --url "http://$DECODE_IP:8000" \
  --model "$SERVED_MODEL_NAME" --tokenizer "$MODEL_DIR" \
  --concurrency "$C" --benchmark-duration "$DUR" --tokenizer-trust-remote-code \
  --server-metrics "http://$PREFILL_IP:30000/metrics" "http://$DECODE_IP:30001/metrics" \
  --output-artifact-dir "$R/aiperf_artifacts" --public-dataset "$AGX_LOADER" \
  $( [ "$DUR" -lt 900 ] && echo --unsafe-override ) > "$R/client.log" 2>&1
rc=$?
echo "EXIT=$rc" >> "$R/client.log"
touch "$R/client.done"; wait $WP
log "client exit $rc"
curl -s -m 20 "http://$PREFILL_IP:30000/metrics" > "$R/pf_metrics_end.txt"
curl -s -m 20 "http://$DECODE_IP:30001/metrics" > "$R/dec_metrics_end.txt"
# InferenceX aggregation; the point metadata as the plugin's tools/dsv41/agentx/point_pd.env.template; 32 accelerators
# (16 prefill + 16 decode) for the per-accelerator numbers
env -u LC_ALL LANG=C.UTF-8 RESULT_DIR="$R" RESULT_FILENAME="agg_$TAG" AGENTIC_OUTPUT_DIR="$R" \
  MODEL="$SERVED_MODEL_NAME" MODEL_PREFIX=dsv41flash HARDWARE=trn2 FRAMEWORK=sglang PRECISION=fp8 \
  IMAGE="sglang-neuron ${SGLANG_NEURON_COMMIT:0:7} (dsv41 1P1D, $(basename "$MODEL_DIR"))" TP=16 EP=16 PP=1 DCP=1 PCP=1 \
  DP_ATTENTION=false SPEC_DECODING=dspark SPEC_ALGORITHM=dspark DISAGG=true PREFILL_NUM_WORKERS=1 PREFILL_TP=16 \
  PREFILL_EP=16 DECODE_NUM_WORKERS=1 DECODE_TP=16 DECODE_EP=16 KV_OFFLOADING=dram KV_OFFLOAD_BACKEND=hicache \
  KV_OFFLOAD_BACKEND_METADATA='{"name":"hicache"}' TOTAL_CPU_DRAM_GB=780 KV_P2P_TRANSFER=nixl IS_MULTINODE=true \
  CONC="$C" PYTHONSAFEPATH=1 PYTHONPATH="$INFERENCEX_DIR/inferencex-e2e" \
  "$AGX_RUNTIME/venv/bin/python" -m infx.results.agentic.process_agentic_result > "$R/aggregate.log" 2>&1
log "aggregate exit $?"
grep -a -E "MOE_SPARSE: call|queue \(depth|dropped" "$DCL" | tail -40 | cut -c1-400 > "$R/dec_moe_queue_tail.txt"
cp "$DCL" "$R/"
TMO=300 bash pd_remote.sh prefill "cat $PFL" > "$R/pf_$TAG.log" 2>/dev/null
cp "$DEC_ROOT/logs/bal_$TAG.log" "$R/" 2>/dev/null
if [ -f "$R/agg_$TAG.json" ]; then
  python3 "$TUT_DIR/scripts/summarize_agentx.py" "$R/agg_$TAG.json" --conc "$C" | tee "$R/summary.txt"
else
  log "no agg_$TAG.json: see $R/aggregate.log and $R/client.log"
fi
if [ -e "$R/VOID" ]; then log "POINT_DONE $TAG VOID: $(tr '\n' ' ' < "$R/VOID")"; else log "POINT_DONE $TAG VALID"; fi
