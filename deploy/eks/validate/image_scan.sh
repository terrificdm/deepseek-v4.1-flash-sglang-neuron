#!/bin/bash
# image_scan.sh <image@digest> <base image@digest> <evidence dir>: the image checks of the deploy/eks validation
# (item 7.h), on a machine with docker and room for the image:
#   - no *.safetensors anywhere in the image, no *.bin / *.pt / *.pth larger than 100 MB
#   - the layers added on top of the base image (their diff IDs are not in the base image) hold no secret, token or
#     kubeconfig pattern (the base image is the AWS-published DLC and is not scanned)
#   - Config.Env has no variable whose name has a KEY / TOKEN / SECRET / PASSWORD / PASSWD segment and a value
#   - docker history --no-trunc has none of the secret patterns
# Ends with IMAGE_SCAN_OK or IMAGE_SCAN_FAILED <checks>.
set -uo pipefail
IMG=${1:?image@digest}; BASE=${2:?base image@digest}; OUT=${3:?evidence dir}
mkdir -p "$OUT"; FAILED=()
check() { if [ "$2" = 0 ]; then echo "$1 OK"; else echo "$1 FAILED ($3)"; FAILED+=("$1"); fi; }
SECRET_RE='(AKIA|ASIA)[A-Z0-9]{16}|aws_secret_acc[e]ss_key|SecretAccessKey"?[[:space:]]*[:=]|-----BEGIN [A-Z ]*PRIVATE KEY-----|gh[pousr]_[A-Za-z0-9]{20,}|github_pa[t]_|hf_[A-Za-z0-9]{30,}|xo[x][baprs]-|certificate-authority-dat[a]|client-key-dat[a]|client-certificate-dat[a]'
for i in "$IMG" "$BASE"; do docker image inspect "$i" > /dev/null 2>&1 || docker pull -q "$i" > /dev/null || { echo "IMAGE_SCAN_FAILED pull $i"; exit 1; }; done
docker image inspect "$IMG" > "$OUT/inspect.json"

# weights
docker run --rm --network none --entrypoint sh "$IMG" -c \
  'find / -xdev \( -path /proc -o -path /sys -o -path /dev \) -prune -o -type f \( -name "*.safetensors" -o \( \( -name "*.bin" -o -name "*.pt" -o -name "*.pth" \) -size +100M \) \) -print 2>/dev/null' \
  > "$OUT/weight_files.txt"
n=$(grep -c . "$OUT/weight_files.txt"); check no_weights "$n" "$n files, see weight_files.txt"

# added layers
docker image inspect "$BASE" --format '{{json .RootFS.Layers}}' | tr -d '[]"' | tr ',' '\n' > "$OUT/base_layers.txt"
docker image inspect "$IMG" --format '{{json .RootFS.Layers}}' | tr -d '[]"' | tr ',' '\n' > "$OUT/image_layers.txt"
grep -vxF -f "$OUT/base_layers.txt" "$OUT/image_layers.txt" > "$OUT/added_layers.txt"
nadd=$(grep -c . "$OUT/added_layers.txt")
T=$(mktemp -d "${TMPDIR:-/tmp}/image_scan.XXXXXX")
trap 'rm -rf "$T"' EXIT
docker save "$IMG" -o "$T/image.tar" || { echo "IMAGE_SCAN_FAILED docker save"; exit 1; }
mkdir -p "$T/x" && tar -xf "$T/image.tar" -C "$T/x"
hits=0; : > "$OUT/layer_matches.txt"
while read -r d; do
  [ -n "$d" ] || continue
  f="$T/x/blobs/sha256/${d#sha256:}"
  if [ ! -f "$f" ]; then   # older docker save layout: <id>/layer.tar; match by the layer's diff ID
    f=$(for l in "$T"/x/*/layer.tar; do [ "sha256:$(sha256sum "$l" | cut -d' ' -f1)" = "$d" ] && echo "$l"; done | head -1)
  fi
  [ -n "$f" ] && [ -f "$f" ] || { echo "layer $d not found in docker save output" >> "$OUT/layer_matches.txt"; hits=$((hits + 1)); continue; }
  # names of the files whose content matches (tar -O per member would be slow; grep the extracted layer instead)
  mkdir -p "$T/l" && tar -xf "$f" -C "$T/l" 2>/dev/null
  m=$(grep -r -a -l -E -e "$SECRET_RE" "$T/l" 2>/dev/null | sed "s|^$T/l||" || true)
  [ -n "$m" ] && { echo "$m" | sed "s|^|$d |" >> "$OUT/layer_matches.txt"; hits=$((hits + $(echo "$m" | wc -l))); }
  rm -rf "$T/l"
done < "$OUT/added_layers.txt"
check added_layers_no_secrets "$hits" "$hits files in $nadd added layers, see layer_matches.txt"

# env and history
docker image inspect "$IMG" --format '{{range .Config.Env}}{{println .}}{{end}}' > "$OUT/env.txt"
cred=$(awk -F= '{n=$1; v=substr($0, length($1)+2); if (v != "" && n ~ /(^|_)(KEY|TOKEN|SECRET|PASSWORD|PASSWD)(_|$)/) print n}' "$OUT/env.txt")
check env_no_credentials "$(echo -n "$cred" | grep -c .)" "variables: $cred"
docker history --no-trunc --format '{{.CreatedBy}}' "$IMG" > "$OUT/history.txt"
h=$(grep -a -c -E -e "$SECRET_RE" "$OUT/history.txt"); check history_no_secrets "$h" "$h lines"
echo "image $IMG base $BASE added layers $nadd failed: ${FAILED[*]:-none}" > "$OUT/summary.txt"
if [ ${#FAILED[@]} -eq 0 ]; then echo IMAGE_SCAN_OK; else echo "IMAGE_SCAN_FAILED ${FAILED[*]}"; exit 1; fi
