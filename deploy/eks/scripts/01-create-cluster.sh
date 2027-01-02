#!/bin/bash
# 01-create-cluster.sh (control host): the EKS control plane, the four managed add-ons and the CPU managed node group
# from cluster/cluster.yaml.tpl, then checks: cluster ACTIVE, endpoint access, access entry, add-ons ACTIVE, CPU nodes
# Ready in PD_AZ, CoreDNS one replica per CPU node. Needs iam/create-iam.sh first (node and VPC CNI roles).
# Re-running after a successful create only re-runs the checks. A same-named cluster or CPU node group that these
# scripts did not create stops it first (CREATE_CLUSTER REFUSED). Ends with CREATE_CLUSTER OK.
source "$(dirname "$0")/lib.sh"
# add-on versions: the EKS defaults for Kubernetes 1.37 on 2027-01-01 (aws eks describe-addon-versions)
export ADDON_VPC_CNI_VERSION=${ADDON_VPC_CNI_VERSION:-v1.23.4-eksbuild.3}
export ADDON_COREDNS_VERSION=${ADDON_COREDNS_VERSION:-v1.14.7-eksbuild.42}
export ADDON_KUBE_PROXY_VERSION=${ADDON_KUBE_PROXY_VERSION:-v1.37.0-eksbuild.45}
export ADDON_POD_IDENTITY_VERSION=${ADDON_POD_IDENTITY_VERSION:-v1.4.1-eksbuild.3}
export VPC_CNI_ROLE_ARN=$(role_arn "$VPC_CNI_ROLE") CPU_NODE_ROLE_ARN=$(role_arn "$CPU_NODE_ROLE")
export CPU_NODES_MAX=$((CPU_NODES + 1))
if [ "${PUBLIC_SUBNETS:-false}" = true ]; then export SUBNET_KIND=public PRIVATE_NETWORKING=false
else export SUBNET_KIND=private PRIVATE_NETWORKING=true; fi
# the admin CIDR must be exactly this host's public IPv4 address as a /32 (the public endpoint accepts nothing else):
# anything else (a wider range, a stale address, a typo) stops here, before anything is created or changed
[[ $ADMIN_CIDR =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/32$ ]] \
  && [ "${BASH_REMATCH[1]}" -le 255 ] && [ "${BASH_REMATCH[2]}" -le 255 ] && [ "${BASH_REMATCH[3]}" -le 255 ] && [ "${BASH_REMATCH[4]}" -le 255 ] \
  || die "ADMIN_CIDR=$ADMIN_CIDR is not a single IPv4 address /32"
MYIP=$(curl -fsS https://checkip.amazonaws.com) || die "cannot read this host's public IP (https://checkip.amazonaws.com)"
[ "$MYIP/32" = "$ADMIN_CIDR" ] || die "this host's public IP is $MYIP, ADMIN_CIDR is $ADMIN_CIDR: set ADMIN_CIDR=$MYIP/32"
log "ADMIN_CIDR $ADMIN_CIDR = this host's public IP"
# a cluster or CPU node group of these names that this deployment did not create (cluster.yaml.tpl's tags and settings,
# lib.sh cluster_guard/nodegroup_guard) stops the run with CREATE_CLUSTER REFUSED before anything is changed
if cluster_guard CREATE_CLUSTER; then nodegroup_guard CREATE_CLUSTER "$CPU_NODEGROUP" cpu || true; fi

OUT=${OUT_DIR:-$(mktemp -d)}
render "$EKS_DIR/cluster/cluster.yaml.tpl" > "$OUT/cluster.yaml"
log "rendered $OUT/cluster.yaml"
eksctl create cluster -f "$OUT/cluster.yaml" --dry-run > /dev/null
if ! $AWS eks describe-cluster --name "$CLUSTER_NAME" > /dev/null 2>&1; then
  log "eksctl create cluster --without-nodegroup (control plane + add-ons, about 15 min)"
  eksctl create cluster -f "$OUT/cluster.yaml" --without-nodegroup
else
  log "cluster $CLUSTER_NAME exists: waiting for ACTIVE, then creating what is missing"
  $AWS eks wait cluster-active --name "$CLUSTER_NAME"
  missing=0
  for a in eks-pod-identity-agent vpc-cni kube-proxy coredns; do
    $AWS eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name $a > /dev/null 2>&1 || missing=1
  done
  # coredns reports DEGRADED until nodes exist, and eksctl create addon stops on that: accept it here, the node
  # group below brings it to ACTIVE (checked after)
  [ $missing = 0 ] || eksctl create addon -f "$OUT/cluster.yaml" || \
    [ "$($AWS eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name coredns --query addon.status --output text)" = DEGRADED ] \
    || die "eksctl create addon failed"
fi
# CoreDNS configuration: apply the rendered one when the add-on holds a different one (update-addon keeps the version)
WANT=$(python3 -c 'import sys,yaml; c=yaml.safe_load(open(sys.argv[1])); print([a for a in c["addons"] if a["name"]=="coredns"][0]["configurationValues"])' "$OUT/cluster.yaml")
HAVE=$($AWS eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name coredns --query addon.configurationValues --output text)
if [ "$(jq -cS . <<<"$WANT")" != "$(jq -cS . <<<"$HAVE" 2>/dev/null)" ]; then
  log "coredns add-on: applying the configuration of cluster.yaml"
  $AWS eks update-addon --cluster-name "$CLUSTER_NAME" --addon-name coredns --configuration-values "$(jq -c . <<<"$WANT")" \
    --resolve-conflicts OVERWRITE --query update.status --output text
  $AWS eks wait addon-active --cluster-name "$CLUSTER_NAME" --addon-name coredns || true
fi
log "eksctl create nodegroup (existing node groups are skipped)"
eksctl create nodegroup -f "$OUT/cluster.yaml"
# (aws eks wait addon-active stops at DEGRADED, which coredns reports until its pods are scheduled)
for i in $(seq 1 60); do
  [ "$($AWS eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name coredns --query addon.status --output text)" = ACTIVE ] && break
  sleep 10
done
$AWS eks update-kubeconfig --name "$CLUSTER_NAME" --alias "$CLUSTER_NAME" > /dev/null

bad=0
chk() { if [ "$2" = "$3" ]; then printf '  %-34s %s\n' "$1" "$2"; else printf '  %-34s %s   <-- expected %s\n' "$1" "$2" "$3"; bad=$((bad+1)); fi; }
C=$($AWS eks describe-cluster --name "$CLUSTER_NAME" --output json)
chk "cluster status" "$(jq -r .cluster.status <<<"$C")" ACTIVE
chk "kubernetes version" "$(jq -r .cluster.version <<<"$C")" "$K8S_VERSION"
chk "endpoint private access" "$(jq -r .cluster.resourcesVpcConfig.endpointPrivateAccess <<<"$C")" true
chk "endpoint public CIDRs" "$(jq -r '.cluster.resourcesVpcConfig.publicAccessCidrs|join(",")' <<<"$C")" "$ADMIN_CIDR"
chk "authentication mode" "$(jq -r .cluster.accessConfig.authenticationMode <<<"$C")" API
ME=$($AWS sts get-caller-identity --query Arn --output text | sed -E 's#:sts::([0-9]+):assumed-role/([^/]+)/.*#:iam::\1:role/\2#')
chk "admin access entry ($(basename "$ME"))" \
  "$($AWS eks list-associated-access-policies --cluster-name "$CLUSTER_NAME" --principal-arn "$ME" --query 'associatedAccessPolicies[].policyArn' --output text 2>/dev/null | tr '\t' '\n' | grep -c AmazonEKSClusterAdminPolicy)" 1
for a in eks-pod-identity-agent vpc-cni kube-proxy coredns; do
  chk "add-on $a" "$($AWS eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name $a --query 'addon.[status,addonVersion]' --output text | tr '\t' ' ')" \
    "ACTIVE $(case $a in eks-pod-identity-agent) echo $ADDON_POD_IDENTITY_VERSION;; vpc-cni) echo $ADDON_VPC_CNI_VERSION;; kube-proxy) echo $ADDON_KUBE_PROXY_VERSION;; coredns) echo $ADDON_COREDNS_VERSION;; esac)"
done
chk "VPC CNI pod identity (aws-node)" "$($AWS eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace kube-system --service-account aws-node --query 'length(associations)' --output text)" 1
kubectl wait --for=condition=Ready nodes -l dsv41.io/pool=cpu --timeout=10m > /dev/null
chk "CPU nodes Ready" "$(kubectl get nodes -l dsv41.io/pool=cpu --no-headers | awk '$2=="Ready"' | wc -l)" "$CPU_NODES"
chk "CPU nodes in $PD_AZ" "$(kubectl get nodes -l dsv41.io/pool=cpu -L topology.kubernetes.io/zone --no-headers | awk -v z="$PD_AZ" '$NF==z' | wc -l)" "$CPU_NODES"
# CoreDNS may have started before the second node joined: restart once so the spread constraint places it
if [ "$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l)" -lt 2 ]; then
  log "CoreDNS replicas share a node: rollout restart so the spread constraint places them"
  kubectl -n kube-system rollout restart deployment coredns > /dev/null
  kubectl -n kube-system rollout status deployment coredns --timeout=5m > /dev/null
fi
# count only the current revision's running pods (a rollout leaves terminating ones for a while)
dns_nodes() { kubectl -n kube-system get pods -l k8s-app=kube-dns -o json | jq -r '.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running") | .spec.nodeName'; }
for i in $(seq 1 30); do [ "$(dns_nodes | wc -l)" = 2 ] && break; sleep 5; done
DNS_NODES=$(dns_nodes)
chk "CoreDNS replicas on distinct nodes" "$(sort -u <<<"$DNS_NODES" | wc -l)" 2
chk "CoreDNS replicas on CPU nodes" "$(for n in $DNS_NODES; do kubectl get node "$n" -o jsonpath='{.metadata.labels.dsv41\.io/pool}{"\n"}'; done | grep -c '^cpu$')" 2
# aws-node runs on every node (the CPU nodes, and the trn2 nodes when 01 is re-run after 03)
ALL_NODES=$(kubectl get nodes --no-headers | wc -l)
chk "aws-node pods Ready" "$(kubectl -n kube-system get ds aws-node -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}')" "$ALL_NODES/$ALL_NODES"
kubectl get nodes -o wide -L dsv41.io/pool,topology.kubernetes.io/zone
kubectl -n kube-system get pods -o wide
[ $bad = 0 ] || die "CREATE_CLUSTER FAIL ($bad checks)"
echo CREATE_CLUSTER OK
