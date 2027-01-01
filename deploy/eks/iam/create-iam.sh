#!/bin/bash
# create-iam.sh (control host; IAM admin rights; idempotent): the IAM roles of the deployment, least privilege.
#   <cluster>-node-cpu, <cluster>-node-trn2   EC2 node roles: AmazonEKSWorkerNodePolicy + AmazonEC2ContainerRegistryPullOnly
#                                             (no CNI policy: the VPC CNI gets its own role; no SSM, no S3)
#   <cluster>-vpc-cni                         Pod Identity for kube-system/aws-node: AmazonEKS_CNI_Policy
#   <cluster>-aws-lbc                         Pod Identity for kube-system/aws-load-balancer-controller: the controller's
#                                             published policy (iam/aws-load-balancer-controller-iam-policy-v3.8.0.json)
#   <cluster>-model-reader                    Pod Identity for <namespace>/dsv41-pd: s3:GetObject on the model prefix and
#                                             s3:ListBucket limited to that prefix, nothing else
# Every Pod Identity trust policy accepts only pods.eks.amazonaws.com acting for this account and this cluster
# (aws:SourceAccount, aws:SourceArn) and only the one namespace/service account (session tags). The roles can exist
# before the cluster: the cluster ARN is known from its name. The cluster service role is created by eksctl
# (AmazonEKSClusterPolicy). Ends with CREATE_IAM OK.
source "$(dirname "$0")/../scripts/lib.sh"
IAM_DIR=$EKS_DIR/iam
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
LBC_POLICY_FILE=$IAM_DIR/aws-load-balancer-controller-iam-policy-v3.8.0.json
LBC_POLICY_SHA256=9b0312b44e72f940570984b72d4f28b964dc8526cbb5ddd58033a5e8541a6b3d  # docs/install/iam_policy.json @ v3.8.0
echo "$LBC_POLICY_SHA256  $LBC_POLICY_FILE" | sha256sum -c - > /dev/null || die "LBC policy file differs from the v3.8.0 release"
TAGS="Key=project,Value=dsv41-eks Key=eks-cluster,Value=$CLUSTER_NAME"

ensure_role() {  # name trust-file description
  if $AWS iam get-role --role-name "$1" > /dev/null 2>&1; then
    $AWS iam update-assume-role-policy --role-name "$1" --policy-document "file://$2"
    log "role $1: exists, trust policy updated"
  else
    $AWS iam create-role --role-name "$1" --assume-role-policy-document "file://$2" --description "$3" \
      --max-session-duration 3600 --tags $TAGS > /dev/null
    log "role $1: created"
  fi
}
attach() { $AWS iam attach-role-policy --role-name "$1" --policy-arn "arn:${AWS_PARTITION}:iam::aws:policy/$2"; }
pod_trust() {  # namespace serviceaccount -> file
  POD_NAMESPACE=$1 POD_SERVICE_ACCOUNT=$2 render "$IAM_DIR/pod-identity-trust.json.tpl" > "$TMP/trust-$1-$2.json"
  jq -e . "$TMP/trust-$1-$2.json" > /dev/null
  echo "$TMP/trust-$1-$2.json"
}

# node roles
for r in "$CPU_NODE_ROLE" "$TRN2_NODE_ROLE"; do
  ensure_role "$r" "$IAM_DIR/node-trust.json" "EKS $CLUSTER_NAME managed node group role"
  attach "$r" AmazonEKSWorkerNodePolicy
  attach "$r" AmazonEC2ContainerRegistryPullOnly
done

# VPC CNI (aws-node)
ensure_role "$VPC_CNI_ROLE" "$(pod_trust kube-system aws-node)" "EKS $CLUSTER_NAME VPC CNI (Pod Identity)"
attach "$VPC_CNI_ROLE" AmazonEKS_CNI_Policy

# AWS Load Balancer Controller
LBC_POLICY_ARN="arn:${AWS_PARTITION}:iam::${ACCOUNT_ID}:policy/${LBC_POLICY}"
if $AWS iam get-policy --policy-arn "$LBC_POLICY_ARN" > /dev/null 2>&1; then
  cur=$($AWS iam get-policy --policy-arn "$LBC_POLICY_ARN" --query Policy.DefaultVersionId --output text)
  if ! diff -q <($AWS iam get-policy-version --policy-arn "$LBC_POLICY_ARN" --version-id "$cur" \
        --query PolicyVersion.Document --output json | jq -S .) <(jq -S . "$LBC_POLICY_FILE") > /dev/null; then
    die "$LBC_POLICY exists with a different document: delete old versions or update it by hand"
  fi
  log "policy $LBC_POLICY: exists, same document"
else
  $AWS iam create-policy --policy-name "$LBC_POLICY" --policy-document "file://$LBC_POLICY_FILE" \
    --description "AWS Load Balancer Controller v3.8.0 (published policy)" --tags $TAGS > /dev/null
  log "policy $LBC_POLICY: created"
fi
ensure_role "$LBC_ROLE" "$(pod_trust kube-system aws-load-balancer-controller)" "EKS $CLUSTER_NAME AWS Load Balancer Controller (Pod Identity)"
$AWS iam attach-role-policy --role-name "$LBC_ROLE" --policy-arn "$LBC_POLICY_ARN"

# model reader (the PD pods' init step)
ensure_role "$MODEL_READER_ROLE" "$(pod_trust "$NAMESPACE" "$PD_SERVICE_ACCOUNT")" "EKS $CLUSTER_NAME read-only model download (Pod Identity)"
render "$IAM_DIR/model-read-policy.json.tpl" > "$TMP/model-read.json"; jq -e . "$TMP/model-read.json" > /dev/null
$AWS iam put-role-policy --role-name "$MODEL_READER_ROLE" --policy-name model-read-only --policy-document "file://$TMP/model-read.json"

for r in "$CPU_NODE_ROLE" "$TRN2_NODE_ROLE" "$VPC_CNI_ROLE" "$LBC_ROLE" "$MODEL_READER_ROLE"; do
  echo "  $r: managed=[$($AWS iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyName' --output text | tr '\t' ',')] inline=[$($AWS iam list-role-policies --role-name "$r" --query PolicyNames --output text | tr '\t' ',')]"
done
echo CREATE_IAM OK
