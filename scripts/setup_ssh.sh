#!/bin/bash
# setup_ssh.sh key | authorize '<public key>' | check (as root): root SSH from the decode node (the driver) to both
# nodes, which the plugin's pd_remote.sh uses (PD_REMOTE=ssh, BatchMode). Traffic stays inside the security group.
#   key        decode node: create /root/.ssh/id_ed25519 if missing and print its public key
#   authorize  both nodes: append that public key to /root/.ssh/authorized_keys (once)
#   check      decode node, after scripts/write_pd_env.sh: record both host keys and run a command on each node
set -euo pipefail
source "$(dirname "$0")/common.sh"
need_root
case ${1:-} in
  key)
    mkdir -p -m 700 /root/.ssh
    [ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -C dsv41-driver -f /root/.ssh/id_ed25519
    cat /root/.ssh/id_ed25519.pub ;;
  authorize)
    K=${2:?public key (the line printed by "setup_ssh.sh key")}
    [[ $K == ssh-ed25519\ * ]] || die "not an ed25519 public key line"
    mkdir -p -m 700 /root/.ssh; touch /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys
    grep -qxF "$K" /root/.ssh/authorized_keys || echo "$K" >> /root/.ssh/authorized_keys
    echo "AUTHORIZED" ;;
  check)
    [ -f "$PD_ENV_FILE" ] || die "$PD_ENV_FILE not found: run scripts/write_pd_env.sh first"
    # shellcheck disable=SC1090
    source "$PD_DIR/load_env.sh"
    for h in "$PD_SSH_PREFILL" "$PD_SSH_DECODE"; do
      ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$h" true || die "ssh $h failed"
    done
    bash "$PD_DIR/pd_remote.sh" prefill "hostname" > /dev/null && bash "$PD_DIR/pd_remote.sh" decode "hostname" > /dev/null \
      || die "pd_remote.sh failed"
    echo "SSH_OK" ;;
  *) echo "usage: setup_ssh.sh key | authorize '<public key>' | check" >&2; exit 2 ;;
esac
