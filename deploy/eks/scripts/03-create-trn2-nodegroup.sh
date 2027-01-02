#!/bin/bash
# 03-create-trn2-nodegroup.sh <desired> (control host, after 02 and 04): the trn2 managed node group on the Capacity
# Block, or a new desired size for it. The Capacity Block must have <desired> free instances (describe-capacity-
# reservations AvailableInstanceCount); otherwise the Auto Scaling group reports launch errors until capacity frees.
# Then (public subnets only) attach-trn2-eip.sh, waits for the nodes, and runs check-trn2-node.sh on each node.
#   TRN2_LT_ID / TRN2_LT_VERSION: from 02 (looked up by name when unset, latest version)
#   TRN2_AMI_RELEASE_VERSION: the EKS AL2023 Neuron AMI release, read from SSM when unset
# Before any change, the cluster and an existing node group of this name must be this deployment's (the tags and
# settings 01 and this script create them with); otherwise it stops with TRN2_NODEGROUP REFUSED. --check runs only
# that guard (TRN2_NODEGROUP CHECK OK).
# Ends with TRN2_NODEGROUP OK <ready>/<desired>.
source "$(dirname "$0")/lib.sh"
if [ "${1:-}" = --check ]; then CHECK_ONLY=true
else
  CHECK_ONLY=false
  export TRN2_DESIRED=${1:?usage: 03-create-trn2-nodegroup.sh <desired node count, 0 to TRN2_NODES> | --check}
  [ "$TRN2_DESIRED" -le "$TRN2_NODES" ] || die "desired $TRN2_DESIRED > TRN2_NODES $TRN2_NODES"
fi
cluster_guard TRN2_NODEGROUP || die "cluster $CLUSTER_NAME does not exist: run 01-create-cluster.sh first"
nodegroup_guard TRN2_NODEGROUP "$TRN2_NODEGROUP" trn2 || log "guard: node group $TRN2_NODEGROUP does not exist yet"
if $CHECK_ONLY; then echo "TRN2_NODEGROUP CHECK OK"; exit 0; fi
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export TRN2_NODE_ROLE_ARN=$(role_arn "$TRN2_NODE_ROLE")
if [ -z "${TRN2_LT_ID:-}" ]; then
  TRN2_LT_ID=$($AWS ec2 describe-launch-templates --filters Name=launch-template-name,Values="$TRN2_LT_NAME" --query 'LaunchTemplates[0].LaunchTemplateId' --output text)
  TRN2_LT_VERSION=$($AWS ec2 describe-launch-templates --launch-template-ids "$TRN2_LT_ID" --query 'LaunchTemplates[0].LatestVersionNumber' --output text)
fi
export TRN2_LT_ID TRN2_LT_VERSION
SSM=/aws/service/eks/optimized-ami/${K8S_VERSION}/amazon-linux-2023/x86_64/neuron/recommended
AMI=$($AWS ssm get-parameter --name "$SSM" --query Parameter.Value --output text)
export TRN2_AMI_RELEASE_VERSION=${TRN2_AMI_RELEASE_VERSION:-$(jq -r .release_version <<<"$AMI")}
log "EKS AL2023 Neuron AMI for $K8S_VERSION (SSM $SSM): $(jq -r '.image_id + " " + .image_name' <<<"$AMI"); release $TRN2_AMI_RELEASE_VERSION"
CR=$($AWS ec2 describe-capacity-reservations --capacity-reservation-ids "$TRN2_CAPACITY_RESERVATION_ID" \
  --query 'CapacityReservations[0].[State,AvailableInstanceCount,TotalInstanceCount,EndDate]' --output text)
log "Capacity Block $TRN2_CAPACITY_RESERVATION_ID: state/available/total/end = $CR"

if ! $AWS eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" > /dev/null 2>&1; then
  render "$EKS_DIR/nodegroup/trn2-nodegroup.json.tpl" > "$TMP/ng.json"; jq -e . "$TMP/ng.json" > /dev/null
  $AWS eks create-nodegroup --cli-input-json "file://$TMP/ng.json" --query 'nodegroup.[nodegroupName,status]' --output text
  log "node group $TRN2_NODEGROUP created (desired $TRN2_DESIRED, launch template $TRN2_LT_ID v$TRN2_LT_VERSION)"
else
  $AWS eks update-nodegroup-config --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" \
    --scaling-config "minSize=0,maxSize=$TRN2_NODES,desiredSize=$TRN2_DESIRED" --query 'update.[id,status]' --output text
  log "node group $TRN2_NODEGROUP: desired size -> $TRN2_DESIRED"
fi

if [ "${PUBLIC_SUBNETS:-false}" = true ]; then bash "$(dirname "$0")/attach-trn2-eip.sh" 1800; fi
$AWS eks wait nodegroup-active --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" || true
$AWS eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" \
  --query 'nodegroup.{status:status,capacityType:capacityType,amiType:amiType,release:releaseVersion,scaling:scalingConfig,health:health.issues}' --output json
log "waiting for $TRN2_DESIRED trn2 node(s) Ready"
end=$(( $(date +%s) + 1800 ))
until [ "$(kubectl get nodes -l dsv41.io/pool=trn2 --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l)" -ge "$TRN2_DESIRED" ]; do
  [ "$(date +%s)" -lt "$end" ] || { kubectl get nodes -l dsv41.io/pool=trn2; die "trn2 nodes not Ready after 30 min"; }
  sleep 20
done
ready=0
for n in $(kubectl get nodes -l dsv41.io/pool=trn2 -o jsonpath='{.items[*].metadata.name}'); do
  bash "$(dirname "$0")/check-trn2-node.sh" "$n" && ready=$((ready+1))
done
[ $ready -ge "$TRN2_DESIRED" ] || die "TRN2_NODEGROUP FAIL: $ready of $TRN2_DESIRED nodes pass check-trn2-node.sh"
echo "TRN2_NODEGROUP OK $ready/$TRN2_DESIRED"
