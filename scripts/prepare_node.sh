#!/bin/bash
# prepare_node.sh prefill|decode (on that node, as root, after the download and scripts/write_pd_env.sh): the
# node-local data built from the checkpoint. Nothing built here leaves the node.
#   both     the checkpoint's own chat_template.jinja into $PF_ROOT/hf/ and $DEC_ROOT/hf/
#   prefill  the Engram token map (the plugin's pd/build_token_map.sh, ~1 min), md5 checked
#   decode   the decode weight stores (the plugin's pd/build_stores.sh: ~20-25 min, ~1.1 TB, ends STORE_TS_DONE; the
#            FP4 -> E4M3 expert conversion raises if it is not exact), then the same token map into the store
#            directory (the decode reads $DSV41_STORE/engram_token_map.npy), then the page cache dropped
# Ends with PREPARE_OK <role>. Log: $DSV41_ROOT/logs/prepare_<role>.log
set -euo pipefail
source "$(dirname "$0")/common.sh"
need_root
ROLE=${1:?prefill or decode}
[ -f "$PD_ENV_FILE" ] || die "$PD_ENV_FILE not found: run scripts/write_pd_env.sh first"
python3 "$TUT_DIR/scripts/verify_model.py" "$MODEL_DIR" > /dev/null || die "$MODEL_DIR does not match config/model.lock.json"
mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG_DIR/prepare_$ROLE.log") 2>&1

for R in "$PF_ROOT" "$DEC_ROOT"; do
  mkdir -p "$R/hf"; cp "$MODEL_DIR/chat_template.jinja" "$R/hf/chat_template.jinja"
done
log "chat template: $(md5sum < "$MODEL_DIR/chat_template.jinja" | cut -c1-8) in $PF_ROOT/hf and $DEC_ROOT/hf"

check_map() {  # file
  local m; m=$(md5sum < "$1" | cut -c1-32)
  [ "$m" = "$EXPECT_TOKEN_MAP_MD5" ] || die "token map $1 md5 $m != $EXPECT_TOKEN_MAP_MD5"
  log "token map $1 md5 $m"
}
cd "$PD_DIR"
case $ROLE in
  prefill)
    log "token map (build_token_map.sh)"
    bash build_token_map.sh 2>&1 | tail -2
    check_map "$TOKEN_MAP" ;;
  decode)
    log "stores (build_stores.sh -> $DSV41_STORE; ~20-25 min)"
    sync; echo 1 > /proc/sys/vm/drop_caches
    bash build_stores.sh > "$LOG_DIR/build_stores.log" 2>&1 || { tail -5 "$LOG_DIR/build_stores.log"; die "build_stores.sh failed"; }
    tail -7 "$LOG_DIR/build_stores.log"
    grep -q "^EXIT=0" "$LOG_DIR/build_stores.log" || die "build_stores.sh did not end with EXIT=0"
    grep -q STORE_TS_DONE "$LOG_DIR/build_stores.log" || die "no STORE_TS_DONE in $LOG_DIR/build_stores.log"
    log "token map into the store directory"
    PD_ENV_KEEP=DSV41CP_ENGRAM_TOKEN_MAP DSV41CP_ENGRAM_TOKEN_MAP=$DSV41_STORE/engram_token_map.npy \
      bash build_token_map.sh 2>&1 | tail -2
    check_map "$DSV41_STORE/engram_token_map.npy"
    # the store build leaves ~1 TB in the page cache; without this the decode can fail at start with
    # "Failed to allocate HOST memory"
    sync; echo 1 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory ;;
  *) die "role: prefill | decode" ;;
esac
log "PREPARE_OK $ROLE"
