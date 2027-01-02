#!/bin/bash
# 02-trn2-launch-template.sh (control host, after 01): the EFA security group and the EC2 launch template of the trn2
# managed node group. Creates nothing that runs: no instance starts until the node group exists (03).
#   security group <cluster>-trn2-efa   all traffic to and from itself (EFA OS-bypass needs it), default egress; with
#                                       TRN2_SSH_KEY_NAME set also tcp/22 from ADMIN_CIDR (break-glass only)
#   launch template <cluster>-trn2      Capacity Block (MarketType capacity-block + CapacityReservationTarget), IMDSv2
#                                       hop limit 1, 100 GiB encrypted gp3 root, nodegroup/user-data.mime (RAID0 +
#                                       host tuning), and the interface layout 1 ENA + one efa-only per network card:
#                                       card 0 device 0 = interface (primary), card 0 device 1 and cards 1..N-1
#                                       device 0 = efa-only. Every interface carries the cluster security group and
#                                       the EFA group. No ImageId (the node group's amiType picks the EKS AL2023 Neuron
#                                       AMI) and no SubnetId (the node group sets the subnet).
# Re-running creates a new launch template version only when the data changed. Writes TRN2_SG_ID, TRN2_LT_ID and
# TRN2_LT_VERSION to stdout as KEY=VALUE lines at the end. Ends with TRN2_LAUNCH_TEMPLATE OK.
# Ownership guard: before any change, a security group or launch template of these names that already exists must
# carry the tag project=dsv41-eks that this script sets when it creates them, and the security group may allow no
# inbound or outbound traffic beyond what this script adds (itself, default egress, tcp/22 from ADMIN_CIDR when
# TRN2_SSH_KEY_NAME is set); otherwise it stops with TRN2_LAUNCH_TEMPLATE REFUSED and changes nothing. --check runs only
# that guard (read-only) and ends with TRN2_LAUNCH_TEMPLATE CHECK OK.
source "$(dirname "$0")/lib.sh"
case "${1:-}" in --check) CHECK_ONLY=true ;; "") CHECK_ONLY=false ;; *) die "usage: 02-trn2-launch-template.sh [--check]" ;; esac
NG_DIR=$EKS_DIR/nodegroup
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# --- ownership guard (read-only)
refused=0
has_project_tag() { jq -e '(map({(.Key): .Value}) | add // {}).project == "dsv41-eks"' > /dev/null; }
G=$($AWS ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$TRN2_SG_NAME" \
  --query 'SecurityGroups[0]' --output json)
if [ "$G" = null ]; then log "guard: security group $TRN2_SG_NAME does not exist (will be created)"
else
  GID=$(jq -r .GroupId <<<"$G")
  if ! jq '.Tags // []' <<<"$G" | has_project_tag; then
    echo "  REFUSED: security group $TRN2_SG_NAME ($GID) exists and was not created by this script (tag project=dsv41-eks missing)"
    refused=$((refused+1))
  else
    # every rule must be one this script adds: all traffic to/from the group itself, default egress, optional SSH
    ssh=$([ -n "${TRN2_SSH_KEY_NAME:-}" ] && echo true || echo false)
    other=$(jq -c --arg g "$GID" --arg a "$ADMIN_CIDR" --argjson ssh "$ssh" '
      def allowed($dir; $p; $f; $t; $c):   # the address rules this script adds: SSH in (optional), default egress out
        if $dir == "in" then $ssh and $p == "tcp" and $f == 22 and $t == 22 and $c == $a else $p == "-1" and $c == "0.0.0.0/0" end;
      def extra($dir):
        .IpProtocol as $p | .FromPort as $f | .ToPort as $t
        | ((.UserIdGroupPairs // [])[] | select(.GroupId != $g or $p != "-1") | {dir: $dir, proto: $p, group: .GroupId}),
          ((.IpRanges // [])[] | select(allowed($dir; $p; $f; $t; .CidrIp) | not) | {dir: $dir, proto: $p, cidr: .CidrIp}),
          ((.Ipv6Ranges // [])[] | {dir: $dir, proto: $p, cidr6: .CidrIpv6}),
          ((.PrefixListIds // [])[] | {dir: $dir, proto: $p, prefix_list: .PrefixListId});
      [(.IpPermissions[] | extra("in")), (.IpPermissionsEgress[] | extra("out"))]' <<<"$G")
    if [ "$other" != "[]" ]; then
      echo "  REFUSED: security group $TRN2_SG_NAME ($GID) has rules this script does not add: $other"; refused=$((refused+1))
    else log "guard: security group $TRN2_SG_NAME ($GID) exists, owned, no other rules"; fi
  fi
fi
LT_TAGS=$($AWS ec2 describe-launch-templates --filters Name=launch-template-name,Values="$TRN2_LT_NAME" --query 'LaunchTemplates[0].Tags' --output json)
if [ "$($AWS ec2 describe-launch-templates --filters Name=launch-template-name,Values="$TRN2_LT_NAME" --query 'length(LaunchTemplates)' --output text)" = 0 ]; then
  log "guard: launch template $TRN2_LT_NAME does not exist (will be created)"
elif jq '. // []' <<<"$LT_TAGS" | has_project_tag; then log "guard: launch template $TRN2_LT_NAME exists, owned"
else echo "  REFUSED: launch template $TRN2_LT_NAME exists and was not created by this script (tag project=dsv41-eks missing)"; refused=$((refused+1)); fi
[ $refused = 0 ] || die "TRN2_LAUNCH_TEMPLATE REFUSED ($refused): nothing was changed"
if $CHECK_ONLY; then echo TRN2_LAUNCH_TEMPLATE CHECK OK; exit 0; fi
CLUSTER_SG=$($AWS eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)
[ -n "$CLUSTER_SG" ] && [ "$CLUSTER_SG" != None ] || die "no cluster security group (run 01-create-cluster.sh first)"

# --- EFA security group
SG=$($AWS ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$TRN2_SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = None ] || [ -z "$SG" ]; then
  SG=$($AWS ec2 create-security-group --vpc-id "$VPC_ID" --group-name "$TRN2_SG_NAME" \
    --description "EFA: all traffic to and from itself (trn2 nodes of $CLUSTER_NAME)" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$TRN2_SG_NAME},{Key=project,Value=dsv41-eks}]" \
    --query GroupId --output text)
  log "security group $TRN2_SG_NAME created: $SG"
fi
perm_self='[{"IpProtocol":"-1","UserIdGroupPairs":[{"GroupId":"'"$SG"'","Description":"EFA self"}]}]'
$AWS ec2 authorize-security-group-ingress --group-id "$SG" --ip-permissions "$perm_self" > /dev/null 2>&1 || true
$AWS ec2 authorize-security-group-egress --group-id "$SG" --ip-permissions "$perm_self" > /dev/null 2>&1 || true
if [ -n "${TRN2_SSH_KEY_NAME:-}" ]; then
  $AWS ec2 authorize-security-group-ingress --group-id "$SG" --ip-permissions \
    '[{"IpProtocol":"tcp","FromPort":22,"ToPort":22,"IpRanges":[{"CidrIp":"'"$ADMIN_CIDR"'","Description":"break-glass SSH"}]}]' > /dev/null 2>&1 || true
fi
$AWS ec2 describe-security-groups --group-ids "$SG" --query 'SecurityGroups[0].{in:IpPermissions,out:IpPermissionsEgress}' --output json > "$TMP/sg.json"
jq -e --arg sg "$SG" '[.in[] | select(.IpProtocol=="-1") | .UserIdGroupPairs[].GroupId] | index($sg) != null' "$TMP/sg.json" > /dev/null || die "SG $SG lacks self ingress"
jq -e --arg sg "$SG" '[.out[] | select(.IpProtocol=="-1") | .UserIdGroupPairs[].GroupId] | index($sg) != null' "$TMP/sg.json" > /dev/null || die "SG $SG lacks self egress"
log "security group $SG: self ingress + self egress present; inbound from outside: $(jq -c '[.in[] | .IpRanges[]?.CidrIp]' "$TMP/sg.json")"

# --- interface layout from the instance type's network cards
CARDS=$($AWS ec2 describe-instance-types --instance-types "$TRN2_INSTANCE_TYPE" --query 'InstanceTypes[0].NetworkInfo.MaximumNetworkCards' --output text)
EFA_MAX=$($AWS ec2 describe-instance-types --instance-types "$TRN2_INSTANCE_TYPE" --query 'InstanceTypes[0].NetworkInfo.EfaInfo.MaximumEfaInterfaces' --output text)
export NETWORK_INTERFACES_JSON=$(jq -nc --arg c "$CLUSTER_SG" --arg e "$SG" --argjson n "$CARDS" '
  [{NetworkCardIndex:0, DeviceIndex:0, InterfaceType:"interface", Groups:[$c,$e], DeleteOnTermination:true},
   {NetworkCardIndex:0, DeviceIndex:1, InterfaceType:"efa-only",  Groups:[$c,$e], DeleteOnTermination:true}]
  + [range(1; $n) | {NetworkCardIndex:., DeviceIndex:0, InterfaceType:"efa-only", Groups:[$c,$e], DeleteOnTermination:true}]')
NEFA=$(jq '[.[] | select(.InterfaceType=="efa-only")] | length' <<<"$NETWORK_INTERFACES_JSON")
log "$TRN2_INSTANCE_TYPE: $CARDS network cards, max $EFA_MAX EFA interfaces -> 1 ENA + $NEFA efa-only"
[ "$NEFA" -le "$EFA_MAX" ] || die "$NEFA efa-only interfaces > $EFA_MAX"

export USER_DATA_B64=$(base64 -w0 < "$NG_DIR/user-data.mime")
if [ -n "${TRN2_SSH_KEY_NAME:-}" ]; then export KEY_NAME_JSON="\"KeyName\": \"$TRN2_SSH_KEY_NAME\","; else export KEY_NAME_JSON=""; fi
render "$NG_DIR/launch-template-data.json.tpl" > "$TMP/lt.json"
jq -e . "$TMP/lt.json" > /dev/null || die "rendered launch template data is not JSON"

LT_ID=$($AWS ec2 describe-launch-templates --filters Name=launch-template-name,Values="$TRN2_LT_NAME" \
  --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null || true)
if [ -z "$LT_ID" ] || [ "$LT_ID" = None ]; then
  R=$($AWS ec2 create-launch-template --launch-template-name "$TRN2_LT_NAME" --launch-template-data "file://$TMP/lt.json" \
    --tag-specifications "ResourceType=launch-template,Tags=[{Key=project,Value=dsv41-eks}]" --output json)
  LT_ID=$(jq -r .LaunchTemplate.LaunchTemplateId <<<"$R"); LT_VER=$(jq -r .LaunchTemplate.LatestVersionNumber <<<"$R")
  log "launch template $TRN2_LT_NAME created: $LT_ID version $LT_VER"
else
  LT_VER=$($AWS ec2 describe-launch-templates --launch-template-ids "$LT_ID" --query 'LaunchTemplates[0].LatestVersionNumber' --output text)
  cur=$($AWS ec2 describe-launch-template-versions --launch-template-id "$LT_ID" --versions "$LT_VER" --query 'LaunchTemplateVersions[0].LaunchTemplateData' --output json)
  if diff -q <(jq -S . <<<"$cur") <(jq -S . "$TMP/lt.json") > /dev/null; then
    log "launch template $LT_ID version $LT_VER already has this data"
  else
    LT_VER=$($AWS ec2 create-launch-template-version --launch-template-id "$LT_ID" --launch-template-data "file://$TMP/lt.json" \
      --query LaunchTemplateVersion.VersionNumber --output text)
    log "launch template $LT_ID: new version $LT_VER"
  fi
fi
# check what EC2 stored
$AWS ec2 describe-launch-template-versions --launch-template-id "$LT_ID" --versions "$LT_VER" --query 'LaunchTemplateVersions[0].LaunchTemplateData' --output json > "$TMP/stored.json"
jq -r '"  market=\(.InstanceMarketOptions.MarketType) cr=\(.CapacityReservationSpecification.CapacityReservationTarget.CapacityReservationId) type=\(.InstanceType) imds=\(.MetadataOptions.HttpTokens)/hop\(.MetadataOptions.HttpPutResponseHopLimit) ifaces=\([.NetworkInterfaces[]|.InterfaceType]|group_by(.)|map("\(.[0])x\(length)")|join(",")) ami=\(.ImageId // "none (amiType)") subnet=\([.NetworkInterfaces[].SubnetId // empty]|length)"' "$TMP/stored.json"
[ "$(jq -r .InstanceMarketOptions.MarketType "$TMP/stored.json")" = capacity-block ] || die "market type not capacity-block"
[ "$(jq '[.NetworkInterfaces[].SubnetId // empty]|length' "$TMP/stored.json")" = 0 ] || die "launch template must not name a subnet"
echo "TRN2_SG_ID=$SG"
echo "TRN2_LT_ID=$LT_ID"
echo "TRN2_LT_VERSION=$LT_VER"
echo TRN2_LAUNCH_TEMPLATE OK
