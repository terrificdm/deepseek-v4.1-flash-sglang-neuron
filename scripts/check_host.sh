#!/bin/bash
# check_host.sh (each node; read-only): instance type, Neuron devices, EFA interfaces, Neuron SDK versions, memory,
# /mnt/nvme, vm.max_map_count. Ends with "CHECK_HOST PASS" or "CHECK_HOST FAIL (<n> problems)".
source "$(dirname "$0")/common.sh"
bad=0
ok() { printf '  %-28s %s\n' "$1" "$2"; }
no() { printf '  %-28s %s   <-- expected %s\n' "$1" "$2" "$3"; bad=$((bad + 1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1" "$2"; else no "$1" "$2" "$3"; fi; }

TOK=$(curl -s -m 5 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
IT=$(curl -s -m 5 -H "X-aws-ec2-metadata-token: $TOK" http://169.254.169.254/latest/meta-data/instance-type)
chk "instance type" "$IT" trn2.48xlarge
ok "private IP (primary)" "$(curl -s -m 5 -H "X-aws-ec2-metadata-token: $TOK" http://169.254.169.254/latest/meta-data/local-ipv4)"
chk "neuron devices" "$(ls /dev/neuron* 2>/dev/null | wc -l)" 16
chk "EFA devices (infiniband)" "$(ls /sys/class/infiniband 2>/dev/null | wc -l)" 16
chk "EFA RDM domains (fi_info)" "$(/opt/amazon/efa/bin/fi_info -p efa -t FI_EP_RDM 2>/dev/null | grep -c 'domain:')" 32
pkgv() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null | sed 's/-.*//'; }
chk "aws-neuronx-runtime-lib" "$(pkgv aws-neuronx-runtime-lib)" "$EXPECT_RUNTIME_LIB"
chk "aws-neuronx-dkms" "$(pkgv aws-neuronx-dkms)" "$EXPECT_DKMS"
if [ -x $SDK_VENV/bin/python ]; then
  V=$(NEURON_RT_VISIBLE_CORES=0 $SDK_VENV/bin/python - <<'EOF' 2>/dev/null
import importlib.metadata as m
print(m.version("neuronx-cc").split("+")[0], m.version("nki").split("+")[0], m.version("torch-neuronx"))
EOF
)
  set -- $V
  chk "neuronx-cc" "${1:-?}" "$EXPECT_NEURONX_CC"
  chk "nki" "${2:-?}" "$EXPECT_NKI"
  chk "torch-neuronx" "${3:-?}" "$EXPECT_TORCH_NEURONX"
else
  no "SDK venv" "missing" "$SDK_VENV (DLAMI: $DLAMI_NAME)"
fi
MEM=$(awk '/MemTotal/ {printf "%d", $2 / 1048576}' /proc/meminfo)
if [ "$MEM" -ge 1900 ]; then ok "host memory" "$MEM GiB"; else no "host memory" "$MEM GiB" ">= 1900 GiB"; fi
if mountpoint -q /mnt/nvme; then
  FREE=$(df -BG --output=avail /mnt/nvme | tail -1 | tr -dc 0-9)
  if [ "$FREE" -ge 1800 ]; then ok "/mnt/nvme free" "$FREE GiB"; else no "/mnt/nvme free" "$FREE GiB" ">= 1800 GiB"; fi
else
  no "/mnt/nvme" "not mounted" "the RAID0 of config/user-data.sh or scripts/setup_host.sh"
fi
MMC=$(sysctl -n vm.max_map_count)
if [ "$MMC" -ge 1048576 ]; then ok "vm.max_map_count" "$MMC"; else no "vm.max_map_count" "$MMC" ">= 1048576"; fi
# the plugin's scripts read DSV41_PD_ENV instead of the pd.env of Step 4 when it is set; pd_remote.sh runs its remote
# commands in a login shell (bash -lc), so a value set in root's ~/.profile reaches them too
chk "DSV41_PD_ENV (login shell)" "$(bash -lc 'echo ${DSV41_PD_ENV:-unset}' 2>/dev/null | tail -1)" unset
BUSY=$(pgrep -fc 'sglang.launch_server|sglang::' || true)
chk "running SGLang servers" "$BUSY" 0
if [ $bad = 0 ]; then echo "CHECK_HOST PASS"; else echo "CHECK_HOST FAIL ($bad problems)"; exit 1; fi
