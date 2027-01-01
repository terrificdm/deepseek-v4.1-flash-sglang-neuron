#!/bin/bash
# apply_patches.sh layer1 [--code-only] | --revert | --status (each node, as root, with the pair stopped): put the plugin
# checkout $DSV41_REPO on a version layer of this tutorial (README, "Version layers").
#   layer1     checks that the checkout's tree is the layer's base tree (LAYER_BASE_TREE of patches/layer1/layer.env)
#              and that no tracked file is modified, creates the local branch tutorial/layer1 there and applies the
#              patches listed in patches/layer1/series with git am, then checks that the resulting tree is LAYER_TREE
#              (the tested code), then runs scripts/set_api.sh on (the two new endpoints are on once the patches are
#              applied). Ends with APPLY_OK layer1. Already applied (the tree is LAYER_TREE): prints APPLY_OK, changes
#              no code and still runs set_api.sh on (it changes nothing when already on).
#   --code-only  only the git am part: no set_api.sh, no root needed; DSV41_REPO given in the environment is used
#              as the checkout (for checking the patches on a scratch clone).
#   --revert   back to layer 0: runs scripts/set_api.sh off, then checks out the plugin commit of config/versions.env
#              (detached, as setup_node.sh left it).
#   --status   prints the layer the checkout is on.
# Run it on both nodes (the same path on both). pd.env is git-ignored; scripts/set_vision.sh switches image input on
# or off (off by default), scripts/set_api.sh the two new endpoints. Changing the code makes the next start compile
# the changed programs again.
set -euo pipefail
REPO_GIVEN=${DSV41_REPO:-}
source "$(dirname "$0")/common.sh"
ARG=${1:?usage: apply_patches.sh layer1 [--code-only] | --revert | --status}
CODE_ONLY=0; [ "${2:-}" = --code-only ] && CODE_ONLY=1
if [ $CODE_ONLY = 1 ]; then [ -n "$REPO_GIVEN" ] && DSV41_REPO=$REPO_GIVEN; else need_root; fi
[ -d "$DSV41_REPO/.git" ] || die "$DSV41_REPO not found: run scripts/setup_node.sh first"
G() { git -C "$DSV41_REPO" "$@"; }
tree() { G rev-parse 'HEAD^{tree}'; }

layer_of_tree() {  # prints the layer name of the current tree, or "unknown"
  local t; t=$(tree)
  [ "$(git -C "$DSV41_REPO" rev-parse "$SGLANG_NEURON_COMMIT^{tree}")" = "$t" ] && { echo "00-text (plugin $SGLANG_NEURON_COMMIT)"; return; }
  for e in "$TUT_DIR"/patches/*/layer.env; do
    [ -f "$e" ] || continue
    if [ "$(LAYER_TREE=; source "$e"; echo "$LAYER_TREE")" = "$t" ]; then (source "$e"; echo "$LAYER_NAME"); return; fi
  done
  echo unknown
}

case $ARG in
  --status)
    echo "$DSV41_REPO: HEAD $(G rev-parse --short HEAD), tree $(tree), layer $(layer_of_tree)"
    if [ -n "$(G status --porcelain --untracked-files=no)" ]; then
      echo "  modified tracked files:"; G status --short --untracked-files=no
    fi
    exit 0 ;;
  --revert)
    pgrep -f 'sglang.launch_server|disaggregation.balancer' > /dev/null && die "servers run on this node: stop the pair first (scripts/stop_pd.sh)"
    [ -z "$(G status --porcelain --untracked-files=no)" ] || die "$DSV41_REPO has modified tracked files"
    bash "$TUT_DIR/scripts/set_api.sh" off || die "scripts/set_api.sh off failed; the checkout is unchanged"
    G checkout -q "$SGLANG_NEURON_COMMIT"
    [ "$(G rev-parse HEAD)" = "$SGLANG_NEURON_COMMIT" ] || die "checkout of $SGLANG_NEURON_COMMIT failed"
    log "REVERT_OK: $DSV41_REPO at $SGLANG_NEURON_COMMIT (layer 0). Run scripts/set_vision.sh off if images were on."
    exit 0 ;;
esac

LAYER=$ARG; LD=$TUT_DIR/patches/$LAYER
[ -f "$LD/layer.env" ] && [ -f "$LD/series" ] || die "no layer $LAYER (patches/$LAYER/layer.env and series)"
# shellcheck disable=SC1091
source "$LD/layer.env"
api_on() { [ $CODE_ONLY = 1 ] || bash "$TUT_DIR/scripts/set_api.sh" on || die "scripts/set_api.sh on failed (the code is applied; run it again)"; }
if [ "$(tree)" = "$LAYER_TREE" ]; then api_on; echo "APPLY_OK $LAYER (already applied; tree $LAYER_TREE)"; exit 0; fi
pgrep -f 'sglang.launch_server|disaggregation.balancer' > /dev/null && die "servers run on this node: stop the pair first (scripts/stop_pd.sh)"
[ -z "$(G status --porcelain --untracked-files=no)" ] || die "$DSV41_REPO has modified tracked files"
[ "$(tree)" = "$LAYER_BASE_TREE" ] || die "$DSV41_REPO is not on the base of $LAYER (tree $(tree), expected $LAYER_BASE_TREE; current layer: $(layer_of_tree))"
G checkout -q -B "tutorial/$LAYER"
mapfile -t PATCHES < <(grep -v '^\s*\(#\|$\)' "$LD/series" | sed "s#^#$LD/#")
for p in "${PATCHES[@]}"; do [ -f "$p" ] || die "missing $p"; done
log "applying ${#PATCHES[@]} patches of $LAYER to $DSV41_REPO"
if ! G -c user.name=tutorial -c user.email=tutorial@localhost am -q --whitespace=nowarn --committer-date-is-author-date "${PATCHES[@]}"; then
  G am --abort || true
  die "git am failed; the checkout is back where it was"
fi
[ "$(tree)" = "$LAYER_TREE" ] || die "the patched tree $(tree) is not the expected $LAYER_TREE"
G log --oneline "$LAYER_BASE_COMMIT..HEAD" | sed 's/^/  /'
api_on
echo "APPLY_OK $LAYER (tree $LAYER_TREE)"
