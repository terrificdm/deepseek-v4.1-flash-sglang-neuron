#!/bin/bash
# set_api.sh on|off (each node, as root; layer 1): the two new endpoints /v1/messages and /v1/responses.
#   on   1. the openai wheel of config/versions.env (OPENAI_WHEEL): downloaded once from PyPI into $OPENAI_CACHE
#           (a second run reuses it), its sha256 checked against OPENAI_WHEEL_SHA256 (every run, also a cached one);
#        2. the package directory $OPENAI_PKG (outside the serving venv: the venv keeps its own openai): installed with
#           pip --no-deps --no-index --require-hashes into a staging directory next to it, checked (version, every
#           file against the wheel's RECORD), then renamed to $OPENAI_PKG. Already there and correct: left as it is;
#           there but wrong: stop (move it away yourself);
#        3. two lines in pd.env (replaced when present): DSV41_EXTRA_PYTHONPATH=$OPENAI_PKG (node_env.sh adds it to
#           the servers' PYTHONPATH; SGLang opens /v1/responses only when it can import openai) and
#           DSV41_API_RESPONSES_GUARD=1 (the 16 MiB bound on decompressed reasoning items).
#        Any failure stops before the rename and before pd.env is written: pd.env and an existing $OPENAI_PKG are
#        unchanged.
#   off  removes the two lines from pd.env and moves $OPENAI_PKG to $OPENAI_PKG.off (a previous .off is replaced).
# Then restart the pair (scripts/start_pd.sh <tag>). Run it on both nodes with the same argument.
# For a check without root on a scratch directory: SET_API_NOROOT=1 and PD_ENV_FILE, OPENAI_PKG, OPENAI_CACHE, PIP
# given in the environment.
set -euo pipefail
GIVEN_ENV=${PD_ENV_FILE:-}; GIVEN_PKG=${OPENAI_PKG:-}; GIVEN_CACHE=${OPENAI_CACHE:-}; GIVEN_PIP=${PIP:-}
source "$(dirname "$0")/common.sh"
[ "${SET_API_NOROOT:-0}" = 1 ] || need_root
MODE=${1:?usage: set_api.sh on|off}
PD_ENV_FILE=${GIVEN_ENV:-$PD_ENV_FILE}
OPENAI_PKG=${GIVEN_PKG:-$DSV41_ROOT/openai_pkg}
OPENAI_CACHE=${GIVEN_CACHE:-$DSV41_ROOT/wheels}
PIP=${GIVEN_PIP:-$VENV/bin/pip}
PY=$(dirname "$PIP")/python
[ -f "$PD_ENV_FILE" ] || die "$PD_ENV_FILE not found: run scripts/write_pd_env.sh first"
MARK='# --- layer 1 endpoints (set_api.sh)'

check_pkg() {  # check_pkg <dir>: openai $OPENAI_PKG_VERSION, every RECORD file present with its hash
  PYTHONDONTWRITEBYTECODE=1 "$PY" - "$1" "$OPENAI_PKG_VERSION" <<'EOF'
import base64, csv, hashlib, os, re, sys
root, want_v = sys.argv[1], sys.argv[2]
m = re.search(r'__version__\s*=\s*"([^"]+)"', open(os.path.join(root, "openai", "_version.py")).read())
assert m and m.group(1) == want_v, ("openai version", m and m.group(1))
dist = [d for d in os.listdir(root) if d.endswith(".dist-info")]
assert dist == [f"openai-{want_v}.dist-info"], dist
n = 0
for row in csv.reader(open(os.path.join(root, dist[0], "RECORD"))):
    path, h = row[0], row[1]
    parts = path.split("/")
    while parts and parts[0] == "..":      # console scripts: pip --target puts ../../bin/<name> in <target>/bin
        parts.pop(0)
    full = os.path.join(root, *parts)
    assert os.path.isfile(full), ("missing", path)
    if h:
        algo, want = h.split("=", 1)
        got = base64.urlsafe_b64encode(hashlib.new(algo, open(full, "rb").read()).digest()).rstrip(b"=").decode()
        assert got == want, ("changed", path)
        n += 1
print(f"package ok: openai {want_v}, {n} files checked")
EOF
}

write_env() {  # write_env on|off: pd.env without the two lines, plus them for on; the new file must load
  local tmp; tmp=$(mktemp "$PD_ENV_FILE.XXXXXX")
  grep -v -E '^(DSV41_EXTRA_PYTHONPATH|DSV41_API_RESPONSES_GUARD)=' "$PD_ENV_FILE" | grep -v -F -x "$MARK" > "$tmp" || true
  if [ "$1" = on ]; then
    { echo "$MARK"; echo "DSV41_EXTRA_PYTHONPATH=$OPENAI_PKG"; echo "DSV41_API_RESPONSES_GUARD=1"; } >> "$tmp"
  fi
  if [ -f "$PD_DIR/node_env.sh" ] && ! DSV41_PD_ENV=$tmp bash -c "source '$PD_DIR/node_env.sh' prefill >/dev/null && source '$PD_DIR/node_env.sh' decode >/dev/null"; then
    rm -f "$tmp"; die "the new $PD_ENV_FILE would not load; nothing changed"
  fi
  chmod --reference="$PD_ENV_FILE" "$tmp"
  mv "$tmp" "$PD_ENV_FILE"
}

case $MODE in
  on)
    [ -f "$DSV41_REPO/sglang_neuron/models/dsv41/dsv41api/__init__.py" ] || [ "${SET_API_NOROOT:-0}" = 1 ] \
      || die "$DSV41_REPO has no layer 1 code: run scripts/apply_patches.sh layer1 first"
    WHL=$OPENAI_CACHE/$OPENAI_WHEEL
    REQ=$(mktemp); trap 'rm -f "$REQ"' EXIT
    printf 'openai==%s --hash=sha256:%s\n' "$OPENAI_PKG_VERSION" "$OPENAI_WHEEL_SHA256" > "$REQ"
    if [ ! -f "$WHL" ]; then
      mkdir -p "$OPENAI_CACHE"
      PIP_CONFIG_FILE=/dev/null "$PIP" download -q --disable-pip-version-check --no-deps --only-binary=:all: \
        --require-hashes -r "$REQ" -d "$OPENAI_CACHE" || die "download of $OPENAI_WHEEL failed"
    fi
    echo "$OPENAI_WHEEL_SHA256  $WHL" | sha256sum -c --quiet - || die "$WHL does not have the sha256 of config/versions.env"
    if [ -e "$OPENAI_PKG" ]; then
      check_pkg "$OPENAI_PKG" || die "$OPENAI_PKG exists but is not openai $OPENAI_PKG_VERSION as installed by this script: move it away"
    else
      STAGE=$OPENAI_PKG.staging.$$
      [ ! -e "$STAGE" ] || die "$STAGE exists"
      PIP_CONFIG_FILE=/dev/null "$PIP" install -q --disable-pip-version-check --no-deps --no-index \
        --find-links "$OPENAI_CACHE" --require-hashes --target "$STAGE" -r "$REQ" || { rm -rf "$STAGE"; die "pip install failed"; }
      check_pkg "$STAGE" || { rm -rf "$STAGE"; die "the installed package does not match its RECORD"; }
      mv -T -n "$STAGE" "$OPENAI_PKG"
      [ -d "$OPENAI_PKG" ] && [ ! -e "$STAGE" ] || die "the rename to $OPENAI_PKG did not happen"
    fi
    write_env on ;;
  off)
    write_env off
    if [ -e "$OPENAI_PKG" ]; then rm -rf "$OPENAI_PKG.off"; mv -T "$OPENAI_PKG" "$OPENAI_PKG.off"; fi ;;
  *) die "usage: set_api.sh on|off" ;;
esac
grep -E '^(DSV41_EXTRA_PYTHONPATH|DSV41_API_RESPONSES_GUARD)=' "$PD_ENV_FILE" | sed 's/^/  /' || true
log "API_$( [ "$MODE" = on ] && echo ON || echo OFF ): $PD_ENV_FILE (md5 $(md5sum < "$PD_ENV_FILE" | cut -c1-32)); restart the pair"
