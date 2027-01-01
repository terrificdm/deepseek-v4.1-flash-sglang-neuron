#!/bin/bash
# smoke_baremetal.sh <command> (on a trn2 host with docker, as root): run the serving image as a real 1P1D pair on two
# plain trn2 hosts before moving to EKS. The containers use host networking and get the 16 Neuron devices and the 16
# EFA devices passed in (no --privileged; only the IPC_LOCK capability, as the EKS pods). KV moves over EFA (NIXL,
# LIBFABRIC backend). The servers start exactly as on the DLAMI: the tutorial's write_pd_env.sh <prefill IP>
# <decode IP>, set_api.sh on, set_vision.sh, then the plugin's serve_pd.sh <role>.
#
#   prepare prefill|decode             one-shot container: the role's derived data (../manifests/pd-start.sh prepare:
#                                      prefill the Engram token map, ~1 min; decode the weight stores, ~25 min)
#   serve prefill|decode <PF IP> <DEC IP>   the server container dsv41-<role>, detached (prefill :30000 and bootstrap
#                                      :8998 on the prefill host, decode :30001 on the decode host)
#   balancer <PF IP> <DEC IP>          the balancer container dsv41-balancer on the decode host (:8000)
#   ready <PF IP>                      on the decode host: wait for /health 200 on the prefill, the decode and the
#                                      balancer, then the warm-up of the plugin's fresh_pd.sh (3 chat requests in a row,
#                                      and with images on its vl_perf.py --startup); ends READY <UTC time>
#   stop                               stop and remove this host's containers (their logs are kept in $DATA/logs)
#
# Environment:
#   IMAGE      the image by digest (<repository URI>@sha256:...); pull it first (docker pull)
#   DATA       host directory for the node-local data (default /mnt/nvme/dsv41-data); created per subdirectory
#   MODEL_HOST_DIR  the checkpoint on the host (default $DATA/models/DeepSeek-V4.1-Flash-1214), mounted read-only
#   VISION     on|off (default on)
#   READY_MIN  minutes to wait in `ready` (default 120; a first start on empty compile caches took 31-36 min, plus the
#              prefill's weight cache on a new disk)
# The host needs vm.max_map_count=1048576 (scripts/setup_host.sh or the trn2 launch template user data). Deep CPU idle
# states are left as the host has them (serve_pd.sh runs with DSV41_CSTATE_OFF=0, as in the pods).
set -euo pipefail
CMD=${1:?prepare|serve|balancer|ready|stop}
HERE=$(cd "$(dirname "$0")" && pwd)
PD_START=$HERE/../manifests/pd-start.sh
DATA=${DATA:-/mnt/nvme/dsv41-data}
MODEL_NAME=DeepSeek-V4.1-Flash-1214
MODEL_HOST_DIR=${MODEL_HOST_DIR:-$DATA/models/$MODEL_NAME}
VISION=${VISION:-on}
R=/mnt/nvme/dsv41                  # DSV41_ROOT in the image
log() { echo "[$(date -u +%FT%TZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
ip_ok() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "not an IPv4 address: $1"; }

mounts() {  # role -> -v options: the model read-only, then the node data one subdirectory at a time (never $R itself)
  local role=$1 p
  echo "-v $MODEL_HOST_DIR:$R/models/$MODEL_NAME:ro -v $DATA/logs:$R/logs -v $PD_START:/scripts/pd-start.sh:ro"
  if [ "$role" = prefill ]; then for p in wcache engram cache_clean logs tmp; do echo "-v $DATA/prefill/$p:$R/prefill/$p"; done
  elif [ "$role" = decode ]; then for p in store cache logs tmp; do echo "-v $DATA/decode/$p:$R/decode/$p"; done
  fi
}
mkdirs() {
  mkdir -p "$DATA/logs" "$DATA"/prefill/{wcache,engram,cache_clean,logs,tmp} "$DATA"/decode/{store,cache,logs,tmp}
  [ -f "$MODEL_HOST_DIR/config.json" ] || die "no checkpoint at MODEL_HOST_DIR=$MODEL_HOST_DIR"
}
devices() {  # the 16 Neuron devices and the EFA (uverbs) devices of this host
  local d n=0 e=0
  for d in /dev/neuron[0-9]*; do echo "--device $d"; n=$((n + 1)); done
  for d in /dev/infiniband/uverbs[0-9]*; do echo "--device $d"; e=$((e + 1)); done
  [ $n = 16 ] || die "$n Neuron devices on this host (expected 16)"
  [ $e -ge 1 ] || die "no EFA devices under /dev/infiniband"
}
# the security settings of the EKS pods: no privilege, all capabilities dropped but IPC_LOCK (locked memory for EFA
# and Neuron DMA); locked memory unlimited; /dev/shm as the pods' memory emptyDir
SEC="--cap-drop ALL --cap-add IPC_LOCK --security-opt no-new-privileges --ulimit memlock=-1:-1 --shm-size 256g"
# the start of every server container: the tutorial's pd.env sequence (README Step 5 + layer 1), the chat template,
# the tokenizer digest of fresh_pd.sh (VL_TOKCHECK <role> <digest>), then serve_pd.sh <role>
START='set -eo pipefail; cd /opt/dsv41-tutorial; source scripts/common.sh
bash scripts/write_pd_env.sh "$PF_IP" "$DEC_IP" | tail -1
bash scripts/set_api.sh on | tail -1
bash scripts/set_vision.sh "$VISION" | tail -1
if [ "$ROLE" != balancer ]; then
  python3 scripts/verify_model.py "$MODEL_DIR" | tail -1
  for d in "$PF_ROOT" "$DEC_ROOT"; do mkdir -p "$d/hf" "$d/logs" "$d/tmp"; cp "$MODEL_DIR/chat_template.jinja" "$d/hf/"; done
  if grep -q "^DSV41_VL=1" "$PD_ENV_FILE"; then
    t=$(bash -c "source $PD_DIR/node_env.sh $ROLE >/dev/null 2>&1; nice -n 19 python3 -B $DSV41_REPO/tools/dsv41/vision/vl_tokcheck.py --digest" | grep -a "^VL_TOKCHECK " | tail -1)
    [ -n "$t" ] || { echo "ERROR: vl_tokcheck"; exit 1; }
    echo "VL_TOKCHECK $ROLE ${t#VL_TOKCHECK }"
  fi
fi
export DSV41_CSTATE_OFF=0
exec bash "$PD_DIR/serve_pd.sh" "$ROLE"'

case $CMD in
  prepare)
    ROLE=${2:?prefill or decode}; : "${IMAGE:?IMAGE=<repository URI>@sha256:...}"; mkdirs
    devices > /dev/null
    HOST_IP=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
    log "prepare $ROLE ($IMAGE)"
    # shellcheck disable=SC2046
    docker run --rm --name "dsv41-prepare-$ROLE" --network host $SEC $(devices) $(mounts "$ROLE") \
      -e POD_IP="$HOST_IP" -e VISION="$VISION" --entrypoint /bin/bash "$IMAGE" /scripts/pd-start.sh prepare "$ROLE" \
      2>&1 | tee "$DATA/logs/prepare_$ROLE.log"
    grep -q "PREPARE_OK $ROLE" "$DATA/logs/prepare_$ROLE.log" || die "prepare $ROLE failed" ;;
  serve|balancer)
    if [ "$CMD" = serve ]; then ROLE=${2:?prefill or decode}; shift 2; else ROLE=balancer; shift 1; fi
    PF_IP=${1:?prefill IP}; DEC_IP=${2:?decode IP}; ip_ok "$PF_IP"; ip_ok "$DEC_IP"
    : "${IMAGE:?IMAGE=<repository URI>@sha256:...}"; mkdirs
    if [ "$ROLE" = balancer ]; then
      OPTS="--cap-drop ALL --security-opt no-new-privileges"   # the balancer needs no device and no capability
    else
      devices > /dev/null
      OPTS="$SEC $(devices) -e SGLANG_WARMUP_TIMEOUT=3600"
    fi
    log "start dsv41-$ROLE ($IMAGE; prefill $PF_IP, decode $DEC_IP, vision $VISION)"
    # shellcheck disable=SC2046,SC2086
    docker run -d --name "dsv41-$ROLE" --network host $OPTS $(mounts "$ROLE") \
      -e ROLE="$ROLE" -e PF_IP="$PF_IP" -e DEC_IP="$DEC_IP" -e VISION="$VISION" \
      --entrypoint /bin/bash "$IMAGE" -c "$START" ;;
  ready)
    PF_IP=${2:?prefill IP}; ip_ok "$PF_IP"
    h() { curl -s -m 5 -o /dev/null -w "%{http_code}" "$1/health" || true; }
    for _ in $(seq $(( ${READY_MIN:-120} * 3 ))); do
      [ "$(h "http://$PF_IP:30000")$(h http://127.0.0.1:30001)$(h http://127.0.0.1:8000)" = 200200200 ] && break
      for c in dsv41-prefill dsv41-decode dsv41-balancer; do
        s=$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null || true)
        [ -z "$s" ] || [ "$s" = running ] || die "$c is $s"
      done
      sleep 20
    done
    [ "$(h "http://$PF_IP:30000")$(h http://127.0.0.1:30001)$(h http://127.0.0.1:8000)" = 200200200 ] || die "not healthy after ${READY_MIN:-120} min"
    log "healthy; warm-up (fresh_pd.sh)"
    ok=0
    for i in $(seq 12); do
      r=$(curl -s -m 180 http://127.0.0.1:8000/v1/chat/completions -H "Content-Type: application/json" \
        -d '{"model":"deepseek-ai/DeepSeek-V4.1-Flash","messages":[{"role":"user","content":"What is the capital of France?"}],"max_tokens":4}' || true)
      if echo "$r" | grep -q '"completion_tokens":[1-9]'; then ok=$((ok + 1)); [ $ok -ge 3 ] && break
      else ok=0; echo "  warm-up request $i failed: ${r:0:200}"; fi
    done
    [ $ok -ge 3 ] || die "warm-up did not settle"
    if docker exec dsv41-decode grep -q '^DSV41_VL=1' $R/src/sglang-neuron/tools/dsv41/pd/pd.env; then
      docker exec dsv41-decode bash -c "source $R/src/sglang-neuron/tools/dsv41/pd/node_env.sh decode >/dev/null 2>&1; \
        python3 -B $R/src/sglang-neuron/tools/dsv41/vision/vl_perf.py --startup --url http://127.0.0.1:8000 --tag smoke" \
        || die "vl_perf.py --startup failed"
    fi
    log "READY $(date -u +%FT%TZ)" ;;
  stop)
    for c in dsv41-balancer dsv41-decode dsv41-prefill; do
      docker inspect "$c" > /dev/null 2>&1 || continue
      docker logs "$c" > "$DATA/logs/container_$c.log" 2>&1 || true
      docker stop -t 120 "$c" > /dev/null && docker rm "$c" > /dev/null && log "stopped $c (log $DATA/logs/container_$c.log)"
    done ;;
  *) die "usage: smoke_baremetal.sh prepare|serve|balancer|ready|stop" ;;
esac
