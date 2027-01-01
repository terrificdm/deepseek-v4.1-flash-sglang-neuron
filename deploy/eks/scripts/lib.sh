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
