#!/bin/bash
# set_vision.sh on|off (each node, as root): switch image input in the plugin's pd.env (written by write_pd_env.sh).
#   on   needs layer 1 (scripts/apply_patches.sh layer1). Sets
#          DSV41_VL=1                  the image path of the servers (off by default in the code)
#          DSV41_BAL_FETCH_IMAGES=1    the balancer downloads http(s) image URLs once and inlines them
#          EXTRA='--enable-multimodal --image-processor-backend pil --limit-mm-data-per-request {"image":64} <parser flags>'
#          SGLANG_WARMUP_TIMEOUT=3600  a start on empty compile caches with images on takes about 30 minutes, longer
#                                      than SGLang's default warm-up limit of 1800 s
#   off  DSV41_VL=0, DSV41_BAL_FETCH_IMAGES=0, EXTRA="<parser flags>" (the text-only server flags of layer 0), and
#        no SGLANG_WARMUP_TIMEOUT line
# Run it on both nodes with the same argument (compare the md5 it prints), then restart the pair
# (scripts/start_pd.sh <tag>). Running write_pd_env.sh again writes the text-only file of layer 0.
set -euo pipefail
source "$(dirname "$0")/common.sh"
need_root
MODE=${1:?usage: set_vision.sh on|off}
[ -f "$PD_ENV_FILE" ] || die "$PD_ENV_FILE not found: run scripts/write_pd_env.sh first"
case $MODE in
  on)
    [ -f "$DSV41_REPO/sglang_neuron/models/dsv41/dsv41vl/__init__.py" ] \
      || die "$DSV41_REPO has no image code: run scripts/apply_patches.sh layer1 first"
    VL=1; FETCH=1
    # serve_pd.sh splits EXTRA on blanks, so the JSON of --limit-mm-data-per-request has no blank
    EXTRA_LINE="EXTRA='--enable-multimodal --image-processor-backend pil --limit-mm-data-per-request {\"image\":64} $SERVER_EXTRA_FLAGS'"
    WARM_LINE="SGLANG_WARMUP_TIMEOUT=3600" ;;
  off)
    VL=0; FETCH=0
    EXTRA_LINE="EXTRA=\"$SERVER_EXTRA_FLAGS\""
    WARM_LINE= ;;
  *) die "usage: set_vision.sh on|off" ;;
esac
TMP=$(mktemp "$PD_ENV_FILE.XXXXXX")
grep -v -E '^(DSV41_VL|DSV41_BAL_FETCH_IMAGES|EXTRA|SGLANG_WARMUP_TIMEOUT)=|^# --- image input \(set_vision\.sh ' "$PD_ENV_FILE" > "$TMP"
{
  echo "# --- image input (set_vision.sh $MODE)"
  echo "DSV41_VL=$VL"
  echo "DSV41_BAL_FETCH_IMAGES=$FETCH"
  echo "$EXTRA_LINE"
  [ -z "$WARM_LINE" ] || echo "$WARM_LINE"
} >> "$TMP"
cp -p "$PD_ENV_FILE" "$PD_ENV_FILE.before_set_vision"
mv "$TMP" "$PD_ENV_FILE"
if ! bash -c "source '$PD_DIR/node_env.sh' prefill >/dev/null && source '$PD_DIR/node_env.sh' decode >/dev/null"; then
  mv "$PD_ENV_FILE.before_set_vision" "$PD_ENV_FILE"
  die "the new $PD_ENV_FILE does not load; the previous file is back"
fi
rm -f "$PD_ENV_FILE.before_set_vision"
grep -E '^(DSV41_VL|DSV41_BAL_FETCH_IMAGES|EXTRA|SGLANG_WARMUP_TIMEOUT)=' "$PD_ENV_FILE" | sed 's/^/  /'
log "VISION_$( [ "$MODE" = on ] && echo ON || echo OFF ): $PD_ENV_FILE (md5 $(md5sum < "$PD_ENV_FILE" | cut -c1-32)); restart the pair"
