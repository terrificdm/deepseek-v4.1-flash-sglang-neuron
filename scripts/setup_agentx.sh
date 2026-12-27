#!/bin/bash
# setup_agentx.sh (decode node, as root): the AgentX benchmark client, the way InferenceX bootstraps it
# (infx/bench/agentic/venv.py: a uv venv with python 3.11 and infx/bench/agentic/requirements.txt), with the
# requirements resolved as of $AGX_EXCLUDE_NEWER, and the trace dataset.
#   $INFERENCEX_DIR          InferenceX at the pinned commit (its aggregation module makes the result JSON)
#   $AGX_RUNTIME/venv        the client (agentx, aiperf); uv and its python under $AGX_RUNTIME
#   HF cache                 semianalysisai/cc-traces-weka-062126 at the pinned revision (~1.8 GB)
# Ends with SETUP_AGENTX_OK. A few minutes.
set -euo pipefail
source "$(dirname "$0")/common.sh"
need_root
mkdir -p "$AGX_RUNTIME/uv/bin" "$AGX_RUNTIME/uv-cache" "$AGX_RUNTIME/python"
if [ ! -d "$INFERENCEX_DIR/.git" ]; then git clone -q "$INFERENCEX_URL" "$INFERENCEX_DIR"; fi
git -C "$INFERENCEX_DIR" checkout -q "$INFERENCEX_COMMIT"
[ "$(git -C "$INFERENCEX_DIR" rev-parse HEAD)" = "$INFERENCEX_COMMIT" ] || die "InferenceX is not at $INFERENCEX_COMMIT"
REQ=$INFERENCEX_DIR/inferencex-e2e/infx/bench/agentic/requirements.txt
[ -f "$REQ" ] || die "$REQ not found"
cp "$REQ" "$AGX_RUNTIME/requirements.txt"
export UV_CACHE_DIR=$AGX_RUNTIME/uv-cache UV_PYTHON_INSTALL_DIR=$AGX_RUNTIME/python UV_HTTP_TIMEOUT=120 UV_HTTP_RETRIES=3
[ -x "$AGX_RUNTIME/uv/bin/uv" ] || curl -LsSf "https://astral.sh/uv/$UV_VERSION/install.sh" \
  | env UV_INSTALL_DIR="$AGX_RUNTIME/uv/bin" UV_NO_MODIFY_PATH=1 sh > /dev/null
UV=$AGX_RUNTIME/uv/bin/uv
log "$($UV --version)"
if [ ! -x "$AGX_RUNTIME/venv/bin/agentx" ]; then
  rm -rf "$AGX_RUNTIME/venv"
  $UV venv -q --python "$AGX_PYTHON" "$AGX_RUNTIME/venv"
  # pyarrow 27.0.0 (released 2026-12-21) fails on this dataset ("CAPACITY: This parser can't support a document that
  # big": one trace line is 148 MB); resolving as of the measured runs' date gives pyarrow 26.0.1
  $UV pip install -q --python "$AGX_RUNTIME/venv/bin/python" --no-config --exclude-newer "$AGX_EXCLUDE_NEWER" \
    -r "$AGX_RUNTIME/requirements.txt"
fi
FREEZE=$($UV pip freeze --python "$AGX_RUNTIME/venv/bin/python")
for p in $EXPECT_AGX_PKGS; do
  echo "$FREEZE" | grep -qixF "$p" || die "$p not installed in $AGX_RUNTIME/venv (got: $(echo "$FREEZE" | grep -i "^${p%%==*}==" || echo none))"
done
n=$(diff <(echo "$FREEZE" | tr A-Z a-z | sort) <(grep -v '^#' "$TUT_DIR/requirements/agentx-client-freeze.txt" | tr A-Z a-z | sort) | grep -c '^[<>]' || true)
log "client packages: $EXPECT_AGX_PKGS; $n lines differ from requirements/agentx-client-freeze.txt"
log "dataset $AGX_DATASET @ $AGX_DATASET_REVISION"
"$AGX_RUNTIME/venv/bin/hf" download --repo-type dataset "$AGX_DATASET" --revision "$AGX_DATASET_REVISION" > /dev/null
log "SETUP_AGENTX_OK $AGX_RUNTIME/venv/bin/agentx"
