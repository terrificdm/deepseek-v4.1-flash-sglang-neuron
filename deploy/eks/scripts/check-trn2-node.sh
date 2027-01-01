#!/bin/bash
# check-trn2-node.sh <node> (control host; read-only): one trn2 node as the PD pods need it. Kubernetes side: Ready,
# label dsv41.io/pool=trn2, taint aws.amazon.com/neuron, PD_AZ, capacity type CAPACITY_BLOCK, hugepages-2Mi, the Neuron
# DRA driver's ResourceSlice with 16 Neuron devices and the EFA DRA driver's with 16 EFA devices. Host side (one
# `kubectl debug node` pod, removed afterwards): the RAID0 array mounted at /mnt/k8s-disks/0, the data directory,
# vm.max_map_count and the disabled deep C-states from the launch template user data.
# Ends with CHECK_TRN2_NODE PASS <node> or CHECK_TRN2_NODE FAIL <node> (<n> problems).
source "$(dirname "$0")/lib.sh"
N=${1:?node name}
EXPECT_NEURON=${EXPECT_NEURON_DEVICES:-16}; EXPECT_EFA=${EXPECT_EFA_DEVICES:-16}
bad=0
ok() { printf '  %-34s %s\n' "$1" "$2"; }
chk() { if [ "$2" = "$3" ]; then ok "$1" "$2"; else printf '  %-34s %s   <-- expected %s\n' "$1" "$2" "$3"; bad=$((bad+1)); fi; }
J=$(kubectl get node "$N" -o json)
echo "node $N ($(jq -r '.metadata.labels["node.kubernetes.io/instance-type"]' <<<"$J"), $(jq -r '.spec.providerID' <<<"$J" | sed 's#.*/##'))"
chk "Ready" "$(jq -r '.status.conditions[]|select(.type=="Ready").status' <<<"$J")" True
chk "label dsv41.io/pool" "$(jq -r '.metadata.labels["dsv41.io/pool"]' <<<"$J")" trn2
chk "taint aws.amazon.com/neuron" "$(jq -r '[.spec.taints[]?|select(.key=="aws.amazon.com/neuron")|.effect]|join(",")' <<<"$J")" NoSchedule
chk "zone" "$(jq -r '.metadata.labels["topology.kubernetes.io/zone"]' <<<"$J")" "$PD_AZ"
chk "capacity type" "$(jq -r '.metadata.labels["eks.amazonaws.com/capacityType"]' <<<"$J")" CAPACITY_BLOCK
HP=$(jq -r '.status.allocatable["hugepages-2Mi"] // "0"' <<<"$J")
ok "hugepages-2Mi allocatable" "$HP"; [ "$HP" != 0 ] || { echo "  hugepages-2Mi is 0 (EFA installer reserves them only with an EFA device)"; bad=$((bad+1)); }
NEU=$(kubectl get resourceslices --field-selector "spec.nodeName=$N,spec.driver=neuron.aws.com" -o json | jq '[.items[].spec.devices[]?]|length')
chk "Neuron DRA devices (neuron.aws.com)" "$NEU" "$EXPECT_NEURON"
EFA=$(kubectl get resourceslices --field-selector "spec.nodeName=$N,spec.driver=dra.net" -o json \
  | jq '[.items[].spec.devices[]? | select(.attributes["dra.net/pciDevice"].string == "Elastic Fabric Adapter (EFA)")]|length')
chk "EFA DRA devices (dra.net, EFA)" "$EFA" "$EXPECT_EFA"
# host side
OUT=$(kubectl debug "node/$N" --profile=general --image="${DEBUG_IMAGE:-public.ecr.aws/amazonlinux/amazonlinux:2023}" --attach=true --quiet -- \
  chroot /host /bin/bash -c 'echo "raid=$(grep -c -E "^md[0-9]+ : active raid0" /proc/mdstat)"; \
    echo "mount=$(findmnt -n -o SOURCE,FSTYPE,SIZE /mnt/k8s-disks/0 | tr " " "_")"; \
    echo "datadir=$(test -d /mnt/k8s-disks/0/dsv41 && echo yes || echo no)"; \
    echo "max_map_count=$(sysctl -n vm.max_map_count)"; \
    echo "cstates_disabled_cpu0=$(grep -l 1 /sys/devices/system/cpu/cpu0/cpuidle/state*/disable 2>/dev/null | wc -l)"; \
    echo "tuning=$(systemctl is-active dsv41-node-tuning.service)"' 2>&1) || true
kubectl get pods -o name 2>/dev/null | grep "^pod/node-debugger-$N" | xargs -r kubectl delete --wait=false > /dev/null 2>&1 || true
H() { grep -o "^$1=.*" <<<"$OUT" | head -1 | cut -d= -f2-; }
echo "$OUT" | grep -E '^[a-z_0-9]+=' | sed 's/^/    host: /'
chk "RAID0 array (/proc/mdstat)" "$(H raid)" 1
chk "/mnt/k8s-disks/0 on /dev/md*" "$(H mount | grep -c '^/dev/md')" 1
chk "data dir /mnt/k8s-disks/0/dsv41" "$(H datadir)" yes
chk "vm.max_map_count" "$(H max_map_count)" 1048576
chk "deep C-states disabled (cpu0)" "$( [ "$(H cstates_disabled_cpu0)" -ge 1 ] 2>/dev/null && echo yes || echo no)" yes
chk "dsv41-node-tuning.service" "$(H tuning)" active
if [ $bad = 0 ]; then echo "CHECK_TRN2_NODE PASS $N"; else echo "CHECK_TRN2_NODE FAIL $N ($bad problems)"; exit 1; fi
