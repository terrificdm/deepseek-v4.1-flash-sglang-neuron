# lib.sh: sourced by the deploy/eks scripts. Loads the site values from $EKS_ENV (a filled-in copy of env.example kept
# outside the repository), derives the account ID and the cluster ARN, and provides small helpers.
set -euo pipefail
: "${EKS_ENV:?set EKS_ENV to your filled-in copy of deploy/eks/scripts/env.example}"
# shellcheck disable=SC1090
source "$EKS_ENV"
EKS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)   # deploy/eks
AWS=${AWS_CLI:-aws}
export AWS_REGION AWS_DEFAULT_REGION=$AWS_REGION
AWS_PARTITION=${AWS_PARTITION:-aws}
ACCOUNT_ID=${ACCOUNT_ID:-$($AWS sts get-caller-identity --query Account --output text)}
CLUSTER_ARN="arn:${AWS_PARTITION}:eks:${AWS_REGION}:${ACCOUNT_ID}:cluster/${CLUSTER_NAME}"
# IAM names (one set per cluster)
CPU_NODE_ROLE=${CLUSTER_NAME}-node-cpu
TRN2_NODE_ROLE=${CLUSTER_NAME}-node-trn2
VPC_CNI_ROLE=${CLUSTER_NAME}-vpc-cni
LBC_ROLE=${CLUSTER_NAME}-aws-lbc
LBC_POLICY=${CLUSTER_NAME}-AWSLoadBalancerControllerIAMPolicy
MODEL_READER_ROLE=${CLUSTER_NAME}-model-reader
PD_SERVICE_ACCOUNT=${PD_SERVICE_ACCOUNT:-dsv41-pd}
TRN2_SG_NAME=${CLUSTER_NAME}-trn2-efa
TRN2_LT_NAME=${CLUSTER_NAME}-trn2
TRN2_NODEGROUP=${TRN2_NODEGROUP:-trn2-pd}
CPU_NODEGROUP=${CPU_NODEGROUP:-cpu-system}
# model location split into bucket and key prefix
MODEL_BUCKET=$(echo "$MODEL_S3_URI" | sed -E 's#^s3://([^/]+)/.*#\1#')
MODEL_PREFIX=$(echo "$MODEL_S3_URI" | sed -E 's#^s3://[^/]+/##')
case $MODEL_PREFIX in */) ;; *) echo "MODEL_S3_URI must end with /" >&2; exit 1 ;; esac
export CLUSTER_NAME K8S_VERSION VPC_ID PD_AZ PD_SUBNET_ID ALT_AZ ALT_SUBNET_ID ADMIN_CIDR CPU_INSTANCE_TYPE CPU_NODES \
  TRN2_INSTANCE_TYPE TRN2_NODES TRN2_CAPACITY_RESERVATION_ID NAMESPACE ACCOUNT_ID AWS_PARTITION CLUSTER_ARN \
  CPU_NODE_ROLE TRN2_NODE_ROLE VPC_CNI_ROLE LBC_ROLE MODEL_READER_ROLE PD_SERVICE_ACCOUNT MODEL_BUCKET MODEL_PREFIX \
  MODEL_S3_URI TRN2_NODEGROUP CPU_NODEGROUP

log() { echo "[$(date -u +%H:%M:%SZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
role_arn() { echo "arn:${AWS_PARTITION}:iam::${ACCOUNT_ID}:role/$1"; }
# render TEMPLATE: substitute only the ${VARS} named in the template (other $ signs stay as they are)
render() {
  local vars
  vars=$(grep -oE '\$\{[A-Z0-9_]+\}' "$1" | sort -u | tr '\n' ' ')
  envsubst "$vars" < "$1"
}

# Ownership of an existing cluster or managed node group: the tags and settings the deploy/eks scripts create them
# with. A same-named cluster or node group without them is not this deployment's, and no script changes or deletes it.
cluster_refusals() {  # describe-cluster JSON on stdin -> one line per mismatch (none: this deployment's cluster)
  jq -r --arg n "$CLUSTER_NAME" --arg v "$VPC_ID" --arg k "$K8S_VERSION" '.cluster | (.tags // {}) as $t |
    (if $t.project != "dsv41-eks" then "tag project=dsv41-eks missing" else empty end),
    (if $t["alpha.eksctl.io/cluster-name"] != $n then "tag alpha.eksctl.io/cluster-name=\($n) missing (not created by eksctl)" else empty end),
    (if .resourcesVpcConfig.vpcId != $v then "VPC \(.resourcesVpcConfig.vpcId), expected VPC_ID \($v)" else empty end),
    (if .version != $k then "Kubernetes \(.version), expected K8S_VERSION \($k)" else empty end)'
}
nodegroup_refusals() {  # cpu|trn2 ; describe-nodegroup JSON on stdin -> one line per mismatch
  local role cap lt=""
  case $1 in
    cpu) role=$(role_arn "$CPU_NODE_ROLE") cap=ON_DEMAND ;;
    trn2) role=$(role_arn "$TRN2_NODE_ROLE") cap=CAPACITY_BLOCK lt=$TRN2_LT_NAME ;;
  esac
  jq -r --arg p "$1" --arg r "$role" --arg c "$cap" --arg l "$lt" --arg s "$PD_SUBNET_ID" '.nodegroup |
    (if (.tags // {}).project != "dsv41-eks" then "tag project=dsv41-eks missing" else empty end),
    (if .nodeRole != $r then "node role \(.nodeRole | split("/") | last), expected \($r | split("/") | last)" else empty end),
    (if .capacityType != $c then "capacity type \(.capacityType), expected \($c)" else empty end),
    (if .subnets != [$s] then "subnets \(.subnets | join(",")), expected PD_SUBNET_ID \($s)" else empty end),
    (if (.labels // {})["dsv41.io/pool"] != $p then "label dsv41.io/pool=\($p) missing" else empty end),
    (if $l != "" and (.launchTemplate.name // "") != $l then "launch template \(.launchTemplate.name // "none"), expected \($l)" else empty end)'
}
cluster_guard() {  # RESULT -> 0: CLUSTER_NAME exists and is this deployment's; 1: it does not exist; else stops (REFUSED,
                   # or any describe error other than not found)
  local j r e t
  t=$(mktemp)
  if ! j=$($AWS eks describe-cluster --name "$CLUSTER_NAME" --output json 2> "$t"); then
    e=$(cat "$t"); rm -f "$t"; grep -q ResourceNotFoundException <<<"$e" && return 1
    die "$1: cannot describe cluster $CLUSTER_NAME: $e"
  fi
  rm -f "$t"
  r=$(cluster_refusals <<<"$j") || r="cannot read the describe-cluster output"
  if [ -n "$r" ]; then
    sed "s/^/  REFUSED: cluster $CLUSTER_NAME: /" <<<"$r"
    die "$1 REFUSED: cluster $CLUSTER_NAME exists and was not created by these scripts with this EKS_ENV; nothing was changed"
  fi
  log "guard: cluster $CLUSTER_NAME exists, owned (tags, VPC, version)"
}
nodegroup_guard() {  # RESULT NODEGROUP cpu|trn2 -> 0: exists and is this deployment's; 1: does not exist; else stops REFUSED
  local j r e t
  t=$(mktemp)
  if ! j=$($AWS eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$2" --output json 2> "$t"); then
    e=$(cat "$t"); rm -f "$t"; grep -q ResourceNotFoundException <<<"$e" && return 1
    die "$1: cannot describe node group $2: $e"
  fi
  rm -f "$t"
  r=$(nodegroup_refusals "$3" <<<"$j") || r="cannot read the describe-nodegroup output"
  if [ -n "$r" ]; then
    sed "s/^/  REFUSED: node group $2: /" <<<"$r"
    die "$1 REFUSED: node group $2 exists and was not created by these scripts with this EKS_ENV; nothing was changed"
  fi
  log "guard: node group $2 exists, owned (tag, role, capacity type, subnet, label)"
}
