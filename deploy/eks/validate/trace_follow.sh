#!/bin/bash
# trace_follow.sh start|stop|status <dir>: follow the log of every balancer pod (its request trace, one JSON line per
# request) into <dir>, for the gate check of item 3 (validate/gate_quiet.py). Start it before the prefill and decode
# pods are Ready and stop it after the last request of the run.
#   start   one `kubectl logs -f --timestamps` per balancer pod; records pod, PID, start time in <dir>/followers.tsv;
#           each follower writes <pod>.log, <pod>.err, <pod>.reconnects (a dropped stream resumed from its last line)
#           and, when it ends, <pod>.exit (exit code and end time)
#   status  prints each follower and whether it is still running; ends TRACE_FOLLOW_RUNNING or
#           TRACE_FOLLOW_BROKEN <pods> (a follower ended before stop)
#   stop    checks status, then ends the followers; ends TRACE_FOLLOW_STOPPED or TRACE_FOLLOW_BROKEN <pods>
# Settings: NAMESPACE (from EKS_ENV), BALANCER_SELECTOR (default app.kubernetes.io/name=dsv41-balancer).
set -euo pipefail
MODE=${1:?usage: trace_follow.sh start|stop|status <dir>}; DIR=${2:?dir}
[ -z "${EKS_ENV:-}" ] || { set -a; source "$EKS_ENV"; set +a; }
NS=${NAMESPACE:-dsv41}; SEL=${BALANCER_SELECTOR:-app.kubernetes.io/name=dsv41-balancer}
utc() { date -u +%FT%T.%NZ; }
mkdir -p "$DIR"
status() {
  local broken=""
  while IFS=$'\t' read -r pod pid t0; do
    rc_=$(cat "$DIR/$pod.reconnects" 2> /dev/null | wc -l)
    if [ -e "$DIR/$pod.exit" ]; then echo "$pod pid $pid started $t0 ENDED $(cat "$DIR/$pod.exit") reconnects $rc_"; broken="$broken $pod"
    elif kill -0 "$pid" 2> /dev/null; then echo "$pod pid $pid started $t0 running reconnects $rc_"
    else echo "$pod pid $pid started $t0 GONE"; broken="$broken $pod"; fi
  done < "$DIR/followers.tsv"
  [ -z "$broken" ]
}
case $MODE in
  start)
    [ ! -e "$DIR/followers.tsv" ] || { echo "ERROR: $DIR/followers.tsv exists"; exit 1; }
    kubectl -n "$NS" get pods -l "$SEL" -o wide > "$DIR/pods-at-start.txt"
    for pod in $(kubectl -n "$NS" get pods -l "$SEL" --field-selector status.phase=Running -o jsonpath='{.items[*].metadata.name}'); do
      t0=$(utc)
      # one supervising loop per pod: kubectl logs -f, and after a dropped stream (the API server can close it, for
      # example with an HTTP/2 GOAWAY) a new one from the time of the last saved line (the overlap line is saved twice;
      # readers drop exact duplicates). Each reconnect is recorded in <pod>.reconnects; the loop ends on stop or when
      # the pod is gone, writing <pod>.exit.
      nohup setsid bash -c 'ns=$1 pod=$2 dir=$3 since=""
        while [ ! -e "$dir/stopped" ]; do
          t=$(date -u +%FT%T.%NZ)
          kubectl -n "$ns" logs -f --timestamps ${since:+--since-time=$since} "$pod" >> "$dir/$pod.log" 2>> "$dir/$pod.err"
          rc=$?
          [ -e "$dir/stopped" ] && break
          echo "$t rc=$rc dropped $(date -u +%FT%T.%NZ) since=$since" >> "$dir/$pod.reconnects"
          kubectl -n "$ns" get pod "$pod" > /dev/null 2>&1 || break
          since=$(grep -o "^[0-9T:.-]*Z" "$dir/$pod.log" | tail -1)
          sleep 1
        done
        echo "$rc $(date -u +%FT%T.%NZ)" > "$dir/$pod.exit"' _ "$NS" "$pod" "$DIR" < /dev/null > /dev/null 2>&1 &
      pid=$!
      sleep 1
      kill -0 "$pid" 2> /dev/null || { echo "ERROR: no follower for $pod"; exit 1; }
      printf '%s\t%s\t%s\n' "$pod" "$pid" "$t0" >> "$DIR/followers.tsv"
      echo "following $pod (pid $pid) from $t0"
    done
    [ -s "$DIR/followers.tsv" ] || { echo "ERROR: no running balancer pod"; exit 1; }
    echo "TRACE_FOLLOW_STARTED" ;;
  status)
    if status; then echo "TRACE_FOLLOW_RUNNING"; else echo "TRACE_FOLLOW_BROKEN"; exit 1; fi ;;
  stop)
    ok=true; status > "$DIR/status-at-stop.txt" || ok=false; cat "$DIR/status-at-stop.txt"
    echo "stop $(utc)" > "$DIR/stopped"
    while IFS=$'\t' read -r pod pid t0; do pkill -P "$pid" 2> /dev/null || true; done < "$DIR/followers.tsv"
    sleep 3
    kubectl -n "$NS" get pods -l "$SEL" -o wide > "$DIR/pods-at-stop.txt"
    if $ok; then echo "TRACE_FOLLOW_STOPPED"; else echo "TRACE_FOLLOW_BROKEN"; exit 1; fi ;;
  *) echo "usage: trace_follow.sh start|stop|status <dir>"; exit 2 ;;
esac
