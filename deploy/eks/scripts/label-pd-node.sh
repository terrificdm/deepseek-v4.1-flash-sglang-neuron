#!/bin/bash
# label-pd-node.sh <node> <prefill|decode> (control host): mark which trn2 node serves which PD role. The PD
# Deployments select dsv41.io/pd-role, so a role's node-local data (model copy, derived and compile caches) stays with
# its node. A node that the node group replaces comes back without the label: label the new node again.
source "$(dirname "$0")/lib.sh"
N=${1:?node}; R=${2:?prefill or decode}
case $R in prefill|decode) ;; *) die "role: prefill or decode" ;; esac
[ "$(kubectl get node "$N" -o jsonpath='{.metadata.labels.dsv41\.io/pool}')" = trn2 ] || die "$N is not a trn2 node of this cluster"
other=$(kubectl get nodes -l "dsv41.io/pd-role=$R" -o jsonpath='{.items[*].metadata.name}')
[ -z "$other" ] || [ "$other" = "$N" ] || die "role $R is already on $other"
kubectl label node "$N" "dsv41.io/pd-role=$R" --overwrite
