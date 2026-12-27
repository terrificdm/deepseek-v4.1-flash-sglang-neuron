#!/bin/bash
# download_model.sh (each node, as root): DeepSeek-V4.1-Flash-1214 at the pinned revision into $MODEL_DIR
# (default $DSV41_ROOT/models/DeepSeek-V4.1-Flash-1214), then scripts/verify_model.py. About 510 GB; a few minutes at
# the bandwidth measured on trn2.48xlarge. Re-running resumes an interrupted download. The model is not gated; set
# HF_TOKEN in the environment only if Hugging Face rate-limits you (it is never printed or written to a file).
# Extra arguments are passed to verify_model.py (e.g. --sha256).
set -euo pipefail
source "$(dirname "$0")/common.sh"
need_root
mkdir -p "$MODEL_DIR" "$LOG_DIR"
if [ ! -x $HF_VENV/bin/hf ]; then
  log "download tool: $HF_VENV (huggingface_hub $HF_HUB_VERSION, hf-xet $HF_XET_VERSION)"
  /usr/bin/python3 -m venv $HF_VENV
  $HF_VENV/bin/pip install -q "huggingface_hub==$HF_HUB_VERSION" "hf-xet==$HF_XET_VERSION"
fi
log "download $MODEL_ID @ $MODEL_REVISION -> $MODEL_DIR"
HF_XET_HIGH_PERFORMANCE=1 $HF_VENV/bin/hf download "$MODEL_ID" --revision "$MODEL_REVISION" \
  --local-dir "$MODEL_DIR" --max-workers 16 > /dev/null
log "verify"
python3 "$TUT_DIR/scripts/verify_model.py" "$MODEL_DIR" "$@"
