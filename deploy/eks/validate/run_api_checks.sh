#!/bin/bash
# run_api_checks.sh <url> <evidence dir> <ids dir> <test image> [model meta dir]: the request checks in the registered
# order, as the first client traffic after the pair is ready:
#   1. gate_first.py              the 16 gate prompts' first tokens against gate_reference.json
#   2. readme_examples.py         every README request example (ONLY=chat,chat_image for the plain-host smoke test)
#   3. structured_output_example.py   the README structured-output script (skipped when ONLY is set)
#   4. smoke.py                   the README smoke test (needs [model meta dir]; skipped when ONLY is set)
#   5. gate_quiet.py              with TRACE_DIR (a running trace_follow.sh dir, started before the pods were Ready):
#                                 no other model request between Ready and the first gate request
# PYTHON: the interpreter with the openai and anthropic SDKs for steps 2-3 (default python3). Each step runs once;
# the run continues after a failed step so every result is recorded. Ends with API_CHECKS_OK or
# API_CHECKS_FAILED <steps>.
set -uo pipefail
URL=${1:?url}; OUT=${2:?evidence dir}; IDS=${3:?token-id dir}; IMG=${4:?test image}; META=${5:-}
HERE=$(cd "$(dirname "$0")" && pwd); TUT=$(cd "$HERE/../../.." && pwd); PY=${PYTHON:-python3}
mkdir -p "$OUT"; FAILED=()
step() { local n=$1; shift; echo "[$(date -u +%H:%M:%SZ)] $n: $*" | tee -a "$OUT/run.log"
  "$@" 2>&1 | tee "$OUT/$n.log"; local rc=${PIPESTATUS[0]}
  echo "[$(date -u +%H:%M:%SZ)] $n exit $rc" | tee -a "$OUT/run.log"; [ "$rc" = 0 ] || FAILED+=("$n"); }
step gate python3 "$HERE/gate_first.py" --url "$URL" --ids-dir "$IDS" --out "$OUT"
step readme "$PY" "$HERE/readme_examples.py" --url "$URL" --image "$IMG" --out "$OUT" ${ONLY:+--only "$ONLY"}
if [ -z "${ONLY:-}" ]; then
  step structured "$PY" "$TUT/scripts/structured_output_example.py" --url "$URL" --out "$OUT/structured.json"
  grep -q '^STRUCTURED_OK' "$OUT/structured.log" || [[ " ${FAILED[*]} " == *" structured "* ]] || FAILED+=("structured")
  if [ -n "$META" ]; then
    step smoke python3 "$TUT/scripts/smoke.py" --url "$URL" --model-dir "$META" --out "$OUT/smoke.json"
    tail -1 "$OUT/smoke.log" | grep -q '^SMOKE_OK' || [[ " ${FAILED[*]} " == *" smoke "* ]] || FAILED+=("smoke")
  else
    echo "smoke NOT RUN (no model meta dir)"; FAILED+=("smoke_not_run")
  fi
fi
if [ -n "${TRACE_DIR:-}" ]; then
  step gate_quiet python3 "$HERE/gate_quiet.py" --trace-dir "$TRACE_DIR" --gate "$OUT/gate_first.json" --out "$OUT"
fi
if [ ${#FAILED[@]} -eq 0 ]; then echo API_CHECKS_OK | tee -a "$OUT/run.log"; else echo "API_CHECKS_FAILED ${FAILED[*]}" | tee -a "$OUT/run.log"; exit 1; fi
