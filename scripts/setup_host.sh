#!/bin/bash
# setup_host.sh (each node, as root, once): what config/user-data.sh does at launch, for a node launched without it.
#   - the instance-store NVMe drives as RAID0 (ext4) on /mnt/nvme, unless /mnt/nvme is already a mount point
#   - vm.max_map_count=1048576 (persistent in /etc/sysctl.d/99-dsv41.conf)
#   - apt packages the software setup needs (git, build-essential, patchelf)
# The mount is not persistent: after a reboot run this script again (it then re-assembles the array and mounts it).
set -eu
[ "$(id -u)" = 0 ] || { echo "ERROR: run as root (sudo -i)" >&2; exit 1; }
md_dev() { lsblk -ln -o NAME,TYPE | awk '$2 == "raid0" {print "/dev/" $1; exit}'; }
if mountpoint -q /mnt/nvme; then
  echo "/mnt/nvme already mounted: $(df -h /mnt/nvme | tail -1)"
elif [ -n "$(md_dev)" ] || { mdadm --assemble --scan 2>/dev/null; [ -n "$(md_dev)" ]; }; then
  MD=$(md_dev)   # after a reboot the array may come back as /dev/md127
  mkdir -p /mnt/nvme && mount "$MD" /mnt/nvme && echo "mounted the existing RAID0 $MD on /mnt/nvme"
else
  DEVS=$(lsblk -d -n -o NAME,MODEL | awk '/Instance Storage/ {print "/dev/"$1}')
  N=$(echo $DEVS | wc -w)
  [ "$N" -ge 1 ] || { echo "ERROR: no instance-store NVMe drive found (lsblk)" >&2; exit 1; }
  echo "creating RAID0 over $N drives: $DEVS"
  mdadm --create /dev/md0 --level=0 --raid-devices=$N $DEVS --force --run
  mkfs.ext4 -F -E nodiscard,lazy_itable_init=1 /dev/md0
  mkdir -p /mnt/nvme && mount /dev/md0 /mnt/nvme && chmod 1777 /mnt/nvme
fi
echo "vm.max_map_count=1048576" > /etc/sysctl.d/99-dsv41.conf
sysctl -p /etc/sysctl.d/99-dsv41.conf
DEBIAN_FRONTEND=noninteractive apt-get install -y -q git build-essential patchelf > /dev/null
echo "SETUP_HOST_OK $(df -h --output=size /mnt/nvme | tail -1 | tr -d ' ') on /mnt/nvme, vm.max_map_count $(sysctl -n vm.max_map_count)"
