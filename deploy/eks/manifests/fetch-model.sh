#!/bin/bash
# fetch-model.sh (init container fetch-model, AWS CLI image; Pod Identity role <cluster>-model-reader: read-only on
# the model prefix): copy the checkpoint from MODEL_S3_URI to the node (/data = /mnt/k8s-disks/0/dsv41/models) and
# check every file against the prefix's SHA256SUMS. A node that already holds a verified copy (stamp = sha256 of
# SHA256SUMS) and has nothing left to download skips the checksum pass. Ends with FETCH_MODEL OK.
set -euo pipefail
: "${MODEL_S3_URI:?}" "${MODEL_NAME:?}"
D=/data/$MODEL_NAME
SUMS=/data/$MODEL_NAME.SHA256SUMS
STAMP=/data/$MODEL_NAME.verified
export AWS_CONFIG_FILE=/tmp/aws-config
printf '[default]\ns3 =\n  max_concurrent_requests = 64\n  multipart_chunksize = 64MB\n' > "$AWS_CONFIG_FILE"
mkdir -p "$D"
echo "[$(date -u +%TZ)] fetch-model: $MODEL_S3_URI -> $D"
aws s3 cp --only-show-errors "${MODEL_S3_URI}SHA256SUMS" "$SUMS"
want=$(sha256sum < "$SUMS" | cut -c1-64)
pending=$(aws s3 sync --dryrun --exclude SHA256SUMS "$MODEL_S3_URI" "$D" | wc -l)
if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$want" ] && [ "$pending" = 0 ]; then
  echo "[$(date -u +%TZ)] verified copy present (SHA256SUMS $want), nothing to download"
else
  rm -f "$STAMP"
  t0=$(date +%s)
  aws s3 sync --only-show-errors --exclude SHA256SUMS "$MODEL_S3_URI" "$D"
  echo "[$(date -u +%TZ)] downloaded in $(( $(date +%s) - t0 )) s: $(du -sb "$D" | cut -f1) bytes"
  t0=$(date +%s)
  cd "$D"
  n=$(grep -c . "$SUMS")
  # 16 files at a time; any mismatch or missing file fails the pod
  grep . "$SUMS" | xargs -P 16 -L 1 sh -c 'echo "$0  $1" | sha256sum -c --quiet - || exit 255'
  echo "$want" > "$STAMP"
  echo "[$(date -u +%TZ)] sha256 OK for $n files in $(( $(date +%s) - t0 )) s"
fi
# release the download's page cache (the servers need the host memory; no /proc/sys access in a pod)
find "$D" -type f -print0 | xargs -0 -r -P 32 -n 64 sh -c 'for f; do dd if="$f" iflag=nocache count=0 status=none; done' _
echo FETCH_MODEL OK
