#!/bin/bash
# EC2 user-data for both trn2.48xlarge nodes: the four instance-store NVMe drives as RAID0 on /mnt/nvme, and
# vm.max_map_count raised (the prefill engine maps many regions; the default 65530 is far too low).
# The same steps, for a node launched without this user-data: scripts/setup_host.sh.
set -eu
DEVS=$(lsblk -d -n -o NAME,MODEL | awk '/Instance Storage/ {print "/dev/"$1}')
N=$(echo $DEVS | wc -w)
mdadm --create /dev/md0 --level=0 --raid-devices=$N $DEVS --force --run
mkfs.ext4 -F -E nodiscard,lazy_itable_init=1 /dev/md0
mkdir -p /mnt/nvme && mount /dev/md0 /mnt/nvme && chmod 1777 /mnt/nvme
echo "vm.max_map_count=1048576" > /etc/sysctl.d/99-dsv41.conf
sysctl -p /etc/sysctl.d/99-dsv41.conf
touch /mnt/nvme/.ready
