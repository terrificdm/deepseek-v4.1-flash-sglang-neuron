#!/bin/bash
# aws_security_checks.sh <evidence dir> [extra aws_security_checks.py options]: the AWS and cluster configuration checks
# before publishing (IAM least privilege, ECR, S3, cluster endpoint and access entries, pod privileges and Services,
# IMDSv2 and security groups). Read-only. Site values from $EKS_ENV; the role names are the ones
# deploy/eks/scripts/lib.sh derives. ADMIN_PRINCIPAL_ARN: the IAM role with the cluster-admin access entry (default:
# the role of the current AWS credentials). Ends with AWS_SECURITY_OK or AWS_SECURITY_FAILED <checks>.
set -euo pipefail
OUT=${1:?evidence dir}; shift
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
source "$HERE/../scripts/lib.sh"
if [ -z "${ADMIN_PRINCIPAL_ARN:-}" ]; then
  caller=$($AWS sts get-caller-identity --query Arn --output text)
  # an assumed-role session ARN -> the role ARN
  ADMIN_PRINCIPAL_ARN=$(echo "$caller" | sed -E 's#^arn:([^:]+):sts::([0-9]+):assumed-role/([^/]+)/.*#arn:\1:iam::\2:role/\3#')
fi
PI="kube-system/aws-load-balancer-controller=$LBC_ROLE,$NAMESPACE/$PD_SERVICE_ACCOUNT=$MODEL_READER_ROLE"
$AWS iam get-role --role-name "$VPC_CNI_ROLE" > /dev/null 2>&1 && PI="$PI,kube-system/aws-node=$VPC_CNI_ROLE"
ROLES="$CPU_NODE_ROLE,$TRN2_NODE_ROLE,$LBC_ROLE,$MODEL_READER_ROLE"
$AWS iam get-role --role-name "$VPC_CNI_ROLE" > /dev/null 2>&1 && ROLES="$ROLES,$VPC_CNI_ROLE"
LBC_FILE=$(ls "$EKS_DIR"/iam/aws-load-balancer-controller-iam-policy-v*.json | head -1)
LBC_VER=$(basename "$LBC_FILE" .json | sed 's/.*-v//')     # the controller version the policy file comes from
exec python3 "$HERE/aws_security_checks.py" --out "$OUT" --cluster "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --admin-cidr "$ADMIN_CIDR" --admin-principal "$ADMIN_PRINCIPAL_ARN" --image-uri "$IMAGE_URI" \
  --model-s3-uri "$MODEL_S3_URI" --roles "$ROLES" --node-roles "$CPU_NODE_ROLE,$TRN2_NODE_ROLE" \
  --model-reader-role "$MODEL_READER_ROLE" --lbc-role "$LBC_ROLE" --lbc-version "$LBC_VER" \
  --lbc-policy-file "$LBC_FILE" \
  --pod-identity "$PI" --nodegroups "$CPU_NODEGROUP,$TRN2_NODEGROUP" --efa-sg-name "$TRN2_SG_NAME" "$@"
