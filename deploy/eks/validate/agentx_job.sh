#!/bin/bash
# agentx_job.sh <evidence dir> [duration s = 900] [concurrency = 16]: the AgentX point as a Kubernetes Job on a trn2
# node (agentx-job.yaml.tpl), against the in-cluster balancer Service; a recorded point, no threshold. Needs EKS_ENV
# (IMAGE_URI pinned by digest, NAMESPACE) and kubectl. AGENTX_NODE_ROLE: the PD role label of the node to run on
# (default decode). Creates the ConfigMap dsv41-agentx-script from agentx_c16.sh, runs the Job, follows its log into
# <evidence dir>/job.log, copies the results out (kubectl cp) and deletes the Job. Ends with AGENTX_JOB_OK <dir> or
# AGENTX_JOB_FAILED <what>.
source "$(dirname "$0")/../scripts/lib.sh"
set +e
OUT=${1:?evidence dir}; export AGENTX_DURATION_S=${2:-900} AGENTX_CONCURRENCY=${3:-16}
export AGENTX_NODE_ROLE=${AGENTX_NODE_ROLE:-decode} AGENTX_HOLD_S=${AGENTX_HOLD_S:-1800}
export AGENTX_JOB=dsv41-agentx-c$AGENTX_CONCURRENCY MODEL_NAME NAMESPACE IMAGE_URI
MODEL_NAME=$(basename "$MODEL_PREFIX")
[[ ${IMAGE_URI:-} == *@sha256:* ]] || die "IMAGE_URI must be pinned by digest"
HERE=$(cd "$(dirname "$0")" && pwd); mkdir -p "$OUT"
kubectl -n "$NAMESPACE" create configmap dsv41-agentx-script --from-file="$HERE/agentx_c16.sh" --dry-run=client -o yaml \
  | kubectl apply -f - || die "configmap"
kubectl -n "$NAMESPACE" delete job "$AGENTX_JOB" --ignore-not-found --wait=true
render "$HERE/agentx-job.yaml.tpl" > "$OUT/job.yaml"
kubectl apply -f "$OUT/job.yaml" || die "apply"
log "job $AGENTX_JOB created (node role $AGENTX_NODE_ROLE, c$AGENTX_CONCURRENCY, ${AGENTX_DURATION_S} s)"
kubectl -n "$NAMESPACE" wait --for=condition=Ready pod -l job-name="$AGENTX_JOB" --timeout=15m \
  || { echo "AGENTX_JOB_FAILED pod not ready"; exit 1; }
POD=$(kubectl -n "$NAMESPACE" get pod -l job-name="$AGENTX_JOB" -o jsonpath='{.items[0].metadata.name}')
kubectl -n "$NAMESPACE" get pod "$POD" -o wide > "$OUT/pod.txt"
kubectl -n "$NAMESPACE" logs -f "$POD" > "$OUT/job.log" 2>&1 &
LOGPID=$!
until kubectl -n "$NAMESPACE" exec "$POD" -- test -e /work/out/.finished 2>/dev/null; do
  phase=$(kubectl -n "$NAMESPACE" get pod "$POD" -o jsonpath='{.status.phase}')
  [ "$phase" = Running ] || { kill $LOGPID; echo "AGENTX_JOB_FAILED pod $phase before the results were copied"; exit 1; }
  sleep 30
done
kubectl -n "$NAMESPACE" cp "$POD:/work/out" "$OUT/out" > /dev/null || { echo "AGENTX_JOB_FAILED kubectl cp"; exit 1; }
kill $LOGPID 2>/dev/null
kubectl -n "$NAMESPACE" get pod "$POD" -o json > "$OUT/pod.json"
kubectl -n "$NAMESPACE" delete job "$AGENTX_JOB" --wait=false
grep -q 'AGENTX_DONE' "$OUT/job.log" || { echo "AGENTX_JOB_FAILED $(grep -m1 AGENTX_FAILED "$OUT/job.log")"; exit 1; }
echo "AGENTX_JOB_OK $OUT"
