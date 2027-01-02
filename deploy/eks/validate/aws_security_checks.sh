#!/bin/bash
# aws_security_checks.sh <evidence dir> [extra aws_security_checks.py options]: the AWS and cluster configuration checks
# before publishing (IAM least privilege, ECR, S3, cluster endpoint and access entries, pod privileges and Services,
# IMDSv2 and security groups). Read-only; transient read errors are retried a bounded number of times. Site values from $EKS_ENV; the role names are the ones
# deploy/eks/scripts/lib.sh derives. ADMIN_PRINCIPAL_ARN: the IAM role with the cluster-admin access entry (default:
# the role of the current AWS credentials, looked up by the checker). Ends with AWS_SECURITY_OK, AWS_SECURITY_FAILED <checks>, or
# AWS_SECURITY_ERROR <reason> (a query gave no stable result: not evaluated, blocks publishing).
set -euo pipefail
OUT=${1:?evidence dir}; shift
HERE=$(cd "$(dirname "$0")" && pwd)
# every AWS query, including the account lookup that lib.sh would make, goes through the Python checker's bounded
# retries and its call log
: "${EKS_ENV:?set EKS_ENV}"
if [ -z "${ACCOUNT_ID:-}" ]; then
  # shellcheck disable=SC1090
  ACCOUNT_ID=$(set -a; source "$EKS_ENV"; python3 "$HERE/aws_security_checks.py" --out "$OUT" --whoami | tail -1) \
    || { echo "AWS_SECURITY_ERROR caller identity"; exit 2; }
  export ACCOUNT_ID
fi
# shellcheck disable=SC1091
source "$HERE/../scripts/lib.sh"
PI="kube-system/aws-load-balancer-controller=$LBC_ROLE,$NAMESPACE/$PD_SERVICE_ACCOUNT=$MODEL_READER_ROLE"
PI="$PI,kube-system/aws-node=$VPC_CNI_ROLE"
ROLES="$CPU_NODE_ROLE,$TRN2_NODE_ROLE,$LBC_ROLE,$MODEL_READER_ROLE,$VPC_CNI_ROLE"
LBC_FILE=$(ls "$EKS_DIR"/iam/aws-load-balancer-controller-iam-policy-v*.json | head -1)
LBC_VER=$(basename "$LBC_FILE" .json | sed 's/.*-v//')     # the controller version the policy file comes from
[ "$LBC_VER" = "$LBC_CHART_VERSION" ] || { echo "AWS_SECURITY_ERROR policy file v$LBC_VER, chart $LBC_CHART_VERSION"; exit 2; }
# the policy hash that create-iam.sh registers, and the add-on versions that 01-create-cluster.sh pins
LBC_SHA=$(sed -nE 's/^LBC_POLICY_SHA256=([0-9a-f]{64}).*/\1/p' "$EKS_DIR/iam/create-iam.sh")
eval "$(grep -E '^export ADDON_[A-Z_]+_VERSION=' "$EKS_DIR/scripts/01-create-cluster.sh")"
ADDONS="vpc-cni=$ADDON_VPC_CNI_VERSION,kube-proxy=$ADDON_KUBE_PROXY_VERSION,eks-pod-identity-agent=$ADDON_POD_IDENTITY_VERSION"
exec python3 "$HERE/aws_security_checks.py" --out "$OUT" --cluster "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --admin-cidr "$ADMIN_CIDR" --admin-principal "${ADMIN_PRINCIPAL_ARN:-}" --image-uri "$IMAGE_URI" \
  --model-s3-uri "$MODEL_S3_URI" --roles "$ROLES" --node-roles "$CPU_NODE_ROLE,$TRN2_NODE_ROLE" \
  --model-reader-role "$MODEL_READER_ROLE" --lbc-role "$LBC_ROLE" --lbc-version "$LBC_VER" \
  --lbc-policy-file "$LBC_FILE" --lbc-policy-sha256 "$LBC_SHA" --region "$AWS_REGION" --addon-versions "$ADDONS" \
  --neuron-chart-version "$NEURON_HELM_CHART_VERSION" \
  --pod-identity "$PI" --nodegroups "$CPU_NODEGROUP,$TRN2_NODEGROUP" --efa-sg-name "$TRN2_SG_NAME" "$@"
