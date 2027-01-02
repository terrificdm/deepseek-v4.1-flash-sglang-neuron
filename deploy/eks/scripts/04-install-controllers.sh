#!/bin/bash
# 04-install-controllers.sh (control host, after 01): the cluster components, pinned, with their checks.
#   Pod Identity associations  kube-system/aws-load-balancer-controller -> <cluster>-aws-lbc,
#                              <NAMESPACE>/dsv41-pd -> <cluster>-model-reader (the namespace and service account are
#                              created here; the association can exist before the pods)
#   AWS Load Balancer Controller  eks/aws-load-balancer-controller LBC_CHART_VERSION, 2 replicas on the CPU nodes,
#                              region and VPC ID given (no IMDS lookup), Pod Identity (no IRSA annotation)
#   Neuron DRA driver          oci://public.ecr.aws/neuron/neuron-helm-chart NEURON_HELM_CHART_VERSION with
#                              draDriver.enabled=true, as the Neuron DRA docs install it (the chart then renders no
#                              Neuron device plugin). Its kubelet plugin and the chart's Neuron node problem detector
#                              are DaemonSets that select only Neuron instance types; the detector's namespace
#                              neuron-healthcheck-system must exist first.
#   EFA DRA driver (DRANET)    eks/aws-dranet DRANET_CHART_VERSION: DaemonSet on EFA instance types only, DeviceClass
#                              efa.networking.k8s.aws (driver dra.net). The chart's default tolerations are empty, so it
#                              is given a toleration for the trn2 node group's taint aws.amazon.com/neuron:NoSchedule;
#                              without it no EFA device is published on the trn2 nodes.
# None of these has a controller Deployment except the load balancer controller. Idempotent (helm upgrade --install).
# Before any change, an existing Pod Identity association for either service account must be the one this script
# creates (the expected role, no target role, tag project=dsv41-eks); otherwise it stops with INSTALL_CONTROLLERS
# REFUSED. --check runs only that guard (INSTALL_CONTROLLERS CHECK OK).
# Ends with INSTALL_CONTROLLERS OK.
source "$(dirname "$0")/lib.sh"
case "${1:-}" in --check) CHECK_ONLY=true ;; "") CHECK_ONLY=false ;; *) die "usage: 04-install-controllers.sh [--check]" ;; esac
bad=0
refused=0
assoc_guard() {  # namespace serviceaccount role
  local ids id j have
  ids=$($AWS eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$1" --service-account "$2" \
    --query 'associations[].associationId' --output text)
  if [ -z "$ids" ] || [ "$ids" = None ]; then log "guard: no Pod Identity association $1/$2 yet (created below)"; return; fi
  for id in $ids; do
    j=$($AWS eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$id" --output json)
    have=$(jq -r '.association | "role \(.roleArn | split("/") | last), target role \(.targetRoleArn // "none"), tag project=\(.tags.project // "none")"' <<<"$j")
    if [ "$have" = "role $3, target role none, tag project=dsv41-eks" ] && [ "$(jq -r .association.roleArn <<<"$j")" = "$(role_arn "$3")" ]; then
      log "guard: Pod Identity association $1/$2 -> $3, owned"
    else
      echo "  REFUSED: Pod Identity association $1/$2 ($id) has $have; expected role $3, target role none, tag project=dsv41-eks (delete it or use another CLUSTER_NAME)"
      refused=$((refused+1))
    fi
  done
}
assoc_guard kube-system aws-load-balancer-controller "$LBC_ROLE"
assoc_guard "$NAMESPACE" "$PD_SERVICE_ACCOUNT" "$MODEL_READER_ROLE"
[ $refused = 0 ] || die "INSTALL_CONTROLLERS REFUSED ($refused): nothing was changed"
if $CHECK_ONLY; then echo "INSTALL_CONTROLLERS CHECK OK"; exit 0; fi
chk() { if [ "$2" = "$3" ]; then printf '  %-40s %s\n' "$1" "$2"; else printf '  %-40s %s   <-- expected %s\n' "$1" "$2" "$3"; bad=$((bad+1)); fi; }
assoc() {  # namespace serviceaccount role
  local n
  n=$($AWS eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$1" --service-account "$2" --query 'length(associations)' --output text)
  if [ "$n" = 0 ]; then
    $AWS eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --namespace "$1" --service-account "$2" \
      --role-arn "$(role_arn "$3")" --tags project=dsv41-eks --query 'association.associationId' --output text > /dev/null
    log "Pod Identity association $1/$2 -> $3 created"
  else log "Pod Identity association $1/$2 exists"; fi
}
assoc kube-system aws-load-balancer-controller "$LBC_ROLE"
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - > /dev/null
kubectl -n "$NAMESPACE" create serviceaccount "$PD_SERVICE_ACCOUNT" --dry-run=client -o yaml | kubectl apply -f - > /dev/null
assoc "$NAMESPACE" "$PD_SERVICE_ACCOUNT" "$MODEL_READER_ROLE"

helm repo add eks https://aws.github.io/eks-charts > /dev/null 2>&1 || true
helm repo update eks > /dev/null

log "AWS Load Balancer Controller chart $LBC_CHART_VERSION"
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller --version "$LBC_CHART_VERSION" \
  -n kube-system --set clusterName="$CLUSTER_NAME" --set region="$AWS_REGION" --set vpcId="$VPC_ID" \
  --set serviceAccount.create=true --set serviceAccount.name=aws-load-balancer-controller \
  --set replicaCount=2 --set-string 'nodeSelector.dsv41\.io/pool=cpu' --wait --timeout 10m > /dev/null
kubectl -n kube-system rollout status deployment aws-load-balancer-controller --timeout=5m > /dev/null

log "Neuron Helm chart $NEURON_HELM_CHART_VERSION (DRA driver)"
kubectl create namespace neuron-healthcheck-system --dry-run=client -o yaml | kubectl apply -f - > /dev/null
helm upgrade --install neuron-helm-chart oci://public.ecr.aws/neuron/neuron-helm-chart --version "$NEURON_HELM_CHART_VERSION" \
  --set "draDriver.enabled=true" > /dev/null

log "EFA DRA driver (aws-dranet) chart $DRANET_CHART_VERSION"
helm upgrade --install aws-dranet eks/aws-dranet --version "$DRANET_CHART_VERSION" --namespace kube-system \
  --set 'tolerations[0].key=aws.amazon.com/neuron' --set 'tolerations[0].operator=Exists' \
  --set 'tolerations[0].effect=NoSchedule' > /dev/null

# checks
chk "LBC ready replicas" "$(kubectl -n kube-system get deploy aws-load-balancer-controller -o jsonpath='{.status.readyReplicas}')" 2
chk "LBC pods on CPU nodes" "$(kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-load-balancer-controller -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
  | xargs -I{} kubectl get node {} -o jsonpath='{.metadata.labels.dsv41\.io/pool}{"\n"}' | grep -c '^cpu$')" 2
chk "LBC uses Pod Identity" "$(kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-load-balancer-controller -o jsonpath='{.items[0].spec.containers[0].env[?(@.name=="AWS_CONTAINER_CREDENTIALS_FULL_URI")].value}' | grep -c 169.254.170.23)" 1
chk "IngressClass alb" "$(kubectl get ingressclass alb -o jsonpath='{.spec.controller}')" ingress.k8s.aws/alb
chk "DeviceClass neuron.aws.com" "$(kubectl get deviceclass neuron.aws.com -o name 2>/dev/null)" deviceclass.resource.k8s.io/neuron.aws.com
chk "DeviceClass efa.networking.k8s.aws" "$(kubectl get deviceclass efa.networking.k8s.aws -o name 2>/dev/null)" deviceclass.resource.k8s.io/efa.networking.k8s.aws
chk "Neuron DRA kubelet plugin DaemonSet" "$(kubectl -n neuron-dra-driver get ds neuron-dra-driver-kubelet-plugin -o name 2>/dev/null)" daemonset.apps/neuron-dra-driver-kubelet-plugin
chk "DRANET DaemonSet" "$(kubectl -n kube-system get ds aws-dranet -o name 2>/dev/null)" daemonset.apps/aws-dranet
chk "DRANET tolerates the trn2 taint" "$(kubectl -n kube-system get ds aws-dranet -o json 2>/dev/null | jq '[.spec.template.spec.tolerations[]?
  | select(.key=="aws.amazon.com/neuron" and .operator=="Exists" and .effect=="NoSchedule")] | length')" 1
chk "Neuron device plugin DaemonSets" "$(kubectl get ds -A -o name | grep -c -i 'neuron-device-plugin')" 0
chk "EFA device plugin DaemonSets" "$(kubectl get ds -A -o name | grep -c -i 'efa-k8s-device-plugin\|efa-device-plugin')" 0
kubectl get ds -A -o wide | grep -E 'NAME|neuron|dranet|pod-identity|aws-node|kube-proxy'
kubectl -n kube-system get pods -o wide | grep -E 'NAME|load-balancer|coredns'
[ $bad = 0 ] || die "INSTALL_CONTROLLERS FAIL ($bad checks)"
echo INSTALL_CONTROLLERS OK
