#!/bin/bash
# write_pd_env.sh <prefill private IP> <decode private IP> (each node, as root): write the plugin's site settings file
# $DSV41_REPO/tools/dsv41/pd/pd.env (git-ignored; every plugin script reads it through pd/load_env.sh). Run it on both
# nodes with the same two addresses: the two files are then identical (compare the md5 it prints).
# The driver (the decode node) runs commands on both nodes as root over SSH (PD_REMOTE=ssh, PD_SSH_* = root@<IP>).
set -euo pipefail
source "$(dirname "$0")/common.sh"
need_root
PF_IP=${1:?prefill private IP}; DEC_IP=${2:?decode private IP}
for ip in "$PF_IP" "$DEC_IP"; do [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "not an IPv4 address: $ip"; done
[ -d "$PD_DIR" ] || die "$PD_DIR not found: run scripts/setup_node.sh first"
mkdir -p "$EVALDATA" "$DSV41_ROOT/devpf" "$DSV41_ROOT/testdata"
cat > "$PD_ENV_FILE" <<EOF
# pd.env: site settings of the DeepSeek-V4.1-Flash-1214 1P1D pair, written by scripts/write_pd_env.sh of the
# deepseek-v4.1-flash-sglang-neuron tutorial (format and meaning: pd.env.example in this directory). The same file on
# both nodes. Every assignment is exported to the plugin scripts and the servers (pd/load_env.sh).

# --- the two nodes (private addresses; the nodes reach each other on them over EFA)
PREFILL_IP=$PF_IP
DECODE_IP=$DEC_IP

# --- how the driver (the decode node) runs a command on a node (pd_remote.sh)
PD_REMOTE=ssh
PD_SSH_PREFILL=root@$PF_IP
PD_SSH_DECODE=root@$DEC_IP

# --- this checkout (the same path on both nodes; the compile caches are keyed by source paths)
DSV41_REPO=$DSV41_REPO

# --- software outside the plugin repository
NEURON_ENV=$NEURON_ENV
SGLANG_SRC=$SGLANG_DIR/python
NKILIB_SRC=$NKILIB_DIR/src/nkilib_src
NIXL_OVERLAY=$NIXL_OVERLAY

# --- the model and node-local data
MODEL_DIR=$MODEL_DIR
DSV41_HF_INFERENCE=$MODEL_DIR/inference
DSV41_REF=$DSV41_REPO/tools/dsv41/ref
DSV41_STORE=$DSV41_STORE
DSV41CP_ENGRAM_TOKEN_MAP=$TOKEN_MAP
DSV41PF_WCACHE=$WCACHE
PF_ROOT=$PF_ROOT
DEC_ROOT=$DEC_ROOT
# compile caches: the defaults \$PF_ROOT/cache_clean (prefill) and \$DEC_ROOT/cache/serve_clean (decode)

# --- server flags appended to the prefill and the decode SGLang command lines (serve_pd.sh): structured tool calls
# (message.tool_calls) and reasoning text in message.reasoning_content
EXTRA="$SERVER_EXTRA_FLAGS"

# --- test settings of the plugin's tools (only the accuracy suite is used by this tutorial)
EVALDATA=$EVALDATA
AGENTX_BENCH=$AGX_ROOT
DEVPF=$DSV41_ROOT/devpf
DSV41_TESTDATA=$DSV41_ROOT/testdata
EOF
log "wrote $PD_ENV_FILE (md5 $(md5sum < "$PD_ENV_FILE" | cut -c1-32))"
grep -n '<' "$PD_ENV_FILE" && die "a placeholder is left in $PD_ENV_FILE" || true
bash -c "source '$PD_DIR/node_env.sh' prefill && source '$PD_DIR/node_env.sh' decode && echo PD_ENV_OK"
