#!/bin/bash
# setup_image.sh <phase> (inside `docker build`, as root): the container counterpart of scripts/setup_node.sh. It
# installs the same software, at the same pins (config/versions.env) and the same paths under DSV41_ROOT, as README
# Step 3 and "Layer 1: Apply the patches" do on a DLAMI node, on top of the Neuron torch-neuronx DLC.
#   sources  1. qingzwang/sglang-neuron at the pinned commit (full clone, branch checked) and SGLang at its commit
#   venv     2. the serving venv: the plugin's own scripts/setup_sglang_main_env.sh, unmodified, over the DLC's python
#            3. torch 2.14.0+cu130 (with its nvidia-* / cuda-* wheels), triton 3.8.0, py-spy into the venv
#            4. the environment script NEURON_ENV ($DSV41_ROOT/env.sh) and the version check
#   kernels  5. nki-library at the plugin's pinned commit + patch (the plugin's third_party/fetch_nkilib.sh)
#            6. the NIXL overlay (the plugin's tools/build_nixl.sh: NIXL 075b2397 + 9 patches, without etcd)
#   finish   7. deepseek-recipe into both role directories
#            8. the code check (the plugin's verify/install_clean.sh, LC_ALL=C) and its package hashes
#            9. layer 1: scripts/apply_patches.sh layer1 (git am of patches/layer1, tree check, then set_api.sh on:
#               the openai 2.8.0 wheel by sha256 into $DSV41_ROOT/openai_pkg); pd.env is written with placeholder
#               addresses only for this step and removed afterwards (the pods write their own at start)
#           10. the image record /opt/dsv41-image/versions.txt
# Differences from setup_node.sh, all caused by the container base (the plugin's setup script is written for it):
#   - the base python is the DLC's system python (/usr/local/bin/python3, Python 3.14) that has torch-neuronx, so the
#     plugin's setup script runs as published; setup_node.sh's extra .pth line for the DLAMI's SDK venv is not needed;
#   - the DLC sets PIP_CONSTRAINT=/etc/pip/constraints.txt (torch==2.14.0+cpu) for its system python; the venv's own
#     torch 2.14.0+cu130 needs that constraint off for the venv installs (the DLC's system torch stays unchanged and
#     is checked below);
#   - no apt step: the DLC already has build-essential, git and patchelf;
#   - `docker build` has no Neuron device, and importing torch_neuronx needs one (it asks the runtime for the instance
#     type), so the build phases run with TORCH_DEVICE_BACKEND_AUTOLOAD=0 (torch does not load torch_neuronx) and
#     check torch_neuronx by its package metadata and location; the phase `check` runs setup_node.sh's import check
#     (torch_neuronx imported) in the finished image on a trn2 host (build_push.sh check, one NeuronCore).
# The Neuron packages are checked against the same EXPECT_* values of config/versions.env as on the DLAMI.
set -euo pipefail
PHASE=${1:?usage: setup_image.sh sources|venv|kernels|finish|check}
TUT=/opt/dsv41-tutorial
source "$TUT/scripts/common.sh"
need_root
export PIP_CONSTRAINT= PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
SYS_PY=/usr/local/bin/python3
REC=/opt/dsv41-image
if [ "$PHASE" != check ]; then
  export TORCH_DEVICE_BACKEND_AUTOLOAD=0
  mkdir -p "$LOG_DIR" "$SRC_DIR" "$PF_ROOT" "$DEC_ROOT" "$REC"
  exec > >(tee -a "$REC/setup_image.log") 2>&1
fi
[ -x $SYS_PY ] || die "$SYS_PY not found: the base must be the Neuron torch-neuronx DLC"

sys_check() {  # the DLC's own Neuron packages, as config/versions.env pins them
  NEURON_RT_VISIBLE_CORES=0 TORCH_DEVICE_BACKEND_AUTOLOAD=0 $SYS_PY - <<EOF
import importlib.metadata as m
v = dict(torch=m.version("torch"), torch_neuronx=m.version("torch-neuronx"),
         neuronx_cc=m.version("neuronx-cc").split("+")[0], nki=m.version("nki").split("+")[0])
print("  DLC python: " + " ".join(f"{k} {x}" for k, x in v.items()))
want = dict(torch_neuronx="$EXPECT_TORCH_NEURONX", neuronx_cc="$EXPECT_NEURONX_CC", nki="$EXPECT_NKI")
bad = [f"{k} {v[k]} != {w}" for k, w in want.items() if v[k] != w]
assert v["torch"].startswith("${TORCH_VERSION%%+*}+"), v["torch"]
assert not bad, "; ".join(bad)
EOF
  local rt; rt=$(dpkg-query -W -f='${Version}' aws-neuronx-runtime-lib)
  [ "${rt%%-*}" = "$EXPECT_RUNTIME_LIB" ] || die "aws-neuronx-runtime-lib $rt != $EXPECT_RUNTIME_LIB"
  echo "  aws-neuronx-runtime-lib $rt"
}

case $PHASE in
sources)
  log "0. DLC Neuron packages"
  sys_check
  log "1. sources"
  clone() {  # url dir commit
    if [ ! -d "$2/.git" ]; then git clone -q "$1" "$2"; fi
    git -C "$2" checkout -q "$3"
    [ "$(git -C "$2" rev-parse HEAD)" = "$3" ] || die "$2 is not at $3"
    [ -z "$(git -C "$2" status --porcelain --untracked-files=no)" ] || die "$2 has modified tracked files"
    echo "  $2 @ $(git -C "$2" log -1 --format='%h %ad' --date=short)"
  }
  clone "$SGLANG_NEURON_URL" "$DSV41_REPO" "$SGLANG_NEURON_COMMIT"
  git -C "$DSV41_REPO" branch -r --contains "$SGLANG_NEURON_COMMIT" | grep -q "origin/$SGLANG_NEURON_BRANCH" \
    || die "commit $SGLANG_NEURON_COMMIT is not on origin/$SGLANG_NEURON_BRANCH"
  clone "$SGLANG_URL" "$SGLANG_DIR" "$SGLANG_COMMIT" ;;

venv)
  log "2. serving venv $VENV"
  [ ! -e "$VENV" ] || die "$VENV exists"
  NEURON_RT_VISIBLE_CORES=0 PYTHON=$SYS_PY bash "$DSV41_REPO/scripts/setup_sglang_main_env.sh" "$VENV" "$SGLANG_DIR"
  log "3. torch $TORCH_VERSION, triton $TRITON_VERSION, py-spy $PYSPY_VERSION"
  # The NIXL hand-off hook of SGLang's PD code is selected from torch.version.cuda; it is None on the DLC's +cpu torch
  # and the prefill server then fails at start. SGLang imports triton at module level. Neither package computes on
  # trn2: the model runs on the NeuronCores through torch-neuronx.
  $VENV/bin/pip install -q "torch==$TORCH_VERSION" --index-url "$TORCH_INDEX_URL" --extra-index-url https://pypi.org/simple
  $VENV/bin/pip install -q "triton==$TRITON_VERSION" "py-spy==$PYSPY_VERSION"
  touch "$VENV/.dsv41_setup_ok"

  log "4. NEURON_ENV $NEURON_ENV"
  # the DLC's neuronx-cc is in /usr/local/bin (its system python), after the serving venv on PATH
  cat > "$NEURON_ENV" <<EOS
# NEURON_ENV: the serving venv over the Neuron DLC's system python (torch-neuronx, neuronx-cc, nki)
export PATH=$VENV/bin:/usr/local/bin:/opt/aws/neuron/bin:/opt/amazon/efa/bin:\$PATH
export VIRTUAL_ENV=$VENV
export SGLANG_PLATFORM=neuron
EOS
  # shellcheck disable=SC1090
  source "$NEURON_ENV"
  command -v neuronx-cc > /dev/null || die "neuronx-cc not on PATH after sourcing $NEURON_ENV"
  python - <<EOF
import importlib.util, torch, triton, importlib.metadata as m
v = dict(torch=torch.__version__, cuda=torch.version.cuda, torch_neuronx=m.version("torch-neuronx"),
         neuronx_cc=m.version("neuronx-cc").split("+")[0], nki=m.version("nki").split("+")[0], triton=triton.__version__)
print("  " + " ".join(f"{k} {x}" for k, x in v.items()))
class torch_neuronx: __file__ = importlib.util.find_spec("torch_neuronx").origin   # located, not imported (no device)
print("  torch_neuronx from", torch_neuronx.__file__)
want = dict(torch="$TORCH_VERSION", torch_neuronx="$EXPECT_TORCH_NEURONX", neuronx_cc="$EXPECT_NEURONX_CC",
            nki="$EXPECT_NKI", triton="$TRITON_VERSION")
bad = [f"{k} {v[k]} != {w}" for k, w in want.items() if v[k] != w]
assert v["cuda"], "torch.version.cuda is None: the +cpu torch is first on the path"
assert not torch_neuronx.__file__.startswith("$VENV/"), "pip replaced torch-neuronx in the serving venv"
assert not bad, "; ".join(bad)
EOF
  sys_check ;;

kernels)
  # shellcheck disable=SC1090
  source "$NEURON_ENV"
  log "5. nki-library $NKILIB_DIR"
  OUT=$(bash "$DSV41_REPO/tools/dsv41/third_party/fetch_nkilib.sh" "$NKILIB_DIR" | tail -1)
  echo "  $OUT"
  [[ "$OUT" == "NKILIB_OK $NKILIB_DIR/src/nkilib_src $EXPECT_NKILIB_COMMIT patched"* ]] || die "fetch_nkilib.sh: $OUT"
  log "6. NIXL overlay $NIXL_OVERLAY"
  [ ! -e "$NIXL_OVERLAY" ] || die "$NIXL_OVERLAY exists"
  mkdir -p "$NIXL_WHEELS"
  # build tools and the meta wheel pinned (with hashes) in build_nixl.sh
  sed -n '/^TOOL_WHEELS="/,/"$/p' "$DSV41_REPO/tools/build_nixl.sh" | sed 's/^TOOL_WHEELS="//; s/"$//' > "$NIXL_WHEELS/req.txt"
  grep '^META_WHEEL=' "$DSV41_REPO/tools/build_nixl.sh" | sed 's/^META_WHEEL="//; s/"$//' >> "$NIXL_WHEELS/req.txt"
  python -m pip download -q --no-deps --require-hashes -r "$NIXL_WHEELS/req.txt" -d "$NIXL_WHEELS"
  NIXL_WHEELS=$NIXL_WHEELS bash "$DSV41_REPO/tools/build_nixl.sh" "$NIXL_OVERLAY" | tail -1
  [ -d "$NIXL_OVERLAY/nixl" ] || die "no nixl package in $NIXL_OVERLAY" ;;

finish)
  # shellcheck disable=SC1090
  source "$NEURON_ENV"
  log "7. deepseek-recipe $DEEPSEEK_RECIPE_VERSION"
  for R in "$PF_ROOT" "$DEC_ROOT"; do
    mkdir -p "$R/env"
    [ -d "$R/env/recipe_pkg/deepseek_recipe" ] || \
      python -m pip install -q --no-deps --target "$R/env/recipe_pkg" "deepseek-recipe==$DEEPSEEK_RECIPE_VERSION"
    ls -d "$R/env/recipe_pkg/deepseek_recipe-$DEEPSEEK_RECIPE_VERSION.dist-info" > /dev/null || die "deepseek-recipe in $R/env/recipe_pkg"
    echo "  $R/env/recipe_pkg"
  done

  log "8. code check of $DSV41_REPO (install_clean.sh into a scratch directory)"
  CHK=$DSV41_ROOT/install_check
  rm -rf "$CHK"
  OUT=$(LC_ALL=C bash "$DSV41_REPO/tools/dsv41/verify/install_clean.sh" "$DSV41_REPO" "$CHK") || { echo "$OUT"; die "install_clean.sh failed"; }
  rm -rf "$CHK"
  echo "$OUT" | head -2 | sed 's/^/  /'
  echo "$OUT" | grep -q "^INSTALL_OK .* rev ${SGLANG_NEURON_COMMIT:0:7}:" || die "install_clean.sh did not report INSTALL_OK"
  GOT=$(echo "$OUT" | grep -o 'dsv41cp [0-9a-f]* dsv41pf [0-9a-f]* dsv41gk [0-9a-f]* dsv41serve [0-9a-f]*')
  [ "$GOT" = "$EXPECT_PKG_HASHES" ] || die "package hashes '$GOT' != '$EXPECT_PKG_HASHES'"
  log "SETUP_NODE_OK (container)"

  log "9. layer 1 (apply_patches.sh layer1; pd.env with placeholder addresses for this step only)"
  bash "$TUT/scripts/write_pd_env.sh" 127.0.0.1 127.0.0.1 | tail -2
  bash "$TUT/scripts/apply_patches.sh" layer1
  bash "$TUT/scripts/apply_patches.sh" --status
  rm -f "$PD_ENV_FILE"
  # the pods' pd.env, their logs, results and node-local data are not part of the image
  rm -rf "$LOG_DIR"/* "$RESULTS_DIR"

  log "10. image record $REC/versions.txt"
  source "$TUT/patches/layer1/layer.env"
  {
    echo "tutorial_commit=${TUTORIAL_COMMIT:-unknown}"
    echo "base_image=${BASE_IMAGE:-unknown}"
    echo "dsv41_root=$DSV41_ROOT"
    echo "sglang_neuron=$(git -C "$DSV41_REPO" rev-parse HEAD) branch $(git -C "$DSV41_REPO" rev-parse --abbrev-ref HEAD) tree $(git -C "$DSV41_REPO" rev-parse 'HEAD^{tree}') (layer1 tree $LAYER_TREE, base $LAYER_BASE_COMMIT)"
    echo "sglang=$(git -C "$SGLANG_DIR" rev-parse HEAD)"
    echo "nki_library=$(git -C "$NKILIB_DIR" rev-parse HEAD) patched"
    echo "package_hashes=$GOT"
    echo "openai_pkg=$(cat "$DSV41_ROOT/openai_pkg/openai/_version.py" | grep -o '"[0-9.]*"' | head -1) sha256 $OPENAI_WHEEL_SHA256"
    echo "os=$(. /etc/os-release; echo "$PRETTY_NAME"), glibc $(ldd --version | head -1 | awk '{print $NF}'), python $($SYS_PY -V | cut -d' ' -f2)"
    echo "efa_installer=$(head -1 /opt/amazon/efa_installed_packages | awk '{print $NF}') libfabric $(dpkg-query -W -f='${Version}' libfabric1-aws)"
    for p in aws-neuronx-runtime-lib aws-neuronx-collectives aws-neuronx-tools; do echo "$p=$(dpkg-query -W -f='${Version}' $p)"; done
    python - <<'EOF'
import importlib.metadata as m
for p in ("torch", "torch-neuronx", "neuronx-cc", "nki", "triton", "py-spy", "transformers", "sglang-neuron"):
    try:
        print(f"{p}={m.version(p)}")
    except m.PackageNotFoundError:
        print(f"{p}=not installed")
EOF
    echo "--- serving venv (pip freeze)"
    PIP_CONSTRAINT= "$VENV/bin/pip" freeze --all 2>/dev/null
  } > "$REC/versions.txt"
  head -14 "$REC/versions.txt" | sed 's/^/  /'
  log "SETUP_IMAGE_OK" ;;

check)
  # setup_node.sh's step-4 check in the finished image, with torch_neuronx imported (needs one Neuron device)
  # shellcheck disable=SC1090
  source "$NEURON_ENV"
  NEURON_RT_VISIBLE_CORES=${NEURON_RT_VISIBLE_CORES:-0} python - <<EOF
import torch, torch_neuronx, triton, importlib.metadata as m
v = dict(torch=torch.__version__, cuda=torch.version.cuda, torch_neuronx=m.version("torch-neuronx"),
         neuronx_cc=m.version("neuronx-cc").split("+")[0], nki=m.version("nki").split("+")[0], triton=triton.__version__)
print("  " + " ".join(f"{k} {x}" for k, x in v.items()))
print("  torch_neuronx from", torch_neuronx.__file__)
want = dict(torch="$TORCH_VERSION", torch_neuronx="$EXPECT_TORCH_NEURONX", neuronx_cc="$EXPECT_NEURONX_CC",
            nki="$EXPECT_NKI", triton="$TRITON_VERSION")
bad = [f"{k} {v[k]} != {w}" for k, w in want.items() if v[k] != w]
assert v["cuda"], "torch.version.cuda is None: the +cpu torch is first on the path"
assert not torch_neuronx.__file__.startswith("$VENV/"), "pip replaced torch-neuronx in the serving venv"
assert not bad, "; ".join(bad)
EOF
  bash "$TUT/scripts/apply_patches.sh" --status
  log "IMAGE_CHECK_OK" ;;

*) die "phase: sources | venv | kernels | finish | check" ;;
esac
