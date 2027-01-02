#!/bin/bash
# 05-deploy-workloads.sh [all|pd|balancer|ingress] (control host, after 04): the serving stack in NAMESPACE.
#   pd        ConfigMaps (VISION, the pod scripts), the ResourceClaimTemplate, the prefill and decode Deployments and
#             their headless Services. Needs IMAGE_URI pinned by digest and the trn2 nodes labelled
#             (label-pd-node.sh); hugepages-2Mi per pod = what the trn2 nodes report as allocatable (HUGEPAGES_2MI to
#             override)
#   balancer  the balancer Deployment (2 replicas, one per CPU node), its PodDisruptionBudget and Service
#   ingress   the ALB Ingress; waits for the load balancer and prints its attributes
# all = pd, ingress, balancer: the Ingress first, so the balancer pods are created with their ALB readiness gate (a
# pod created before its target group exists gets none; `kubectl rollout restart` adds it). Re-running applies the same objects again (kubectl apply). Ends with DEPLOY OK <part>.
source "$(dirname "$0")/lib.sh"
PART=${1:-all}
M=$EKS_DIR/manifests
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export NAMESPACE AWS_REGION MODEL_S3_URI PD_SERVICE_ACCOUNT
export MODEL_NAME=$(basename "$MODEL_PREFIX")
export AWSCLI_IMAGE=${AWSCLI_IMAGE:-public.ecr.aws/aws-cli/aws-cli:2.44.11@sha256:6162148aefc9176c2c8612bd0f6380fbf2ca50b8fe8d0c787a3ff63be155e83a}
export PREFILL_PORT=30000 DECODE_PORT=30001 BOOTSTRAP_PORT=8998
export STARTUP_MINUTES=${STARTUP_MINUTES:-150}; export STARTUP_PROBE_FAILURES=$(( STARTUP_MINUTES * 2 ))
export PRESTOP_SLEEP_S=${PRESTOP_SLEEP_S:-30} BALANCER_GRACE_S=${BALANCER_GRACE_S:-900} ALB_IDLE_TIMEOUT_S=${ALB_IDLE_TIMEOUT_S:-540}
# the internet-facing ALB needs public subnets in at least two AZs, one per AZ: ALB_SUBNET_IDS; with PUBLIC_SUBNETS=true
# it defaults to the node subnets (ALT_SUBNET_ID,PD_SUBNET_ID, the validated layout); with private node subnets it must
# be set
if [ -z "${ALB_SUBNET_IDS:-}" ]; then
  [ "${PUBLIC_SUBNETS:-false}" = true ] || { [ "$PART" != ingress ] && [ "$PART" != all ]; } \
    || die "PUBLIC_SUBNETS=false: set ALB_SUBNET_IDS to two or more public subnets, one per AZ (comma separated)"
  ALB_SUBNET_IDS="$ALT_SUBNET_ID,$PD_SUBNET_ID"
fi
# the ALB admits only ADMIN_CIDR (the /32 01-create-cluster.sh checked); there is no separate setting for it
[ -z "${ALB_INBOUND_CIDRS:-}" ] || [ "$ALB_INBOUND_CIDRS" = "$ADMIN_CIDR" ] \
  || die "ALB_INBOUND_CIDRS=$ALB_INBOUND_CIDRS: the ALB admits only ADMIN_CIDR ($ADMIN_CIDR); unset ALB_INBOUND_CIDRS"
export ALB_SUBNETS=$ALB_SUBNET_IDS ALB_INBOUND_CIDRS=$ADMIN_CIDR
DSV41_ROOT=${DSV41_ROOT:-/mnt/nvme/dsv41}   # the image's DSV41_ROOT (deploy/eks/image/Dockerfile)
need_image() {
  [ -n "${IMAGE_URI:-}" ] || die "IMAGE_URI is empty"
  [[ $IMAGE_URI == *@sha256:* ]] || die "IMAGE_URI must be pinned by digest (...@sha256:...)"
  export IMAGE_URI
}
configmaps() {
  kubectl -n "$NAMESPACE" create configmap dsv41-pd-config --from-literal=VISION="${VISION:-off}" --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n "$NAMESPACE" create configmap dsv41-pd-scripts --from-file="$M/pd-start.sh" --from-file="$M/fetch-model.sh" \
    --dry-run=client -o yaml | kubectl apply -f -
}
mounts() {  # role -> the volumeMounts block (12 spaces deep)
  local R=$1 p
  {
    echo "- { name: data, mountPath: $DSV41_ROOT/models, subPath: models }"
    echo "- { name: data, mountPath: $DSV41_ROOT/logs, subPath: logs }"
    if [ "$R" = prefill ]; then for p in wcache engram cache_clean logs tmp; do
      echo "- { name: data, mountPath: $DSV41_ROOT/prefill/$p, subPath: prefill/$p }"; done
    else for p in store cache logs tmp; do
      echo "- { name: data, mountPath: $DSV41_ROOT/decode/$p, subPath: decode/$p }"; done
    fi
    echo "- { name: scripts, mountPath: /scripts, readOnly: true }"
    echo "- { name: dshm, mountPath: /dev/shm }"
  } | sed 's/^/            /'
}
deploy_pd() {
  need_image
  for R in prefill decode; do
    [ -n "$(kubectl get nodes -l "dsv41.io/pool=trn2,dsv41.io/pd-role=$R" -o name)" ] || log "WARNING: no trn2 node labelled dsv41.io/pd-role=$R yet (label-pd-node.sh): its pod stays Pending"
  done
  if [ -z "${HUGEPAGES_2MI:-}" ]; then
    HUGEPAGES_2MI=$(kubectl get nodes -l dsv41.io/pool=trn2 -o jsonpath='{range .items[*]}{.status.allocatable.hugepages-2Mi}{"\n"}{end}' | sort -h | head -1)
    [ -n "$HUGEPAGES_2MI" ] && [ "$HUGEPAGES_2MI" != 0 ] || die "no trn2 node reports hugepages-2Mi: set HUGEPAGES_2MI"
  fi
  export HUGEPAGES_2MI; log "hugepages-2Mi per PD pod: $HUGEPAGES_2MI"
  configmaps
  render "$M/10-resourceclaimtemplate.yaml.tpl" | kubectl apply -f -
  for R in prefill decode; do
    export ROLE=$R PORT=$([ $R = prefill ] && echo $PREFILL_PORT || echo $DECODE_PORT)
    export PD_MOUNTS=$(mounts $R)
    render "$M/20-pd-server.yaml.tpl" > "$TMP/$R.yaml"
    kubectl apply -f "$TMP/$R.yaml"
  done
}
deploy_balancer() {
  need_image
  configmaps
  # pod readiness gates: balancer pods become Ready only when the ALB target group reports them healthy
  kubectl label namespace "$NAMESPACE" elbv2.k8s.aws/pod-readiness-gate-inject=enabled --overwrite
  render "$M/30-balancer.yaml.tpl" | kubectl apply -f -
  kubectl -n "$NAMESPACE" rollout status deployment dsv41-balancer --timeout=30m
  kubectl -n "$NAMESPACE" get pods -l app.kubernetes.io/name=dsv41-balancer -o wide
}
alb_subnets_public() {  # ALB_SUBNETS: 2 or more subnets of VPC_ID, one per AZ, each with a default route to an internet gateway
  local ids s rt
  IFS=, read -ra ids <<<"$ALB_SUBNETS"
  [ "${#ids[@]}" -ge 2 ] || die "ALB_SUBNET_IDS=$ALB_SUBNETS: give two or more subnet IDs, one per AZ, comma separated"
  [ "$($AWS ec2 describe-subnets --subnet-ids "${ids[@]}" --filters Name=vpc-id,Values="$VPC_ID" \
        --query 'Subnets[].AvailabilityZone' --output text 2>/dev/null | tr '\t' '\n' | sort -u | wc -l)" = "${#ids[@]}" ] \
    || die "ALB_SUBNET_IDS=$ALB_SUBNETS: not ${#ids[@]} subnets of $VPC_ID in ${#ids[@]} different AZs"
  for s in "${ids[@]}"; do
    rt=$($AWS ec2 describe-route-tables --filters Name=association.subnet-id,Values="$s" --query 'RouteTables[0].RouteTableId' --output text)
    [ "$rt" != None ] || rt=$($AWS ec2 describe-route-tables --filters Name=vpc-id,Values="$VPC_ID" Name=association.main,Values=true \
      --query 'RouteTables[0].RouteTableId' --output text)
    [ "$($AWS ec2 describe-route-tables --route-table-ids "$rt" \
          --query "length(RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && starts_with(GatewayId || '', 'igw-')])" --output text)" -ge 1 ] \
      || die "ALB subnet $s has no 0.0.0.0/0 route to an internet gateway (route table $rt): an internet-facing ALB needs public subnets"
  done
  log "ALB subnets $ALB_SUBNETS: ${#ids[@]} AZs, all public"
}
deploy_ingress() {
  alb_subnets_public
  # ADMIN_CIDR must still be what the cluster endpoint admits (set and checked by 01-create-cluster.sh)
  [ "$($AWS eks describe-cluster --name "$CLUSTER_NAME" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text)" = "$ADMIN_CIDR" ] \
    || die "ADMIN_CIDR=$ADMIN_CIDR is not the cluster endpoint's public access CIDR: run 01-create-cluster.sh with this EKS_ENV"
  render "$M/40-ingress.yaml.tpl" | kubectl apply -f -
  local h="" i
  for i in $(seq 1 60); do
    h=$(kubectl -n "$NAMESPACE" get ingress dsv41 -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
    [ -n "$h" ] && break; sleep 10
  done
  [ -n "$h" ] || die "the Ingress got no load balancer (kubectl -n kube-system logs deploy/aws-load-balancer-controller)"
  ARN=$($AWS elbv2 describe-load-balancers --query "LoadBalancers[?DNSName=='$h'].LoadBalancerArn" --output text)
  $AWS elbv2 wait load-balancer-available --load-balancer-arns "$ARN"
  log "ALB ready (its DNS name: kubectl -n $NAMESPACE get ingress dsv41)"
  $AWS elbv2 describe-load-balancer-attributes --load-balancer-arn "$ARN" \
    --query "Attributes[?Key=='idle_timeout.timeout_seconds' || Key=='routing.http.drop_invalid_header_fields.enabled']" --output text
  for tg in $($AWS elbv2 describe-target-groups --load-balancer-arn "$ARN" --query 'TargetGroups[].TargetGroupArn' --output text); do
    $AWS elbv2 describe-target-groups --target-group-arns "$tg" --query 'TargetGroups[0].[TargetType,HealthCheckPath,Protocol,Port]' --output text
    $AWS elbv2 describe-target-group-attributes --target-group-arn "$tg" \
      --query "Attributes[?Key=='load_balancing.algorithm.type' || Key=='deregistration_delay.timeout_seconds']" --output text
    $AWS elbv2 describe-target-health --target-group-arn "$tg" --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output text
  done
}
case $PART in
  pd) deploy_pd ;;
  balancer) deploy_balancer ;;
  ingress) deploy_ingress ;;
  all) deploy_pd; deploy_ingress; deploy_balancer ;;
  *) die "usage: 05-deploy-workloads.sh [all|pd|balancer|ingress]" ;;
esac
echo "DEPLOY OK $PART"
