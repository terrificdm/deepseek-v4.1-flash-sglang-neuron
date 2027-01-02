#!/bin/bash
# check-trn2-node.sh <node> (control host; read-only): one trn2 node as the PD pods need it. Kubernetes side: Ready,
# label dsv41.io/pool=trn2, taint aws.amazon.com/neuron, PD_AZ, capacity type CAPACITY_BLOCK, hugepages-2Mi, the Neuron
# DRA driver's ResourceSlice with 16 Neuron devices and the EFA DRA driver's with 16 EFA devices. Host side (one
# `kubectl debug node` pod, removed afterwards): the RAID0 array mounted at /mnt/k8s-disks/0, the data directory,
# vm.max_map_count and no usable deep C-state (the EKS AL2023 Neuron AMI boots with intel_idle.max_cstate=1, so only
# POLL and C1 exist; on other AMIs the launch template user data disables C1E/C6 and deeper).
# A node that has just become Ready publishes its ResourceSlices a minute or so later: the device counts are polled for
# up to DRA_WAIT seconds (default 300) before they are judged.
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
dra_counts() {
  NEU=$(kubectl get resourceslices --field-selector "spec.nodeName=$N,spec.driver=neuron.aws.com" -o json | jq '[.items[].spec.devices[]?]|length')
  EFA=$(kubectl get resourceslices --field-selector "spec.nodeName=$N,spec.driver=dra.net" -o json \
    | jq '[.items[].spec.devices[]? | select(.attributes["dra.net/pciDevice"].string == "Elastic Fabric Adapter (EFA)")]|length')
}
end=$(( $(date +%s) + ${DRA_WAIT:-300} ))
dra_counts
while { [ "$NEU" != "$EXPECT_NEURON" ] || [ "$EFA" != "$EXPECT_EFA" ]; } && [ "$(date +%s)" -lt "$end" ]; do sleep 10; dra_counts; done
chk "Neuron DRA devices (neuron.aws.com)" "$NEU" "$EXPECT_NEURON"
chk "EFA DRA devices (dra.net, EFA)" "$EFA" "$EXPECT_EFA"
# host side (a debug pod; retried, because the first one on a new node can fail while its image is pulled)
for try in 1 2 3; do
OUT=$(kubectl debug "node/$N" --profile=general --image="${DEBUG_IMAGE:-public.ecr.aws/amazonlinux/amazonlinux:2023}" --attach=true --quiet -- \
  chroot /host /bin/bash -c 'echo "raid=$(grep -c -E "^md[0-9]+ : active raid0" /proc/mdstat)"; \
    echo "mount=$(findmnt -n -o SOURCE,FSTYPE,SIZE /mnt/k8s-disks/0 | tr " " "_")"; \
    echo "datadir=$(test -d /mnt/k8s-disks/0/dsv41 && echo yes || echo no)"; \
    echo "max_map_count=$(sysctl -n vm.max_map_count)"; \
    n=0; for d in /sys/devices/system/cpu/cpu0/cpuidle/state*; do case "$(cat $d/name)" in POLL|C1) ;; *) [ "$(cat $d/disable)" = 1 ] || n=$((n+1)) ;; esac; done; \
    echo "deep_cstates_enabled_cpu0=$n"; \
    echo "tuning=$(systemctl is-active dsv41-node-tuning.service)"' 2>&1) || true
kubectl get pods -o name 2>/dev/null | grep "^pod/node-debugger-$N" | xargs -r kubectl delete --wait=false > /dev/null 2>&1 || true
grep -q '^tuning=' <<<"$OUT" && break
echo "  host check attempt $try gave no result: $(tail -1 <<<"$OUT")"; sleep 10
done
H() { grep -o "^$1=.*" <<<"$OUT" | head -1 | cut -d= -f2-; }
echo "$OUT" | grep -E '^[a-z_0-9]+=' | sed 's/^/    host: /' || true
chk "RAID0 array (/proc/mdstat)" "$(H raid)" 1
chk "/mnt/k8s-disks/0 on /dev/md*" "$(H mount | grep -c '^/dev/md')" 1
chk "data dir /mnt/k8s-disks/0/dsv41" "$(H datadir)" yes
chk "vm.max_map_count" "$(H max_map_count)" 1048576
chk "enabled deep C-states (cpu0)" "$(H deep_cstates_enabled_cpu0)" 0
chk "dsv41-node-tuning.service" "$(H tuning)" active
if [ $bad = 0 ]; then echo "CHECK_TRN2_NODE PASS $N"; else echo "CHECK_TRN2_NODE FAIL $N ($bad problems)"; exit 1; fi
