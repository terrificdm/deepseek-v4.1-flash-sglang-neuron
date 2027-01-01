#!/bin/bash
# pd-start.sh <prepare|serve> <prefill|decode|balancer> (inside the serving image; mounted from the ConfigMap
# dsv41-pd-scripts). The container counterpart of the repository's write_pd_env.sh + set_vision.sh + prepare_node.sh
# + the plugin's serve_pd.sh, for pods:
#   prepare prefill   Engram token map (build_token_map.sh) unless present with the expected md5
#   prepare decode    decode weight stores (build_stores.sh, ~25 min, ~1.1 TB) unless complete (stamp file), then the
#                     token map into the store directory; the stores' page cache is released per file (dd
#                     iflag=nocache) because a container cannot write /proc/sys/vm/drop_caches
#   serve prefill|decode   exec serve_pd.sh <role> (the node's launch template already disabled deep C-states)
#   serve balancer    exec the PD balancer in front of the prefill and decode Services
# Every mode first writes the plugin's pd.env (write_pd_env.sh with the pod's own IP; only the plugin's SSH driver
# uses those addresses, which pods do not run), turns on the layer-1 endpoints (set_api.sh on) and switches image
# input per VISION (set_vision.sh), in the README's order.
# Environment: POD_IP, VISION (on|off), PREFILL_URL / DECODE_URL / BOOTSTRAP_PORT (balancer), BALANCER_TRACE_FILE
# (balancer: its --trace-file, one JSON line per request; empty = no trace).
set -euo pipefail
MODE=${1:?prepare or serve}; ROLE=${2:?prefill, decode or balancer}
TUT=/opt/dsv41-tutorial
source "$TUT/scripts/common.sh"
log "pd-start $MODE $ROLE (pod IP ${POD_IP:?}, vision ${VISION:-off})"
bash "$TUT/scripts/write_pd_env.sh" "$POD_IP" "$POD_IP" | tail -1
# layer 1 endpoints /v1/messages and /v1/responses (README: apply_patches.sh layer1 runs set_api.sh on): the image
# already holds the checked openai wheel and package, so this only adds the two pd.env lines (no download)
bash "$TUT/scripts/set_api.sh" on | tail -1
bash "$TUT/scripts/set_vision.sh" "${VISION:-off}" | tail -1
if [ "$ROLE" != balancer ]; then
  python3 "$TUT/scripts/verify_model.py" "$MODEL_DIR" > /dev/null || die "$MODEL_DIR does not match config/model.lock.json"
  for R in "$PF_ROOT" "$DEC_ROOT"; do mkdir -p "$R/hf" "$R/logs" "$R/tmp"; cp "$MODEL_DIR/chat_template.jinja" "$R/hf/chat_template.jinja"; done
fi
check_map() { [ -f "$1" ] && [ "$(md5sum < "$1" | cut -c1-32)" = "$EXPECT_TOKEN_MAP_MD5" ]; }
drop_cache() {  # release the page cache of every file below the given directories (no /proc/sys access needed)
  find "$@" -type f -print0 | xargs -0 -r -P 32 -n 64 sh -c 'for f; do dd if="$f" iflag=nocache count=0 status=none; done' _
}
cd "$PD_DIR"
case $MODE/$ROLE in
  prepare/prefill)
    if check_map "$TOKEN_MAP"; then log "token map present (md5 $EXPECT_TOKEN_MAP_MD5)"
    else log "token map (build_token_map.sh)"; bash build_token_map.sh 2>&1 | tail -2; check_map "$TOKEN_MAP" || die "token map md5"; fi
    log "PREPARE_OK prefill" ;;
  prepare/decode)
    STAMP=$DSV41_STORE/.dsv41_store_complete
    if [ -f "$STAMP" ] && check_map "$DSV41_STORE/engram_token_map.npy"; then
      log "decode stores complete ($(cat "$STAMP"))"
    else
      # an incomplete build (no stamp) is derived data of this node: start it again from empty
      [ -f "$STAMP" ] || { log "no complete store: building from empty"; find "$DSV41_STORE" -mindepth 1 -delete; }
      log "stores (build_stores.sh -> $DSV41_STORE; ~20-25 min)"
      bash build_stores.sh > "$LOG_DIR/build_stores.log" 2>&1 || { tail -5 "$LOG_DIR/build_stores.log"; die "build_stores.sh failed"; }
      tail -7 "$LOG_DIR/build_stores.log"
      grep -q "^EXIT=0" "$LOG_DIR/build_stores.log" || die "build_stores.sh did not end with EXIT=0"
      grep -q STORE_TS_DONE "$LOG_DIR/build_stores.log" || die "no STORE_TS_DONE in $LOG_DIR/build_stores.log"
      PD_ENV_KEEP=DSV41CP_ENGRAM_TOKEN_MAP DSV41CP_ENGRAM_TOKEN_MAP=$DSV41_STORE/engram_token_map.npy \
        bash build_token_map.sh 2>&1 | tail -2
      check_map "$DSV41_STORE/engram_token_map.npy" || die "store token map md5"
      date -u +%FT%TZ > "$STAMP"
    fi
    log "releasing the page cache of the stores and the model"; drop_cache "$DSV41_STORE" "$MODEL_DIR"
    log "PREPARE_OK decode" ;;
  serve/prefill|serve/decode)
    export DSV41_CSTATE_OFF=0
    exec bash "$PD_DIR/serve_pd.sh" "$ROLE" ;;
  serve/balancer)
    source "$PD_DIR/node_env.sh" decode
    unset NEURON_CC_FLAGS
    exec python -m sglang_neuron.disaggregation.balancer --prefill "${PREFILL_URL:?}" --decode "${DECODE_URL:?}" \
      --bootstrap-port "${BOOTSTRAP_PORT:-8998}" --host 0.0.0.0 --port "${BALANCER_PORT:-8000}" \
      ${BALANCER_TRACE_FILE:+--trace-file "$BALANCER_TRACE_FILE"} ;;
  *) die "usage: pd-start.sh prepare|serve prefill|decode|balancer" ;;
esac
