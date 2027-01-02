#!/usr/bin/env python3
"""gate_quiet.py: machine evidence that the 16 gate requests were the first model requests after the PD pair was
Ready (item 3.gate).

  gate_quiet.py --trace-dir <trace_follow.sh dir> --gate <gate_first.json> --out <dir>

Reads the balancer request trace that trace_follow.sh saved from before the pods were Ready (one JSON line per
request, `session` = the request's x-correlation-id), the Ready condition (lastTransitionTime) of the prefill and
decode pods, and the gate requests of gate_first.py. Run it after the last request of the run, while the followers
still run. Checks:
  - every follower started before the earlier of the two Ready times and is still running (else ERROR: the trace
    is incomplete); a follower's reconnects (a dropped stream resumed from its last saved line) are recorded;
  - each of the 16 gate correlation ids appears exactly once in the trace (else ERROR);
  - no other model request (any traced endpoint) was received between the later Ready time (minus 1 s, the
    resolution of lastTransitionTime) and the first gate request (else FAILED).
Ends with GATE_QUIET_OK, GATE_QUIET_FAILED <reason> or GATE_QUIET_ERROR <reason>; writes <out>/gate_quiet.json.
Settings: NAMESPACE (default dsv41).
"""
import argparse
import datetime
import glob
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from vcommon import write_json  # noqa: E402


def ts(s):
    """RFC 3339 (with or without fractional seconds) -> epoch seconds."""
    s = s.rstrip("Z")
    frac = 0.0
    if "." in s:
        s, f = s.split(".", 1)
        frac = float("0." + f)
    return datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc).timestamp() + frac


def ready_time(ns, name):
    j = json.loads(subprocess.check_output(["kubectl", "-n", ns, "get", "pods", "-l", f"app.kubernetes.io/name={name}",
                                            "-o", "json"]))
    out = []
    for p in j["items"]:
        for c in p["status"].get("conditions", []):
            if c["type"] == "Ready":
                out.append({"pod": p["metadata"]["name"], "status": c["status"],
                            "lastTransitionTime": c.get("lastTransitionTime")})
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--trace-dir", required=True)
    ap.add_argument("--gate", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    ns = os.environ.get("NAMESPACE", "dsv41")
    rec = {"trace_dir": os.path.abspath(a.trace_dir), "gate": os.path.abspath(a.gate)}

    def end(kind, reason):
        rec["verdict"] = kind
        rec["reason"] = reason
        write_json(os.path.join(a.out, "gate_quiet.json"), rec)
        print(f"GATE_QUIET_{kind}" + (f" {reason}" if reason else ""))
        return 0 if kind == "OK" else 1

    ready = {r: ready_time(ns, f"dsv41-{r}") for r in ("prefill", "decode")}
    rec["ready"] = ready
    for r, lst in ready.items():
        if len(lst) != 1 or lst[0]["status"] != "True":
            return end("ERROR", f"{r}: expected one Ready pod, got {lst}")
    t_ready = {r: ts(lst[0]["lastTransitionTime"]) for r, lst in ready.items()}
    t_both = max(t_ready.values())
    rec["t_ready_both"] = t_both

    followers = []
    for line in open(os.path.join(a.trace_dir, "followers.tsv")):
        pod, pid, t0 = line.rstrip("\n").split("\t")
        alive = not os.path.exists(os.path.join(a.trace_dir, f"{pod}.exit"))
        try:
            os.kill(int(pid), 0)
        except OSError:
            alive = False
        rp = os.path.join(a.trace_dir, f"{pod}.reconnects")
        reconnects = open(rp).read().splitlines() if os.path.exists(rp) else []
        followers.append({"pod": pod, "pid": int(pid), "start": t0, "running": alive, "reconnects": reconnects})
    rec["followers"] = followers
    if not followers:
        return end("ERROR", "no followers")
    late = [f["pod"] for f in followers if ts(f["start"]) >= min(t_ready.values())]
    dead = [f["pod"] for f in followers if not f["running"]]
    if late or dead:
        return end("ERROR", f"trace incomplete: started after Ready {late}, ended early {dead}")

    gate = json.load(open(a.gate))
    order = list(gate["prompts"])
    cids = {gate["prompts"][n]["correlation_id"]: n for n in order}
    t_gate0 = min(gate["prompts"][n]["t_start"] for n in order)
    rec["t_gate_first"] = t_gate0

    lines = []
    for path in sorted(glob.glob(os.path.join(a.trace_dir, "*.log"))):
        pod = os.path.basename(path)[:-4]
        seen_raw = set()   # a reconnect resumes at the last saved line, which is then saved twice
        for raw in open(path, errors="replace"):
            if raw in seen_raw:
                continue
            seen_raw.add(raw)
            stamp, _, body = raw.partition(" ")
            if not body.startswith("{"):
                continue
            try:
                j = json.loads(body)
            except ValueError:
                continue
            if "session" not in j or "recv_ns" not in j:
                continue
            lines.append({"pod": pod, "log_time": stamp, "recv": j["recv_ns"] / 1e9, "session": j["session"],
                          "endpoint": j.get("endpoint"), "status": j.get("status")})
    rec["trace_lines"] = len(lines)
    seen = {}
    for ln in lines:
        if ln["session"] in cids:
            seen.setdefault(ln["session"], []).append(ln)
    missing = [cids[c] for c in cids if len(seen.get(c, [])) != 1]
    rec["gate_in_trace"] = {cids[c]: seen.get(c, []) for c in cids}
    if missing:
        return end("ERROR", f"gate requests not exactly once in the trace: {missing}")
    others = [ln for ln in lines if ln["session"] not in cids]
    before_ready = [ln for ln in others if ln["recv"] < t_both - 1.0]
    between = [ln for ln in others if t_both - 1.0 <= ln["recv"] < t_gate0]
    rec["other_before_ready"] = before_ready
    rec["other_between_ready_and_gate"] = between
    rec["gap_ready_to_gate_s"] = round(t_gate0 - t_both, 3)
    if between:
        return end("FAILED", f"{len(between)} model request(s) between Ready and the first gate request")
    return end("OK", "")


if __name__ == "__main__":
    sys.exit(main())
