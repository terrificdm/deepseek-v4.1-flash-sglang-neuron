#!/bin/bash
# teardown.sh --yes (control host): deletes what deploy/eks created, in reverse order. Nothing here touches the
# model bucket, the ECR repository or the Capacity Block (delete those yourself if you want them gone).
#   1. the Ingress (the controller deletes the ALB, its target group and its security groups) and the namespace
#   2. the trn2 node group, then the launch template and the EFA security group
#   3. the cluster with the CPU node group and the add-ons (eksctl delete cluster)
#   4. the IAM roles and the load balancer controller policy of iam/create-iam.sh
# Elastic IPs given in TRN2_EIP_ALLOCATION_IDS are only disassociated by the instance termination, not released.
source "$(dirname "$0")/lib.sh"
[ "${1:-}" = --yes ] || die "this deletes the cluster and its IAM roles: run with --yes"
kubectl -n "$NAMESPACE" delete ingress dsv41 --ignore-not-found --wait=true --timeout=10m || true
kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=true --timeout=15m || true
if $AWS eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" > /dev/null 2>&1; then
  $AWS eks delete-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" > /dev/null
  $AWS eks wait nodegroup-deleted --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP"
fi
LT=$($AWS ec2 describe-launch-templates --filters Name=launch-template-name,Values="$TRN2_LT_NAME" --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null || true)
[ -z "$LT" ] || [ "$LT" = None ] || $AWS ec2 delete-launch-template --launch-template-id "$LT" > /dev/null
SG=$($AWS ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$TRN2_SG_NAME" --query 'SecurityGroups[0].GroupId' --output text)
[ "$SG" = None ] || $AWS ec2 delete-security-group --group-id "$SG"
eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --wait
for r in "$CPU_NODE_ROLE" "$TRN2_NODE_ROLE" "$VPC_CNI_ROLE" "$LBC_ROLE" "$MODEL_READER_ROLE"; do
  $AWS iam get-role --role-name "$r" > /dev/null 2>&1 || continue
  for p in $($AWS iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text); do
    $AWS iam detach-role-policy --role-name "$r" --policy-arn "$p"; done
  for p in $($AWS iam list-role-policies --role-name "$r" --query PolicyNames --output text); do
    $AWS iam delete-role-policy --role-name "$r" --policy-name "$p"; done
  $AWS iam delete-role --role-name "$r"
done
$AWS iam delete-policy --policy-arn "arn:${AWS_PARTITION}:iam::${ACCOUNT_ID}:policy/${LBC_POLICY}" 2>/dev/null || true
echo TEARDOWN OK
