#!/bin/bash
# setup_node.sh (each node, as root): the serving software under $DSV41_ROOT, the same paths on both nodes.
#   1. clone qingzwang/sglang-neuron at the pinned commit (full clone) and SGLang at the pinned commit
#   2. the serving venv on top of the DLAMI's Neuron SDK venv (the plugin's scripts/setup_sglang_main_env.sh)
#   3. torch 2.14.0+cu130 (with its nvidia-* / cuda-* wheels), triton 3.8.0, py-spy into the venv
#   4. the environment script NEURON_ENV ($DSV41_ROOT/env.sh)
#   5. nki-library at the plugin's pinned commit + patch (the plugin's third_party/fetch_nkilib.sh)
#   6. the NIXL overlay (the plugin's tools/build_nixl.sh)
#   7. deepseek-recipe into both role directories
#   8. a code check of the plugin checkout (the plugin's verify/install_clean.sh, LC_ALL=C)
# Each step is skipped when its result is already there; a failed step stops the script. Ends with SETUP_NODE_OK.
# About 6 minutes (mostly downloads). Log: $DSV41_ROOT/logs/setup_node.log
set -euo pipefail
source "$(dirname "$0")/common.sh"
need_root
mkdir -p "$LOG_DIR" "$SRC_DIR" "$PF_ROOT" "$DEC_ROOT"
exec > >(tee -a "$LOG_DIR/setup_node.log") 2>&1
SDK_SITE=$SDK_VENV/lib/python3.12/site-packages
[ -x $SDK_VENV/bin/python ] || die "$SDK_VENV not found: use the DLAMI '$DLAMI_NAME'"

log "1. apt packages"
DEBIAN_FRONTEND=noninteractive apt-get install -y -q patchelf build-essential git > /dev/null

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
clone "$SGLANG_URL" "$SGLANG_DIR" "$SGLANG_COMMIT"

log "2. serving venv $VENV"
if [ -e "$VENV/.dsv41_setup_ok" ]; then
  echo "  exists"
else
  [ ! -e "$VENV" ] || die "$VENV exists from an unfinished run: remove it and run this script again"
  # setup_sglang_main_env.sh is written for a container whose system python has torch-neuronx; on the DLAMI the SDK
  # is itself a venv, which a nested --system-site-packages venv does not see. A temporary copy of the script adds one
  # line after the venv is created: a .pth file that adds the SDK venv's site-packages (and processes its .pth files:
  # torch-neuronx is an editable install). The copy lives next to the original because the script locates the plugin
  # from its own path; it is removed afterwards.
  TMP_SETUP=$DSV41_REPO/scripts/.setup_sglang_main_env.dlami.sh
  trap 'rm -f "$TMP_SETUP"' EXIT
  sed 's#^"\$PY" -m venv --system-site-packages "\$VENV"$#&\necho "import site; site.addsitedir(\\"'$SDK_SITE'\\")" > "$VENV/lib/python3.12/site-packages/zz_neuron_sdk.pth"#' \
    "$DSV41_REPO/scripts/setup_sglang_main_env.sh" > "$TMP_SETUP"
  grep -q zz_neuron_sdk "$TMP_SETUP" || die "could not add the SDK .pth line to setup_sglang_main_env.sh"
  NEURON_RT_VISIBLE_CORES=0 PYTHON=$SDK_VENV/bin/python bash "$TMP_SETUP" "$VENV" "$SGLANG_DIR"
  rm -f "$TMP_SETUP"; trap - EXIT
  log "3. torch $TORCH_VERSION, triton $TRITON_VERSION, py-spy $PYSPY_VERSION"
  # The NIXL hand-off hook of SGLang's PD code is selected from torch.version.cuda; it is None on the SDK's +cpu torch
  # and the prefill server then fails at start. SGLang imports triton at module level. Neither package computes on
  # trn2: the model runs on the NeuronCores through torch-neuronx.
  $VENV/bin/pip install -q "torch==$TORCH_VERSION" --index-url "$TORCH_INDEX_URL" --extra-index-url https://pypi.org/simple
  $VENV/bin/pip install -q "triton==$TRITON_VERSION" "py-spy==$PYSPY_VERSION"
  touch "$VENV/.dsv41_setup_ok"
fi

log "4. NEURON_ENV $NEURON_ENV"
# the SDK venv's bin is on PATH after the serving venv: torch-neuronx runs neuronx-cc from there
cat > "$NEURON_ENV" <<EOS
# NEURON_ENV: the serving venv over the DLAMI's Neuron SDK venv
export PATH=$VENV/bin:$SDK_VENV/bin:/opt/aws/neuron/bin:/opt/amazon/efa/bin:\$PATH
export VIRTUAL_ENV=$VENV
export SGLANG_PLATFORM=neuron
EOS
# shellcheck disable=SC1090
source "$NEURON_ENV"
command -v neuronx-cc > /dev/null || die "neuronx-cc not on PATH after sourcing $NEURON_ENV"
NEURON_RT_VISIBLE_CORES=0 python - <<EOF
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

log "5. nki-library $NKILIB_DIR"
OUT=$(bash "$DSV41_REPO/tools/dsv41/third_party/fetch_nkilib.sh" "$NKILIB_DIR" | tail -1)
echo "  $OUT"
[[ "$OUT" == "NKILIB_OK $NKILIB_DIR/src/nkilib_src $EXPECT_NKILIB_COMMIT patched"* ]] || die "fetch_nkilib.sh: $OUT"

log "6. NIXL overlay $NIXL_OVERLAY"
if [ -d "$NIXL_OVERLAY" ]; then
  echo "  exists"
else
  mkdir -p "$NIXL_WHEELS"
  # build tools and the meta wheel pinned (with hashes) in build_nixl.sh
  sed -n '/^TOOL_WHEELS="/,/"$/p' "$DSV41_REPO/tools/build_nixl.sh" | sed 's/^TOOL_WHEELS="//; s/"$//' > "$NIXL_WHEELS/req.txt"
  grep '^META_WHEEL=' "$DSV41_REPO/tools/build_nixl.sh" | sed 's/^META_WHEEL="//; s/"$//' >> "$NIXL_WHEELS/req.txt"
  python -m pip download -q --no-deps --require-hashes -r "$NIXL_WHEELS/req.txt" -d "$NIXL_WHEELS"
  NIXL_WHEELS=$NIXL_WHEELS bash "$DSV41_REPO/tools/build_nixl.sh" "$NIXL_OVERLAY" | tail -1
fi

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
# the package hashes come from a sorted file list: LC_ALL=C makes them independent of the shell's locale
OUT=$(LC_ALL=C bash "$DSV41_REPO/tools/dsv41/verify/install_clean.sh" "$DSV41_REPO" "$CHK") || { echo "$OUT"; die "install_clean.sh failed"; }
rm -rf "$CHK"
echo "$OUT" | head -2 | sed 's/^/  /'
echo "$OUT" | grep -q "^INSTALL_OK .* rev ${SGLANG_NEURON_COMMIT:0:7}:" || die "install_clean.sh did not report INSTALL_OK"
GOT=$(echo "$OUT" | grep -o 'dsv41cp [0-9a-f]* dsv41pf [0-9a-f]* dsv41gk [0-9a-f]* dsv41serve [0-9a-f]*')
[ "$GOT" = "$EXPECT_PKG_HASHES" ] || die "package hashes '$GOT' != '$EXPECT_PKG_HASHES'"

log "SETUP_NODE_OK"
