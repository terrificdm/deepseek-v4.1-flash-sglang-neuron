#!/bin/bash
# image_scan.sh <image@digest> <base image@digest> <evidence dir>: the image checks of the deploy/eks validation
# (item 7.h), on a machine with docker and room for the image:
#   - the base is the DLC that deploy/eks/image/Dockerfile pins (BASE_IMAGE), the image's
#     org.opencontainers.image.base.name label names it, the image's layers start with all base layers, and the
#     image adds at least one layer
#   - no *.safetensors anywhere in the image, no *.bin / *.pt / *.pth larger than 100 MB
#   - the layers added on top of the base image hold no secret, token or kubeconfig pattern (the same patterns as
#     security_scan.sh; the base image is the AWS-published DLC and is not scanned)
#   - Config.Env has no variable whose name has a KEY / TOKEN / SECRET / PASSWORD / PASSWD segment and a value
#   - docker history --no-trunc has none of the secret patterns
# Ends with IMAGE_SCAN_OK, IMAGE_SCAN_FAILED <checks>, or IMAGE_SCAN_ERROR <step> when a step could not run (a failed
# docker, tar or layer lookup never counts as 0 matches).
set -euo pipefail
IMG=${1:?image@digest}; BASE=${2:?base image@digest}; OUT=${3:?evidence dir}
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$OUT"; FAILED=()
STEP=start
trap 'rc=$?; [ $rc -eq 0 ] || echo "IMAGE_SCAN_ERROR $STEP (exit $rc)"' EXIT
err() { echo "IMAGE_SCAN_ERROR $*"; trap - EXIT; rm -rf "${T:-}"; exit 2; }
check() { if [ "$2" = 0 ]; then echo "$1 OK"; else echo "$1 FAILED ($3)"; FAILED+=("$1"); fi; }

# the secret, token and kubeconfig patterns of security_scan.sh (7.a), as Python regular expressions
PATTERNS='(AKIA|ASIA)[A-Z0-9]{16}|aws_secret_acc[e]ss_key|SecretAccessKey"?\s*[:=]|-----BEGIN [A-Z ]*PRIVATE KEY-----|gh[pousr]_[A-Za-z0-9]{20,}|github_pa[t]_|hf_[A-Za-z0-9]{30,}|xo[x][baprs]-|certificate-authority-dat[a]|client-key-dat[a]|client-certificate-dat[a]|token: [A-Za-z0-9._-]{20,}'

# --- the base: the Dockerfile's pinned DLC
STEP=base
PINNED=$(sed -nE 's/^ARG BASE_IMAGE=(.+)$/\1/p' "$HERE/../image/Dockerfile")
[ -n "$PINNED" ] || err "no ARG BASE_IMAGE in image/Dockerfile"
[ "$BASE" = "$PINNED" ] || err "base $BASE is not the Dockerfile's BASE_IMAGE $PINNED"
STEP=pull
for i in "$IMG" "$BASE"; do docker image inspect "$i" > /dev/null 2>&1 || docker pull -q "$i" > /dev/null || err "pull $i"; done
STEP=inspect
docker image inspect "$IMG" > "$OUT/inspect.json"
label=$(docker image inspect "$IMG" --format '{{index .Config.Labels "org.opencontainers.image.base.name"}}')
echo "$label" > "$OUT/base_label.txt"
docker image inspect "$BASE" --format '{{range .RootFS.Layers}}{{println .}}{{end}}' | grep . > "$OUT/base_layers.txt"
docker image inspect "$IMG" --format '{{range .RootFS.Layers}}{{println .}}{{end}}' | grep . > "$OUT/image_layers.txt"
nb=$(wc -l < "$OUT/base_layers.txt"); ni=$(wc -l < "$OUT/image_layers.txt")
[ "$nb" -gt 0 ] && [ "$ni" -gt 0 ] || err "no RootFS layers"
prefix=0; head -n "$nb" "$OUT/image_layers.txt" | cmp -s - "$OUT/base_layers.txt" || prefix=1
tail -n +"$((nb + 1))" "$OUT/image_layers.txt" > "$OUT/added_layers.txt"
nadd=$(grep -c . "$OUT/added_layers.txt" || true)
check base_label "$([ "$label" = "$PINNED" ] && echo 0 || echo 1)" "label $label"
check base_layers_prefix "$prefix" "the image's first $nb layers are not the base layers"
check added_layers_present "$([ "$nadd" -gt 0 ] && echo 0 || echo 1)" "no layer on top of the base"

# --- weights: the whole file system; the sentinel proves that find ran to the end
STEP=weights
docker run --rm --network none --entrypoint sh "$IMG" -c \
  'find / -xdev \( -path /proc -o -path /sys -o -path /dev \) -prune -o -type f \( -name "*.safetensors" -o \( \( -name "*.bin" -o -name "*.pt" -o -name "*.pth" \) -size +100M \) \) -print; echo "FIND_RC=$?"' \
  > "$OUT/weight_files_raw.txt"
tail -1 "$OUT/weight_files_raw.txt" | grep -qx 'FIND_RC=0' || err "find in the image did not complete ($(tail -1 "$OUT/weight_files_raw.txt"))"
sed '$d' "$OUT/weight_files_raw.txt" > "$OUT/weight_files.txt"
n=$(grep -c . "$OUT/weight_files.txt" || true); check no_weights "$n" "$n files, see weight_files.txt"

# --- added layers: every regular file of every added layer, read from the layer tar without extracting it
STEP=save
T=$(mktemp -d "${TMPDIR:-/tmp}/image_scan.XXXXXX")
trap 'rc=$?; rm -rf "$T"; [ $rc -eq 0 ] || echo "IMAGE_SCAN_ERROR $STEP (exit $rc)"' EXIT
docker save "$IMG" -o "$T/image.tar"
mkdir -p "$T/x"; tar -xf "$T/image.tar" -C "$T/x"
STEP=layers
PATTERNS="$PATTERNS" python3 - "$T/x" "$OUT/added_layers.txt" "$OUT/layer_matches.txt" "$OUT/layer_scan.json" <<'EOF'
import hashlib, json, os, re, sys, tarfile
root, added, matches_out, summary_out = sys.argv[1:5]
pat = re.compile(os.environ["PATTERNS"].encode())
# diff ID (sha256 of the uncompressed layer tar) -> file in the docker save output
man = json.load(open(os.path.join(root, "manifest.json")))
layers = man[0]["Layers"]
cfg = json.load(open(os.path.join(root, man[0]["Config"])))
diff_ids = cfg["rootfs"]["diff_ids"]
if len(diff_ids) != len(layers):
    sys.exit("layer count differs between manifest and config")
by_diff = dict(zip(diff_ids, layers))
want = [l.strip() for l in open(added) if l.strip()]
hits, summary = [], []
for d in want:
    if d not in by_diff:
        sys.exit(f"layer {d} not in the docker save output")
    path = os.path.join(root, by_diff[d])
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 24), b""):
            h.update(b)
    nfiles = nbytes = 0
    with tarfile.open(path, "r:*") as tf:
        for m in tf:
            if not m.isreg():
                continue
            data = tf.extractfile(m).read()
            nfiles += 1; nbytes += len(data)
            for x in pat.finditer(data):
                hits.append(f"{d} /{m.name} {x.group(0)[:40]!r}")
    summary.append({"diff_id": d, "file": by_diff[d], "file_sha256": h.hexdigest(), "regular_files": nfiles,
                    "bytes": nbytes})
with open(matches_out, "w") as f:
    f.write("".join(x + "\n" for x in hits))
json.dump({"layers": summary, "matches": len(hits)}, open(summary_out, "w"), indent=1)
print(f"scanned {len(summary)} added layers, {sum(s['regular_files'] for s in summary)} files")
EOF
hits=$(grep -c . "$OUT/layer_matches.txt" || true)
check added_layers_no_secrets "$hits" "$hits matches in $nadd added layers, see layer_matches.txt"

# --- env and history
STEP=env
docker image inspect "$IMG" --format '{{range .Config.Env}}{{println .}}{{end}}' > "$OUT/env.txt"
cred=$(awk -F= '{n=$1; v=substr($0, length($1)+2); if (v != "" && n ~ /(^|_)(KEY|TOKEN|SECRET|PASSWORD|PASSWD)(_|$)/) print n}' "$OUT/env.txt")
check env_no_credentials "$(echo -n "$cred" | grep -c . || true)" "variables: $cred"
STEP=history
docker history --no-trunc --format '{{.CreatedBy}}' "$IMG" > "$OUT/history.txt"
h=$(PATTERNS="$PATTERNS" python3 -c 'import os,re,sys; p=re.compile(os.environ["PATTERNS"]); print(sum(1 for l in open(sys.argv[1]) if p.search(l)))' "$OUT/history.txt")
check history_no_secrets "$h" "$h lines"
STEP=done
trap 'rm -rf "$T"' EXIT
echo "image $IMG base $BASE added layers $nadd failed: ${FAILED[*]:-none}" > "$OUT/summary.txt"
if [ ${#FAILED[@]} -eq 0 ]; then echo IMAGE_SCAN_OK; else echo "IMAGE_SCAN_FAILED ${FAILED[*]}"; exit 1; fi
