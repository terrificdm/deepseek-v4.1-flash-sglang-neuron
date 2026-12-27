#!/bin/bash
# start_pd.sh <tag> (decode node = driver, as root): start a fresh pair with the plugin's pd/fresh_pd.sh: stop what
# runs (retried), wait 80 s, start the prefill (prefill node :30000) and the decode (:30001), the balancer on the decode
# node (:8000), three warm-up requests. fresh_pd.sh ends with FRESH_PD_READY <tag>; this script then prints the decode's
# launch depth and both servers' parser settings, and ends with START_OK <tag> or ERROR.
#   AL=<x>   decode acceptance: unset or 0 = real acceptance (serving, evals); 3.51 = the AgentX benchmark mode
#            (synthetic acceptance: the output text is not the model's; for performance measurement only)
#   START_MIN (90): minutes to wait for the servers. First start from empty compile caches: ~27 min.
# Logs: $DSV41_ROOT/logs/start_<tag>.log (this script), $PF_ROOT/logs/pf_<tag>.log (prefill node),
#       $DEC_ROOT/logs/dec_<tag>.log and bal_<tag>.log (decode node).
set -uo pipefail
source "$(dirname "$0")/common.sh"
need_root
TAG=${1:?tag (a name for this start, e.g. serve)}
[ -f "$PD_ENV_FILE" ] || die "$PD_ENV_FILE not found: run scripts/write_pd_env.sh first"
mkdir -p "$LOG_DIR"
exec > >(tee "$LOG_DIR/start_$TAG.log") 2>&1
cd "$PD_DIR"
# shellcheck disable=SC1091
source load_env.sh
bash "$TUT_DIR/scripts/stop_pd.sh" || exit 1
log "fresh_pd.sh $TAG (AL=${AL:-0})"
: > "$LOG_DIR/fresh_$TAG.log"
AL=${AL:-0} START_MIN=${START_MIN:-90} bash fresh_pd.sh "$TAG" >> "$LOG_DIR/fresh_$TAG.log" 2>&1 &
FP=$!
tail -n +1 --pid=$FP -f "$LOG_DIR/fresh_$TAG.log"
wait $FP
grep -q "FRESH_PD_READY $TAG" "$LOG_DIR/fresh_$TAG.log" || die "the pair did not start (log lines above)"
DCL=$DEC_ROOT/logs/dec_$TAG.log
grep -a -E "queued at depth|runs at depth" "$DCL" | cut -c1-200 | sed 's/^/  decode: /'
for u in "http://$PREFILL_IP:30000" "http://$DECODE_IP:30001"; do
  curl -s -m 10 "$u/server_info" | python3 -c '
import json, sys
d = json.load(sys.stdin); u = sys.argv[1]
got = (d.get("tool_call_parser"), d.get("reasoning_parser"))
print(f"  {u}: tool_call_parser={got[0]} reasoning_parser={got[1]}")
sys.exit(0 if got == ("deepseekv41", "deepseek-v41") else 1)' "$u" || log "WARNING: parsers not set on $u (EXTRA in pd.env)"
done
log "START_OK $TAG: http://$DECODE_IP:8000/v1/chat/completions, model $SERVED_MODEL_NAME"
