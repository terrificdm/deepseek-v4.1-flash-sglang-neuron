# common.sh (sourced by the scripts): pinned versions and the directory layout under DSV41_ROOT.
# DSV41_ROOT must be the same path on both nodes (the compile-cache keys include source paths) and must start with
# /mnt/nvme/dsv41 (the plugin's remote runner refuses rm of absolute paths outside /mnt/nvme/dsv41* and /tmp/).
TUT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../config/versions.env
source "$TUT_DIR/config/versions.env"

DSV41_ROOT=${DSV41_ROOT:-/mnt/nvme/dsv41}
case $DSV41_ROOT in
  /mnt/nvme/dsv41*) ;;
  *) echo "ERROR: DSV41_ROOT=$DSV41_ROOT must start with /mnt/nvme/dsv41" >&2; exit 2 ;;
esac

SRC_DIR=$DSV41_ROOT/src
DSV41_REPO=$SRC_DIR/sglang-neuron            # the plugin checkout (DSV41_REPO of pd.env)
SGLANG_DIR=$SRC_DIR/sglang                   # SGLang checkout (SGLANG_SRC = $SGLANG_DIR/python)
NKILIB_DIR=$SRC_DIR/nki-library              # nki-library (NKILIB_SRC = $NKILIB_DIR/src/nkilib_src)
VENV=$DSV41_ROOT/venv                        # serving venv
NEURON_ENV=$DSV41_ROOT/env.sh                # the environment script the servers source
NIXL_OVERLAY=$DSV41_ROOT/nixl_overlay
NIXL_WHEELS=$DSV41_ROOT/nixl_wheels
HF_VENV=$DSV41_ROOT/hfvenv                   # download tool
MODEL_DIR=${MODEL_DIR:-$DSV41_ROOT/models/DeepSeek-V4.1-Flash-1214}
PF_ROOT=$DSV41_ROOT/prefill                  # prefill role directory: logs, hf/, env/recipe_pkg, caches
DEC_ROOT=$DSV41_ROOT/decode                  # decode role directory: logs, hf/, env/recipe_pkg, caches
DSV41_STORE=$DEC_ROOT/store                  # decode weight stores (~1.1 TB)
TOKEN_MAP=$PF_ROOT/engram/engram_token_map.npy
WCACHE=$PF_ROOT/wcache                       # prefill weight cache (~810 GB, built at the first start)
AGX_ROOT=$DSV41_ROOT/agentx                  # benchmark client
AGX_RUNTIME=$AGX_ROOT/runtime-$INFERENCEX_COMMIT
INFERENCEX_DIR=$AGX_ROOT/InferenceX
EVALDATA=$DSV41_ROOT/evaldata
LOG_DIR=$DSV41_ROOT/logs
RESULTS_DIR=$DSV41_ROOT/results
PD_DIR=$DSV41_REPO/tools/dsv41/pd
PD_ENV_FILE=$PD_DIR/pd.env

log() { echo "[$(date -u +%FT%TZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "run as root (sudo -i)"; }
