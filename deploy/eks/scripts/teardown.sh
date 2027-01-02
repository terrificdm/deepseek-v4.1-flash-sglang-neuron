#!/bin/bash
# teardown.sh --plan | --yes (control host): deletes what deploy/eks created, in reverse order, and keeps what a
# rebuild needs.
#   KEPT, never touched: the ECR repository and its images; the S3 bucket and the model under MODEL_S3_URI; the
#     Elastic IP allocations of TRN2_EIP_ALLOCATION_IDS (terminating the trn2 instances only disassociates them; they
#     stay allocated, and billed, until you release them); the Capacity Block; the VPC and its subnets.
#   DELETED:
#     1. the Ingress (the AWS Load Balancer Controller deletes the ALB, its target group and its security groups),
#        then the namespace (the PD and balancer pods; the node-local data on NVMe goes with the trn2 instances)
#     2. the trn2 node group (its instances terminate), then the launch template and the EFA security group
#     3. the cluster with the CPU node group, the add-ons and the Pod Identity associations (eksctl delete cluster)
#     4. the IAM roles of iam/create-iam.sh and the load balancer controller policy
# Ownership: the launch template, the EFA security group, the IAM roles and the controller policy are deleted only when
# they carry the tags the deploy/eks scripts set when they create them (project=dsv41-eks; IAM also
# eks-cluster=<cluster>); a same-named resource without them is left alone and reported as NOT OWNED.
# The cluster and its node groups must carry the tags and settings 01 and 03 create them with, and the cluster may have
# no other node group; otherwise the run stops with TEARDOWN REFUSED before it deletes anything. Only a "not found"
# answer counts as absent: any other error of describe-cluster, list-nodegroups or describe-nodegroup (access denied,
# throttling) stops the run before it deletes anything; all of these queries run before the first deletion. The wait
# after delete-nodegroup is the exception: it ends only on "not found" and retries other errors for up to 60 minutes.
# --plan is read-only: it prints what would be deleted and what is kept. --yes deletes, then checks that the kept
# resources are still there. kubectl must point at this cluster (checked). Ends with TEARDOWN OK or TEARDOWN PLAN OK.
source "$(dirname "$0")/lib.sh"
case "${1:-}" in --yes) PLAN=false ;; --plan) PLAN=true ;; *) die "run with --plan (read-only) or --yes (deletes the cluster and its IAM roles)" ;; esac
run() { if $PLAN; then echo "  would run: $*"; else "$@"; fi; }
ECR_REPO=${IMAGE_URI#*/}; ECR_REPO=${ECR_REPO%%@*}; ECR_REPO=${ECR_REPO%%:*}

kept() {   # the resources teardown must not touch; every one must still exist
  local bad=0 a
  if $AWS ecr describe-repositories --repository-names "$ECR_REPO" > /dev/null 2>&1; then
    log "kept: ECR repository $ECR_REPO ($($AWS ecr describe-images --repository-name "$ECR_REPO" --query 'length(imageDetails)' --output text) images)"
  else echo "  MISSING: ECR repository $ECR_REPO"; bad=1; fi
  if $AWS s3 ls "${MODEL_S3_URI}SHA256SUMS" > /dev/null 2>&1; then log "kept: model and SHA256SUMS under MODEL_S3_URI"
  else echo "  MISSING: ${MODEL_S3_URI}SHA256SUMS"; bad=1; fi
  for a in ${TRN2_EIP_ALLOCATION_IDS:-}; do
    if $AWS ec2 describe-addresses --allocation-ids "$a" > /dev/null 2>&1; then log "kept: Elastic IP allocation $a"
    else echo "  MISSING: Elastic IP allocation $a"; bad=1; fi
  done
  return $bad
}

tags_owned() {  # [cluster] ; tags JSON on stdin -> true when project=dsv41-eks (and eks-cluster=cluster when given)
  jq -e --arg c "${1:-}" '(map({(.Key): .Value}) | add // {}) as $t | $t.project == "dsv41-eks" and ($c == "" or $t["eks-cluster"] == $c)' > /dev/null
}
not_owned() { echo "  NOT OWNED, left alone: $* (no deploy/eks ownership tags)"; }

log "teardown of cluster $CLUSTER_NAME in $AWS_REGION ($($PLAN && echo plan, read-only || echo deleting))"
kept || die "a resource teardown keeps is missing before the start: check EKS_ENV"
# ownership, before anything is deleted: eksctl delete cluster deletes every node group of the cluster, so the cluster
# and each of its node groups must be this deployment's (lib.sh cluster_guard/nodegroup_guard); otherwise the run stops
# with TEARDOWN REFUSED and deletes nothing (the namespace, the node groups and the cluster go only with the cluster).
# cluster_guard returns 1 only on ResourceNotFoundException and stops on any other describe error.
CLUSTER_UP=false TRN2_NG_UP=false
if cluster_guard TEARDOWN; then
  CLUSTER_UP=true
  EP=$($AWS eks describe-cluster --name "$CLUSTER_NAME" --query cluster.endpoint --output text) \
    || die "TEARDOWN: cannot read the endpoint of cluster $CLUSTER_NAME: nothing was deleted"
  [ "$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)" = "$EP" ] \
    || die "kubectl does not point at $CLUSTER_NAME: aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER_NAME"
  NG_LIST=$($AWS eks list-nodegroups --cluster-name "$CLUSTER_NAME" --query nodegroups --output text) \
    || die "TEARDOWN: cannot list the node groups of $CLUSTER_NAME: nothing was deleted"
  for ng in $NG_LIST; do
    case $ng in
      "$CPU_NODEGROUP") nodegroup_guard TEARDOWN "$ng" cpu || true ;;
      "$TRN2_NODEGROUP") if nodegroup_guard TEARDOWN "$ng" trn2; then TRN2_NG_UP=true; fi ;;
      *) echo "  REFUSED: node group $ng is not one of this deployment's ($CPU_NODEGROUP, $TRN2_NODEGROUP): deleting the cluster would delete it"
         die "TEARDOWN REFUSED: nothing was deleted" ;;
    esac
  done
  # the trn2 node group's status is read here, before the first deletion, so that this query cannot stop the run halfway
  if $TRN2_NG_UP; then
    NGS=$($AWS eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" --query nodegroup.status --output text) \
      || die "TEARDOWN: cannot describe node group $TRN2_NODEGROUP: nothing was deleted"
  fi
fi

# 1. Ingress (ALB) and namespace
if $CLUSTER_UP; then
  log "1. Ingress $NAMESPACE/dsv41 (the controller deletes the ALB), then namespace $NAMESPACE"
  run kubectl -n "$NAMESPACE" delete ingress dsv41 --ignore-not-found --wait=true --timeout=10m
  run kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=true --timeout=15m
fi

# 2. trn2 node group, launch template, EFA security group
if $TRN2_NG_UP; then
  log "2. node group $TRN2_NODEGROUP (its trn2 instances terminate)"
  [ "$NGS" = DELETING ] || run $AWS eks delete-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" --query nodegroup.status --output text
  # trn2 instances can take longer to terminate than the CLI waiter allows (20 minutes): wait up to 60 minutes
  if $PLAN; then echo "  would wait until the node group is gone (up to 60 min)"
  else
    end=$(( $(date +%s) + 3600 )) t=$(mktemp)
    # gone only on ResourceNotFoundException; any other error (throttling) is retried
    while $AWS eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" > /dev/null 2> "$t" \
          || ! grep -q ResourceNotFoundException "$t"; do
      [ "$(date +%s)" -lt "$end" ] || die "node group $TRN2_NODEGROUP still exists after 60 min"
      sleep 30
    done
    rm -f "$t"
    log "node group $TRN2_NODEGROUP deleted"
  fi
fi
LT=$($AWS ec2 describe-launch-templates --filters Name=launch-template-name,Values="$TRN2_LT_NAME" --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null || true)
if [ -n "$LT" ] && [ "$LT" != None ] && ! $AWS ec2 describe-launch-templates --launch-template-ids "$LT" --query 'LaunchTemplates[0].Tags' --output json | jq '. // []' | tags_owned; then
  not_owned "launch template $TRN2_LT_NAME ($LT)"; LT=None; fi
if [ -n "$LT" ] && [ "$LT" != None ]; then log "2. launch template $TRN2_LT_NAME"; run $AWS ec2 delete-launch-template --launch-template-id "$LT" --query LaunchTemplate.LaunchTemplateName --output text; fi
SG=$($AWS ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$TRN2_SG_NAME" --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" != None ] && ! $AWS ec2 describe-security-groups --group-ids "$SG" --query 'SecurityGroups[0].Tags' --output json | jq '. // []' | tags_owned; then
  not_owned "security group $TRN2_SG_NAME ($SG)"; SG=None; fi
if [ "$SG" != None ]; then
  log "2. security group $TRN2_SG_NAME"
  if $PLAN; then echo "  would run: $AWS ec2 delete-security-group --group-id $SG (retried while network interfaces of terminated instances remain)"
  else   # the interfaces of terminated instances can stay attached to the group for a few minutes
    for i in $(seq 1 30); do $AWS ec2 delete-security-group --group-id "$SG" 2> /dev/null && break; [ "$i" -lt 30 ] || die "security group $SG still in use"; sleep 20; done
  fi
fi

# 3. cluster, CPU node group, add-ons
if $CLUSTER_UP; then log "3. cluster $CLUSTER_NAME with node group $CPU_NODEGROUP and the add-ons"; run eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --wait; fi

# 4. IAM roles and the controller policy
for r in "$CPU_NODE_ROLE" "$TRN2_NODE_ROLE" "$VPC_CNI_ROLE" "$LBC_ROLE" "$MODEL_READER_ROLE"; do
  $AWS iam get-role --role-name "$r" > /dev/null 2>&1 || continue
  $AWS iam list-role-tags --role-name "$r" --query Tags --output json | tags_owned "$CLUSTER_NAME" || { not_owned "IAM role $r"; continue; }
  log "4. IAM role $r"
  for p in $($AWS iam list-instance-profiles-for-role --role-name "$r" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
    run $AWS iam remove-role-from-instance-profile --instance-profile-name "$p" --role-name "$r"; done
  for p in $($AWS iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text); do
    run $AWS iam detach-role-policy --role-name "$r" --policy-arn "$p"; done
  for p in $($AWS iam list-role-policies --role-name "$r" --query PolicyNames --output text); do
    run $AWS iam delete-role-policy --role-name "$r" --policy-name "$p"; done
  run $AWS iam delete-role --role-name "$r"
done
LBC_POLICY_ARN="arn:${AWS_PARTITION}:iam::${ACCOUNT_ID}:policy/${LBC_POLICY}"
if $AWS iam get-policy --policy-arn "$LBC_POLICY_ARN" > /dev/null 2>&1 \
   && ! $AWS iam list-policy-tags --policy-arn "$LBC_POLICY_ARN" --query Tags --output json | tags_owned "$CLUSTER_NAME"; then
  not_owned "IAM policy $LBC_POLICY"
elif $AWS iam get-policy --policy-arn "$LBC_POLICY_ARN" > /dev/null 2>&1; then
  log "4. IAM policy $LBC_POLICY"
  for v in $($AWS iam list-policy-versions --policy-arn "$LBC_POLICY_ARN" --query 'Versions[?!IsDefaultVersion].VersionId' --output text); do
    run $AWS iam delete-policy-version --policy-arn "$LBC_POLICY_ARN" --version-id "$v"; done
  run $AWS iam delete-policy --policy-arn "$LBC_POLICY_ARN"
fi

# what is left: the kept resources, and anything the load balancer controller may have left behind
kept || die "a resource teardown keeps is missing"
if ! $PLAN; then
  left=$($AWS ec2 describe-security-groups --filters Name=tag:elbv2.k8s.aws/cluster,Values="$CLUSTER_NAME" --query 'SecurityGroups[].GroupId' --output text)
  [ -z "$left" ] || echo "  left behind by the load balancer controller (delete by hand): security groups $left"
fi
$PLAN && echo "TEARDOWN PLAN OK" || echo "TEARDOWN OK"
