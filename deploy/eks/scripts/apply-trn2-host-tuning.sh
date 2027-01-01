#!/bin/bash
# apply-trn2-host-tuning.sh <node> (control host): install the host tuning script of nodegroup/user-data.mime on a
# running trn2 node and run it again (vm.max_map_count, deep C-states, data directory). Use it after the tuning part of
# the user data changed: a new launch template version only reaches a Capacity Block node group through a rolling
# update, which needs a free instance in the block to surge into (there is none while both nodes run). Uses one
# `kubectl debug node` pod (sysadmin profile), removed afterwards. Put the same change into the launch template
# (02-trn2-launch-template.sh) for later node groups. Ends with APPLY_HOST_TUNING OK <node>.
source "$(dirname "$0")/lib.sh"
N=${1:?node name}
[ "$(kubectl get node "$N" -o jsonpath='{.metadata.labels.dsv41\.io/pool}')" = trn2 ] || die "$N is not a trn2 node of this cluster"
TUNE_B64=$(sed -n "/^cat > \/usr\/local\/sbin\/dsv41-node-tuning.sh <<'TUNE'$/,/^TUNE$/p" "$EKS_DIR/nodegroup/user-data.mime" | sed '1d;$d' | base64 -w0)
[ -n "$TUNE_B64" ] || die "tuning script not found in nodegroup/user-data.mime"
OUT=$(kubectl debug "node/$N" --profile=sysadmin --image="${DEBUG_IMAGE:-public.ecr.aws/amazonlinux/amazonlinux:2023}" --attach=true --quiet -- \
  chroot /host /bin/bash -c "echo $TUNE_B64 | base64 -d > /usr/local/sbin/dsv41-node-tuning.sh && chmod 755 /usr/local/sbin/dsv41-node-tuning.sh \
    && systemctl restart dsv41-node-tuning.service && echo tuning=\$(systemctl is-active dsv41-node-tuning.service) \
    && echo max_map_count=\$(sysctl -n vm.max_map_count)" 2>&1) || true
kubectl get pods -o name 2>/dev/null | grep "^pod/node-debugger-$N" | xargs -r kubectl delete --wait=false > /dev/null 2>&1 || true
echo "$OUT" | grep -E '^(tuning|max_map_count)='
grep -q '^tuning=active$' <<<"$OUT" && grep -q '^max_map_count=1048576$' <<<"$OUT" || die "APPLY_HOST_TUNING FAIL $N"
echo "APPLY_HOST_TUNING OK $N"
