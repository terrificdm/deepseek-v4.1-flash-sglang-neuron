#!/usr/bin/env python3
"""alb_checks.py: the load-balancer behaviour checks (deploy/eks validation, item 4), run from a client through the ALB.

  alb_checks.py cfg        --ingress NAME [--admin-cidr CIDR]           ALB, listener, target group attributes
  alb_checks.py silent     --url URL                                    a non-streamed request silent for > 60 s
  alb_checks.py disconnect --url URL --decode-selector SEL              a client closes a stream; decode releases it
  alb_checks.py rollout    --url URL --balancer DEPLOY --balancer-selector SEL   rolling restart under traffic
  alb_checks.py drain      --url URL --balancer-selector SEL [--node NODE]       drain a CPU node under traffic

Common: --namespace (default $NAMESPACE or dsv41), --out DIR (evidence), --max-tokens (default 30000). Long requests
are chat completions with temperature 0 and ignore_eos, so they run for max_tokens tokens. Needs kubectl (and the aws
CLI for cfg) with access to the cluster. Each command writes <out>/<command>.json and ends with ALB_<CMD>_OK,
ALB_<CMD>_FAILED <reason>, ALB_<CMD>_INVALID <reason> (the condition under test was not reached, for example the
request ended too soon: rerun once as the message says; an invalid run is neither a pass nor a fail) or
ALB_<CMD>_ERROR <reason> (the check itself could not be evaluated: fix the cause, it is not a result).
"""
import argparse
import datetime
import json
import os
import re
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from vcommon import chat_finish, chat_text, chat_usage, now, post_json, post_sse, write_json  # noqa: E402

M = "deepseek-ai/DeepSeek-V4.1-Flash"
LONG_PROMPT = "Write a very long story about a journey along the Yangtze River."


def sh(args, check=True, timeout=None):
    p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if check and p.returncode != 0:
        raise RuntimeError(f"{' '.join(args)} -> {p.returncode}: {p.stderr.strip()[:500]}")
    return p


def kjson(a, *args):
    return json.loads(sh(["kubectl", "-n", a.namespace, *args, "-o", "json"]).stdout)


def long_body(max_tokens, stream):
    b = {"model": M, "max_tokens": max_tokens, "temperature": 0, "ignore_eos": True, "stream": stream,
         "messages": [{"role": "user", "content": LONG_PROMPT}]}
    if stream:  # usage in every chunk (SGLang's continuous_usage_stats): the tokens received so far
        b["stream_options"] = {"include_usage": True, "continuous_usage_stats": True}
    return b


def short_body():
    return {"model": M, "max_tokens": 16, "temperature": 0, "messages": [{"role": "user", "content": "Say hello."}]}


def iso(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def parse_ts(s):
    """RFC 3339 (kubectl --timestamps, metadata timestamps) -> epoch seconds."""
    s = s.strip().replace("Z", "+00:00")
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?([+-]\d\d:\d\d)", s)
    if not m:
        raise ValueError(s)
    frac = (m.group(2) or ".0")[:7]
    return datetime.datetime.fromisoformat(m.group(1) + frac + m.group(3)).timestamp()


def finish(a, name, rec, verdict, reason=""):
    rec["verdict"] = verdict
    rec["reason"] = reason
    write_json(os.path.join(a.out, f"{name}.json"), rec)
    print(f"ALB_{name.upper()}_{verdict} {reason}".rstrip())
    return 0 if verdict == "OK" else 1


# ---- cfg
def annotation_attrs(ann, key):
    out = {}
    for kv in (ann.get(key) or "").split(","):
        if "=" in kv:
            k, v = kv.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def cmd_cfg(a):
    aws = os.environ.get("AWS_CLI", "aws")
    ing = kjson(a, "get", "ingress", a.ingress)
    ann = ing["metadata"].get("annotations") or {}
    host = ((ing.get("status") or {}).get("loadBalancer") or {}).get("ingress", [{}])[0].get("hostname")
    rec = {"ingress": a.ingress, "annotations": ann, "hostname_recorded": bool(host)}
    if not host:
        return finish(a, "cfg", rec, "FAILED", "the ingress has no load balancer hostname")
    lbs = json.loads(sh([aws, "elbv2", "describe-load-balancers", "--output", "json"]).stdout)["LoadBalancers"]
    lb = next((x for x in lbs if x["DNSName"].lower() == host.lower()), None)
    if not lb:
        return finish(a, "cfg", rec, "FAILED", "no load balancer with the ingress hostname")
    arn = lb["LoadBalancerArn"]
    attrs = {x["Key"]: x["Value"] for x in json.loads(sh(
        [aws, "elbv2", "describe-load-balancer-attributes", "--load-balancer-arn", arn, "--output", "json"]).stdout)["Attributes"]}
    listeners = json.loads(sh([aws, "elbv2", "describe-listeners", "--load-balancer-arn", arn, "--output", "json"]).stdout)["Listeners"]
    tgs = json.loads(sh([aws, "elbv2", "describe-target-groups", "--load-balancer-arn", arn, "--output", "json"]).stdout)["TargetGroups"]
    tg_attrs = {}
    for tg in tgs:
        tg_attrs[tg["TargetGroupName"]] = {x["Key"]: x["Value"] for x in json.loads(sh(
            [aws, "elbv2", "describe-target-group-attributes", "--target-group-arn", tg["TargetGroupArn"],
             "--output", "json"]).stdout)["Attributes"]}
    sgs = json.loads(sh([aws, "ec2", "describe-security-groups", "--group-ids", *lb.get("SecurityGroups", []),
                         "--output", "json"]).stdout)["SecurityGroups"] if lb.get("SecurityGroups") else []
    want_lb = annotation_attrs(ann, "alb.ingress.kubernetes.io/load-balancer-attributes")
    want_tg = annotation_attrs(ann, "alb.ingress.kubernetes.io/target-group-attributes")
    idle = int(attrs.get("idle_timeout.timeout_seconds", "0"))
    inbound = []
    for sg in sgs:
        for p in sg.get("IpPermissions", []):
            inbound += [("v4", r["CidrIp"], p.get("FromPort"), p.get("ToPort")) for r in p.get("IpRanges", [])]
            inbound += [("v6", r["CidrIpv6"], p.get("FromPort"), p.get("ToPort")) for r in p.get("Ipv6Ranges", [])]
            inbound += [("sg", g["GroupId"], p.get("FromPort"), p.get("ToPort")) for g in p.get("UserIdGroupPairs", [])]
    checks = {
        "type_application": lb["Type"] == "application",
        "internet_facing": lb["Scheme"] == "internet-facing",
        "idle_equals_manifest": str(idle) == want_lb.get("idle_timeout.timeout_seconds"),
        "idle_below_600": 0 < idle < 600,
        "only_http_80": len(listeners) >= 1 and all(x["Protocol"] == "HTTP" and x["Port"] == 80 for x in listeners),
        "target_type_ip": bool(tgs) and all(tg["TargetType"] == "ip" for tg in tgs),
        "lor_algorithm": bool(tgs) and all(v.get("load_balancing.algorithm.type") == "least_outstanding_requests"
                                           for v in tg_attrs.values()),
        "health_path": bool(tgs) and all(tg.get("HealthCheckPath") == "/health" for tg in tgs),
        "dereg_equals_manifest": bool(tgs) and all(
            v.get("deregistration_delay.timeout_seconds") == want_tg.get("deregistration_delay.timeout_seconds")
            for v in tg_attrs.values()),
        "sg_inbound_admin_only": bool(inbound) and all(k == "v4" and c == a.admin_cidr for k, c, _, _ in inbound),
    }
    rec.update({"idle_timeout": idle, "lb_attributes": attrs, "listeners": [(x["Protocol"], x["Port"]) for x in listeners],
                "target_groups": [{k: tg.get(k) for k in ("TargetType", "HealthCheckPath", "Protocol", "Port")}
                                  for tg in tgs], "target_group_attributes": list(tg_attrs.values()),
                "sg_inbound": inbound, "manifest_lb_attributes": want_lb, "manifest_tg_attributes": want_tg,
                "checks": checks})
    bad = [k for k, v in checks.items() if not v]
    return finish(a, "cfg", rec, "OK" if not bad else "FAILED", " ".join(bad))


# ---- silent
def cmd_silent(a):
    rec = {"url": a.url, "max_tokens": a.max_tokens}
    body = long_body(a.max_tokens, False)
    r = post_json(a.url, "/v1/chat/completions", body, timeout=3600)
    j = r["json"] or {}
    ct = (j.get("usage") or {}).get("completion_tokens")
    silent = (r.get("t_headers") or r["t_end"]) - r["t_start"]
    rec.update({"request": body, "status": r["status"], "error": r.get("error"), "completion_tokens": ct,
                "silent_s": silent, "t_start": iso(r["t_start"]), "t_end": iso(r["t_end"]),
                "body_head": r["text"][:300]})
    if r["status"] == 200 and ct == a.max_tokens and silent > 60:
        return finish(a, "silent", rec, "OK", f"silent {silent:.1f} s, {ct} tokens")
    if r["status"] == 200 and ct == a.max_tokens and silent <= 60:
        return finish(a, "silent", rec, "INVALID", f"only {silent:.1f} s: rerun once with --max-tokens {2 * a.max_tokens}")
    return finish(a, "silent", rec, "FAILED", f"status {r['status']} tokens {ct} silent {silent:.1f} s {r.get('error') or ''}")


# ---- disconnect
def decode_pod(a):
    pods = kjson(a, "get", "pods", "-l", a.decode_selector)["items"]
    if len(pods) != 1:
        raise RuntimeError(f"{len(pods)} pods match {a.decode_selector}, expected 1")
    return pods[0]["metadata"]["name"]


def decode_batches(a, pod, since):
    """[(t, running)] of the decode's 'Decode batch, #running-req: N' lines since epoch time `since`."""
    out = sh(["kubectl", "-n", a.namespace, "logs", pod, "--timestamps", "--since-time", iso(since)]
             + (["-c", a.decode_container] if a.decode_container else [])).stdout
    res = []
    for line in out.splitlines():
        m = re.search(r"Decode batch.*?#running-req: (\d+)", line)
        if m:
            res.append((parse_ts(line.split(" ", 1)[0]), int(m.group(1))))
    return res


def cmd_disconnect(a):
    pod = decode_pod(a)
    rec = {"url": a.url, "decode_pod": pod, "max_tokens": a.max_tokens}
    t_pre = now()
    time.sleep(a.idle_wait)
    pre = [x for x in decode_batches(a, pod, t_pre - 30) if x[1] >= 1 and x[0] <= now()]
    rec["busy_lines_before"] = len(pre)
    if pre:
        return finish(a, "disconnect", rec, "INVALID", "decode was not idle in the 30 s before the check")
    body = long_body(a.max_tokens, True)

    def stop(events):
        n = sum(1 for e in events if isinstance(e["data"], dict) and any(
            (c.get("delta") or {}).get("content") for c in e["data"].get("choices") or []))
        return n >= a.chunks and now() - events[0]["t"] >= a.min_secs

    r = post_sse(a.url, "/v1/chat/completions", body, timeout=3600, stop=stop)
    rec.update({"request": body, "status": r["status"], "closed_early": r["closed_early"], "error": r.get("error"),
                "t_start": iso(r["t_start"])})
    if not r["closed_early"]:
        return finish(a, "disconnect", rec, "FAILED", f"the stream did not reach the close point (status {r['status']})")
    t = r["t_close"]
    chunks = sum(1 for e in r["events"] if isinstance(e["data"], dict) and any(
        (c.get("delta") or {}).get("content") for c in e["data"].get("choices") or []))
    toks = (chat_usage(r["events"]) or {}).get("completion_tokens")
    first = next((e["t"] for e in r["events"]), r["t_start"])
    rec.update({"t_close": iso(t), "content_chunks_before_close": chunks, "tokens_before_close": toks})
    if not toks:
        return finish(a, "disconnect", rec, "ERROR", "no usage.completion_tokens in the stream (stream_options): "
                      "the check could not be evaluated")
    rate = toks / max(t - first, 1e-3)
    remaining = (a.max_tokens - toks) / rate
    rec.update({"rate_tokens_per_s": rate, "remaining_s_if_not_released": remaining})
    wait = t + 120 - now()
    if wait > 0:
        time.sleep(wait)
    lines = decode_batches(a, pod, r["t_start"] - 5)
    during = [x for x in lines if r["t_start"] <= x[0] <= t and x[1] >= 1]
    late = [x for x in lines if t + 30 < x[0] <= t + 120 and x[1] >= 1]
    last_busy = max((x[0] for x in lines if x[1] >= 1 and x[0] <= t + 120), default=None)
    after = post_json(a.url, "/v1/chat/completions", short_body(), timeout=300)
    rec.update({"busy_lines_during": len(during), "busy_lines_after_t_plus_30": len(late),
                "last_busy_line_after_close_s": None if last_busy is None else last_busy - t,
                "decode_lines": [(iso(x), n) for x, n in lines][-400:],
                "after_request_status": after["status"]})
    if remaining <= 60:
        return finish(a, "disconnect", rec, "INVALID",
                      f"the request would have ended {remaining:.0f} s after the close: rerun with --max-tokens {2 * a.max_tokens}")
    checks = {"ran_on_decode": bool(during), "released_within_30s": not late, "service_ok_after": after["status"] == 200}
    rec["checks"] = checks
    bad = [k for k, v in checks.items() if not v]
    return finish(a, "disconnect", rec, "OK" if not bad else "FAILED", " ".join(bad))


# ---- traffic for rollout / drain
class Traffic:
    def __init__(self, a):
        self.a = a
        self.long = []
        self.short = []
        self.stop_short = threading.Event()
        self.threads = []
        self.lock = threading.Lock()

    def _long(self, i):
        r = post_sse(self.a.url, "/v1/chat/completions", long_body(self.a.max_tokens, True), timeout=3600)
        usage = chat_usage(r["events"]) or {}
        rec = {"i": i, "status": r["status"], "done": r["done"], "error": r.get("error"),
               "finish": chat_finish(r["events"]), "completion_tokens": usage.get("completion_tokens"),
               "chunks": len(r["events"]), "t_start": r["t_start"], "t_end": r["t_end"]}
        rec["ok"] = (r["status"] == 200 and r["done"] and not r.get("error") and rec["finish"] == "length"
                     and rec["completion_tokens"] == self.a.max_tokens)
        with self.lock:
            self.long.append(rec)

    def _short(self, w):
        while not self.stop_short.is_set():
            r = post_json(self.a.url, "/v1/chat/completions", short_body(), timeout=300)
            ch = ((r["json"] or {}).get("choices") or [{}])[0]
            rec = {"w": w, "status": r["status"], "error": r.get("error"), "finish": ch.get("finish_reason"),
                   "t_start": r["t_start"], "t_end": r["t_end"]}
            rec["ok"] = r["status"] == 200 and rec["finish"] in ("stop", "length") and not r.get("error")
            with self.lock:
                self.short.append(rec)
            time.sleep(0.5)

    def start(self):
        for i in range(self.a.long_streams):
            self.threads.append(threading.Thread(target=self._long, args=(i,), daemon=True))
        self.short_threads = [threading.Thread(target=self._short, args=(w,), daemon=True) for w in range(2)]
        for t in self.threads + self.short_threads:
            t.start()

    def stop(self, tail):
        time.sleep(tail)
        self.stop_short.set()
        for t in self.short_threads + self.threads:
            t.join()

    def summary(self):
        lf = [x for x in self.long if not x["ok"]]
        sf = [x for x in self.short if not x["ok"]]
        return {"long": sorted(self.long, key=lambda x: x["i"]), "short_count": len(self.short),
                "short_failed": sf, "long_failed": lf,
                "short_status_counts": {str(s): sum(1 for x in self.short if x["status"] == s)
                                        for s in sorted({x["status"] for x in self.short}, key=str)}}


class PodWatch(threading.Thread):
    """Polls the balancer pods every second; records when each pod was first seen and its deletionTimestamp."""

    def __init__(self, a):
        super().__init__(daemon=True)
        self.a = a
        self.pods = {}
        self.halt = threading.Event()

    def run(self):
        while not self.halt.is_set():
            try:
                for p in kjson(self.a, "get", "pods", "-l", self.a.balancer_selector)["items"]:
                    md = p["metadata"]
                    e = self.pods.setdefault(md["name"], {"first_seen": now(), "node": p["spec"].get("nodeName"),
                                                          "created": md.get("creationTimestamp")})
                    if md.get("deletionTimestamp") and "deletion" not in e:
                        e["deletion"] = md["deletionTimestamp"]
                        e["deletion_seen"] = now()
                    ready = any(c.get("type") == "Ready" and c.get("status") == "True"
                                for c in (p.get("status") or {}).get("conditions") or [])
                    e["last_ready"] = ready
            except Exception as ex:  # a failed poll is recorded and retried
                self.pods.setdefault("_errors", []).append(str(ex)[:200])
            time.sleep(1)


def ready_count(a):
    return sum(1 for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
               if not p["metadata"].get("deletionTimestamp") and any(
                   c.get("type") == "Ready" and c.get("status") == "True"
                   for c in (p.get("status") or {}).get("conditions") or []))


def spans(longs, t):
    return [x["i"] for x in longs if x["t_start"] < t < x["t_end"]]


def cmd_rollout(a):
    before = {p["metadata"]["name"] for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]}
    w = PodWatch(a)
    w.start()
    tr = Traffic(a)
    tr.start()
    time.sleep(a.lead)
    t_restart = now()
    sh(["kubectl", "-n", a.namespace, "rollout", "restart", f"deployment/{a.balancer}"])
    st = sh(["kubectl", "-n", a.namespace, "rollout", "status", f"deployment/{a.balancer}", "--timeout=30m"], check=False)
    t_done = now()
    tr.stop(a.tail)
    w.halt.set()
    w.join()
    after = {p["metadata"]["name"] for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
             if not p["metadata"].get("deletionTimestamp")}
    dels = sorted(parse_ts(v["deletion"]) for k, v in w.pods.items() if k in before and "deletion" in v)
    s = tr.summary()
    span = spans(s["long"], dels[0]) if dels else []
    checks = {"rollout_status_ok": st.returncode == 0, "no_failed_long": not s["long_failed"],
              "no_failed_short": not s["short_failed"], "all_pods_replaced": bool(after) and not (before & after),
              "a_stream_spans_old_pod_deletion": bool(span) and all(
                  x["t_start"] < t_restart for x in s["long"] if x["i"] in span)}
    rec = {"balancer": a.balancer, "pods_before": sorted(before), "pods_after": sorted(after),
           "t_restart": iso(t_restart), "t_rollout_done": iso(t_done), "rollout_status": st.stdout[-2000:],
           "first_old_deletion": iso(dels[0]) if dels else None, "streams_spanning": span, "pod_watch": w.pods,
           "traffic": s, "checks": checks}
    bad = [k for k, v in checks.items() if not v]
    return finish(a, "rollout", rec, "OK" if not bad else "FAILED", " ".join(bad))


def cmd_drain(a):
    pods = kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
    node = a.node or (pods[0]["spec"].get("nodeName") if pods else None)
    if not node:
        raise RuntimeError("no balancer pod to find a node from; pass --node")
    on_node = {p["metadata"]["name"] for p in pods if p["spec"].get("nodeName") == node}
    w = PodWatch(a)
    w.start()
    tr = Traffic(a)
    tr.start()
    time.sleep(a.lead)
    t_drain = now()
    min_ready = [ready_count(a)]
    stop_poll = threading.Event()

    def poll():
        while not stop_poll.is_set():
            try:
                min_ready.append(ready_count(a))
            except Exception:
                pass
            time.sleep(1)

    pt = threading.Thread(target=poll, daemon=True)
    pt.start()
    dr = sh(["kubectl", "drain", node, "--ignore-daemonsets", "--delete-emptydir-data", "--timeout=15m"], check=False)
    t_done = now()
    tr.stop(a.tail)
    stop_poll.set()
    pt.join()
    w.halt.set()
    w.join()
    un = sh(["kubectl", "uncordon", node], check=False)
    time.sleep(5)
    placement = {p["metadata"]["name"]: p["spec"].get("nodeName")
                 for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]}
    dels = sorted(parse_ts(v["deletion"]) for k, v in w.pods.items() if k in on_node and "deletion" in v)
    s = tr.summary()
    span = spans(s["long"], dels[0]) if dels else []
    checks = {"drain_exit_0": dr.returncode == 0, "no_failed_long": not s["long_failed"],
              "no_failed_short": not s["short_failed"],
              "a_stream_spans_eviction": bool(span) and all(x["t_start"] < t_drain for x in s["long"] if x["i"] in span)}
    rec = {"node": node, "balancer_pods_on_node": sorted(on_node), "t_drain": iso(t_drain), "t_drain_done": iso(t_done),
           "drain_stdout": dr.stdout[-3000:], "drain_stderr": dr.stderr[-2000:], "uncordon_rc": un.returncode,
           "eviction": iso(dels[0]) if dels else None, "streams_spanning": span,
           "record_min_ready_balancers_during_drain": min(min_ready), "record_placement_after_uncordon": placement,
           "pod_watch": w.pods, "traffic": s, "checks": checks}
    bad = [k for k, v in checks.items() if not v]
    return finish(a, "drain", rec, "OK" if not bad else "FAILED", " ".join(bad))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["cfg", "silent", "disconnect", "rollout", "drain"])
    ap.add_argument("--url", default=os.environ.get("ALB_URL"))
    ap.add_argument("--namespace", default=os.environ.get("NAMESPACE", "dsv41"))
    ap.add_argument("--out", required=True)
    ap.add_argument("--max-tokens", type=int, default=30000)
    ap.add_argument("--ingress", default="dsv41")
    ap.add_argument("--admin-cidr", default=os.environ.get("ADMIN_CIDR"))
    ap.add_argument("--decode-selector", default="app.kubernetes.io/name=dsv41-decode")
    ap.add_argument("--decode-container", default="server")
    ap.add_argument("--balancer", default="dsv41-balancer", help="the balancer Deployment")
    ap.add_argument("--balancer-selector", default="app.kubernetes.io/name=dsv41-balancer")
    ap.add_argument("--node", help="drain: the CPU node (default: the node of the first balancer pod)")
    ap.add_argument("--chunks", type=int, default=50, help="disconnect: content chunks before the close")
    ap.add_argument("--min-secs", type=float, default=10, help="disconnect: seconds of streaming before the close")
    ap.add_argument("--idle-wait", type=float, default=30, help="disconnect: seconds of decode idleness checked first")
    ap.add_argument("--long-streams", type=int, default=4)
    ap.add_argument("--lead", type=float, default=30, help="rollout/drain: seconds of traffic before the action")
    ap.add_argument("--tail", type=float, default=60, help="rollout/drain: seconds of short traffic after the action")
    a = ap.parse_args()
    if a.cmd != "cfg" and not a.url:
        ap.error("--url (or ALB_URL) is required")
    if a.cmd == "cfg" and not a.admin_cidr:
        ap.error("--admin-cidr (or ADMIN_CIDR) is required")
    a.url = (a.url or "").rstrip("/")
    os.makedirs(a.out, exist_ok=True)
    return globals()["cmd_" + a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
