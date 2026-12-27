#!/bin/bash
# stop_pd.sh (decode node = driver, as root): stop the balancer, the decode and the prefill with the plugin's
# pd/stop_pd.sh all (SIGTERM, up to 60 s, SIGKILL, check). The prefill's 64 ranks can still be exiting at that check
# ("force-killing 64 / left: N"); the stop is then retried, up to 4 times 30 s apart. Wait 80 s before the next start
# (scripts/start_pd.sh does).
source "$(dirname "$0")/common.sh"
need_root
[ -f "$PD_ENV_FILE" ] || die "$PD_ENV_FILE not found: run scripts/write_pd_env.sh first"
cd "$PD_DIR"
for i in 1 2 3 4; do
  bash stop_pd.sh all && { log "STOPPED"; exit 0; }
  log "stop attempt $i left processes; retry in 30 s"; sleep 30
done
die "processes are left after 4 attempts (pgrep -fa sglang on each node)"
