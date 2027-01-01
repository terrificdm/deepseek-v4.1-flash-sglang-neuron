#!/bin/bash
# respread.sh <evidence dir>: test preparation before a drain check. After a drain and uncordon, the pods that were
# evicted stay on the remaining node (spreading rules act only at scheduling). For each of CoreDNS, the AWS Load
# Balancer Controller and the balancer whose pods all sit on one node, this deletes the newest pod there, so its
# replacement is scheduled by the workload's own spreading rule (CoreDNS and the balancer: topology spread by hostname;
# the controller: its chart's preferred pod anti-affinity), and waits for the replicas. Placement before and after is
# written to the evidence dir. Ends with RESPREAD_OK (every workload on >= 2 nodes) or RESPREAD_FAILED <workloads>.
set -uo pipefail
OUT=${1:?evidence dir}; NS=${NAMESPACE:-dsv41}; mkdir -p "$OUT"
W=("kube-system deployment/coredns k8s-app=kube-dns"
   "kube-system deployment/aws-load-balancer-controller app.kubernetes.io/name=aws-load-balancer-controller"
   "$NS deployment/dsv41-balancer app.kubernetes.io/name=dsv41-balancer")
place() {  # running pods that are not being deleted: name node creationTimestamp
  kubectl -n "$1" get pods -l "$2" --field-selector=status.phase=Running -o json \
    | jq -r '.items[] | select(.metadata.deletionTimestamp == null) | "\(.metadata.name) \(.spec.nodeName) \(.metadata.creationTimestamp)"'; }
FAILED=()
for w in "${W[@]}"; do
  read -r ns dep sel <<< "$w"
  echo "== $ns $dep before $(date -u +%FT%TZ)" | tee -a "$OUT/placement.txt"; place "$ns" "$sel" | tee -a "$OUT/placement.txt"
  nodes=$(place "$ns" "$sel" | awk '{print $2}' | sort -u | wc -l); pods=$(place "$ns" "$sel" | wc -l)
  if [ "$pods" -ge 2 ] && [ "$nodes" -lt 2 ]; then
    victim=$(place "$ns" "$sel" | sort -k3 | tail -1 | awk '{print $1}')
    echo "delete pod $victim ($(date -u +%FT%TZ))" | tee -a "$OUT/placement.txt"
    kubectl -n "$ns" delete pod "$victim" --wait=false
    sleep 5; kubectl -n "$ns" rollout status "$dep" --timeout=10m | tail -1
    for _ in $(seq 60); do [ "$(place "$ns" "$sel" | wc -l)" -ge "$pods" ] && break; sleep 5; done
  fi
  echo "== $ns $dep after $(date -u +%FT%TZ)" | tee -a "$OUT/placement.txt"; place "$ns" "$sel" | tee -a "$OUT/placement.txt"
  [ "$(place "$ns" "$sel" | awk '{print $2}' | sort -u | wc -l)" -ge 2 ] || FAILED+=("$dep")
done
if [ ${#FAILED[@]} -eq 0 ]; then echo RESPREAD_OK; else echo "RESPREAD_FAILED ${FAILED[*]}"; exit 1; fi
