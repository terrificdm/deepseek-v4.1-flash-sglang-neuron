#!/bin/bash
# attach-trn2-eip.sh [timeout_s] (control host) -- VALIDATION-ONLY STEP for public subnets without a NAT gateway.
# EC2 gives no public IPv4 address to an instance launched with more than one network interface, so an EFA node in a
# public subnet has no route to the internet (no image pulls, no S3) until it gets an Elastic IP. The recommended
# layout is private subnets with a NAT gateway (and/or VPC endpoints), where this script is not needed.
# Associates a free Elastic IP from TRN2_EIP_ALLOCATION_IDS to the primary interface (card 0, device 0) of every
# running instance of the trn2 node group that has no public address yet; waits up to timeout_s (default 1200) for
# the node group's desired count (TRN2_DESIRED when set). A node replaced by the node group needs this again. A node
# that booted without a public address fails nodeadm (EC2 DescribeInstances times out, about 10 min) and does not
# join: associate the address, then reboot the instance (the reboot keeps its Capacity Block slot). Ends with ATTACH_EIP OK.
source "$(dirname "$0")/lib.sh"
TIMEOUT=${1:-1200}
[ "${PUBLIC_SUBNETS:-false}" = true ] || { echo "PUBLIC_SUBNETS is not true: nothing to do"; echo ATTACH_EIP OK; exit 0; }
[ -n "${TRN2_EIP_ALLOCATION_IDS:-}" ] || die "TRN2_EIP_ALLOCATION_IDS is empty"
end=$(( $(date +%s) + TIMEOUT ))
while :; do
  # TRN2_DESIRED (set by 03): right after update-nodegroup-config the node group still reports the old desired size
  desired=${TRN2_DESIRED:-$($AWS eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$TRN2_NODEGROUP" --query nodegroup.scalingConfig.desiredSize --output text)}
  # running instances of the node group and their primary interface
  $AWS ec2 describe-instances --filters Name=tag:eks:cluster-name,Values="$CLUSTER_NAME" Name=tag:eks:nodegroup-name,Values="$TRN2_NODEGROUP" \
      Name=instance-state-name,Values=pending,running \
    --query 'Reservations[].Instances[].{id:InstanceId,state:State.Name,eni:NetworkInterfaces[?Attachment.NetworkCardIndex==`0` && Attachment.DeviceIndex==`0`]|[0].NetworkInterfaceId,ip:NetworkInterfaces[?Attachment.NetworkCardIndex==`0` && Attachment.DeviceIndex==`0`]|[0].PrivateIpAddress,pub:PublicIpAddress}' \
    --output json > /tmp/.attach-eip.$$
  have=0
  for row in $(jq -c '.[]' /tmp/.attach-eip.$$); do
    id=$(jq -r .id <<<"$row"); eni=$(jq -r .eni <<<"$row"); pub=$(jq -r '.pub // empty' <<<"$row")
    if [ -n "$pub" ]; then have=$((have+1)); continue; fi
    [ "$eni" != null ] || continue
    free=""
    for a in $TRN2_EIP_ALLOCATION_IDS; do
      assoc=$($AWS ec2 describe-addresses --allocation-ids "$a" --query 'Addresses[0].AssociationId' --output text)
      [ "$assoc" = None ] && { free=$a; break; }
    done
    [ -n "$free" ] || die "no free Elastic IP in TRN2_EIP_ALLOCATION_IDS for $id"
    if $AWS ec2 associate-address --allocation-id "$free" --network-interface-id "$eni" --no-allow-reassociation > /dev/null; then
      log "$id: Elastic IP $free -> primary interface $eni"; have=$((have+1))
    fi
  done
  rm -f /tmp/.attach-eip.$$
  log "trn2 instances with a public address: $have / desired $desired"
  [ "$have" -ge "$desired" ] && break
  [ "$(date +%s)" -lt "$end" ] || die "timeout: $have of $desired instances have a public address"
  sleep 15
done
echo ATTACH_EIP OK
