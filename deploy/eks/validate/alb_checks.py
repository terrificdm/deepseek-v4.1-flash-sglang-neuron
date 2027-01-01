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

rollout / drain: every request carries an x-correlation-id header, which the balancer's request trace (its
--trace-file on stdout, BALANCER_TRACE_FILE in the manifest) names, so each long stream is tied to the balancer pod
that served it (its trace line in that pod's log, and the decode's access line from that pod's IP at the time the
trace gives). The pods being stopped are probed from inside (a TCP connect to their own port every second: the first
refusal is the SIGTERM anchor, since uvicorn closes its listening socket when it handles SIGTERM), and the ALB target
health and the Service's EndpointSlices are polled every second. A long stream of such a pod must have had its first
event before the action and end normally after max(its pod's SIGTERM anchor, the start of its ALB target's
draining). Every request is recorded.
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
    """The rollout / drain traffic: --long-streams long streams, one every --long-gap s, and once every long stream has
    its first event (+2 s) 2 workers of short requests (non-streamed, max_tokens 16, 0.5 s apart). Every request
    carries an x-correlation-id header, which the balancer's trace line names, and every request is recorded."""

    def __init__(self, a, tag):
        self.a, self.tag = a, tag
        self.long, self.short = [], []
        self.stop_short = threading.Event()
        self.lock = threading.Lock()
        self.first = [threading.Event() for _ in range(a.long_streams)]
        self.t_long_start = self.t_short_start = None

    def _long(self, i):
        rid = f"eks-{self.tag}-L{i}"
        t_first = []

        def seen(events):  # the stream's first SSE event
            if not t_first:
                t_first.append(events[0]["t"])
                self.first[i].set()
            return False
        r = post_sse(self.a.url, "/v1/chat/completions", long_body(self.a.max_tokens, True), timeout=3600, stop=seen,
                     headers={"x-correlation-id": rid})
        self.first[i].set()  # also after a failure, so the short workers do not wait for it
        usage = chat_usage(r["events"]) or {}
        rec = {"i": i, "id": rid, "status": r["status"], "error": r.get("error"),
               "done_marker": bool(r["events"]) and r["events"][-1]["data"] == "[DONE]",
               "finish": chat_finish(r["events"]), "completion_tokens": usage.get("completion_tokens"),
               "events": len(r["events"]), "t_start": r["t_start"], "t_first_event": t_first[0] if t_first else None,
               "t_end": r["t_end"], "body_head": (r.get("text") or "")[:300] or None}
        rec["ok"] = (r["status"] == 200 and rec["done_marker"] and not r.get("error") and rec["finish"] == "length"
                     and rec["completion_tokens"] == self.a.max_tokens)
        with self.lock:
            self.long.append(rec)

    def _short(self, w):
        n = 0
        while not self.stop_short.is_set():
            rid = f"eks-{self.tag}-S{w}-{n}"
            n += 1
            r = post_json(self.a.url, "/v1/chat/completions", short_body(), timeout=300,
                          headers={"x-correlation-id": rid})
            j = r["json"] if isinstance(r["json"], dict) else {}
            ch = (j.get("choices") or [{}])[0]
            rec = {"id": rid, "w": w, "status": r["status"], "error": r.get("error"), "finish": ch.get("finish_reason"),
                   "complete_json": bool(j), "t_start": r["t_start"], "t_end": r["t_end"],
                   "body_head": None if r["status"] == 200 else (r.get("text") or "")[:300]}
            rec["ok"] = r["status"] == 200 and rec["finish"] in ("stop", "length") and not r.get("error")
            with self.lock:
                self.short.append(rec)
            time.sleep(0.5)

    def start(self):
        self.t_long_start = now()
        self.threads = []
        for i in range(self.a.long_streams):
            t = threading.Thread(target=self._long, args=(i,), daemon=True)
            t.start()
            self.threads.append(t)
            if i < self.a.long_streams - 1:
                time.sleep(self.a.long_gap)
        deadline = now() + 120
        for e in self.first:
            e.wait(max(deadline - now(), 0))
        time.sleep(2)
        self.t_short_start = now()
        self.short_threads = [threading.Thread(target=self._short, args=(w,), daemon=True) for w in range(2)]
        for t in self.short_threads:
            t.start()

    def stop(self, tail):
        time.sleep(tail)
        self.stop_short.set()
        for t in self.short_threads + self.threads:
            t.join()

    def summary(self):
        return {"t_long_start": self.t_long_start, "t_short_start": self.t_short_start,
                "long": sorted(self.long, key=lambda x: x["i"]), "short": self.short, "short_count": len(self.short),
                "long_failed": [x for x in self.long if not x["ok"]], "short_failed": [x for x in self.short if not x["ok"]],
                "short_status_counts": {str(s): sum(1 for x in self.short if x["status"] == s)
                                        for s in sorted({x["status"] for x in self.short}, key=str)}}


class Poller(threading.Thread):
    """Calls fn() every second and keeps the changes of its {key: value} result as a timeline {key: [[t, value]]}."""

    def __init__(self, fn):
        super().__init__(daemon=True)
        self.fn, self.timeline, self.errors, self.halt = fn, {}, [], threading.Event()

    def run(self):
        while not self.halt.is_set():
            t = now()
            try:
                for k, v in self.fn().items():
                    tl = self.timeline.setdefault(k, [])
                    if not tl or tl[-1][1] != v:
                        tl.append([t, v])
            except Exception as ex:  # a failed poll is recorded and retried
                self.errors.append([t, str(ex)[:200]])
            time.sleep(1)


def target_group_arns(a):
    aws = os.environ.get("AWS_CLI", "aws")
    ing = kjson(a, "get", "ingress", a.ingress)
    host = ((ing.get("status") or {}).get("loadBalancer") or {}).get("ingress", [{}])[0].get("hostname")
    lbs = json.loads(sh([aws, "elbv2", "describe-load-balancers", "--output", "json"]).stdout)["LoadBalancers"]
    arn = next(x["LoadBalancerArn"] for x in lbs if x["DNSName"].lower() == (host or "").lower())
    return [tg["TargetGroupArn"] for tg in json.loads(sh([aws, "elbv2", "describe-target-groups", "--load-balancer-arn",
                                                          arn, "--output", "json"]).stdout)["TargetGroups"]]


def target_health_fn(a, arns):
    aws = os.environ.get("AWS_CLI", "aws")

    def fn():
        out = {}
        for arn in arns:
            for d in json.loads(sh([aws, "elbv2", "describe-target-health", "--target-group-arn", arn, "--output", "json"],
                                   timeout=20).stdout)["TargetHealthDescriptions"]:
                out[d["Target"]["Id"]] = (d["TargetHealth"]["State"], d["TargetHealth"].get("Reason"))
        return out
    return fn


def endpointslice_fn(a):
    def fn():
        out = {}
        for es in kjson(a, "get", "endpointslices", "-l", f"kubernetes.io/service-name={a.balancer_service}")["items"]:
            for ep in es.get("endpoints") or []:
                c = ep.get("conditions") or {}
                for ip in ep.get("addresses") or []:
                    out[ip] = (c.get("ready"), c.get("serving"), c.get("terminating"))
        return out
    return fn


PROBE = ("import socket,time\n"
         "while True:\n"
         "    t=time.time()\n"
         "    try:\n"
         "        s=socket.create_connection(('127.0.0.1',%d),timeout=0.5); s.close(); r='ok'\n"
         "    except ConnectionRefusedError: r='refused'\n"
         "    except Exception as e: r='error:'+type(e).__name__\n"
         "    print('%%.3f %%s'%%(t,r),flush=True)\n"
         "    time.sleep(1)\n")


class PodWatch(threading.Thread):
    """Polls the balancer pods every second: when each pod was first seen, its IP and node, its deletionTimestamp and
    deletionGracePeriodSeconds; follows each pod's log (kubectl logs -f) into <out>/<name>-logs/ once it runs."""

    def __init__(self, a, logdir):
        super().__init__(daemon=True)
        self.a, self.logdir, self.pods, self.halt, self.follow = a, logdir, {}, threading.Event(), {}
        os.makedirs(logdir, exist_ok=True)

    def run(self):
        while not self.halt.is_set():
            try:
                for p in kjson(self.a, "get", "pods", "-l", self.a.balancer_selector)["items"]:
                    md, st = p["metadata"], p.get("status") or {}
                    e = self.pods.setdefault(md["name"], {"first_seen": now(), "node": p["spec"].get("nodeName"),
                                                          "created": md.get("creationTimestamp")})
                    e["node"] = p["spec"].get("nodeName") or e["node"]
                    if st.get("podIP"):
                        e["ip"] = st["podIP"]
                    if md.get("deletionTimestamp") and "deletion" not in e:
                        e["deletion"] = md["deletionTimestamp"]
                        e["deletion_grace_s"] = md.get("deletionGracePeriodSeconds")
                        e["deletion_seen"] = now()
                    e["last_ready"] = any(c.get("type") == "Ready" and c.get("status") == "True"
                                          for c in st.get("conditions") or [])
                    running = any((cs.get("state") or {}).get("running") for cs in st.get("containerStatuses") or [])
                    if running and md["name"] not in self.follow:
                        f = open(os.path.join(self.logdir, md["name"] + ".log"), "w")
                        self.follow[md["name"]] = subprocess.Popen(
                            ["kubectl", "-n", self.a.namespace, "logs", "-f", "--timestamps", md["name"], "-c", "balancer"],
                            stdout=f, stderr=subprocess.STDOUT)
            except Exception as ex:  # a failed poll is recorded and retried
                self.pods.setdefault("_errors", []).append(str(ex)[:200])
            time.sleep(1)

    def stop(self):
        self.halt.set()
        self.join()
        time.sleep(5)
        for p in self.follow.values():
            if p.poll() is None:
                p.terminate()


def start_probe(a, pod, logdir):
    f = open(os.path.join(logdir, pod + ".probe"), "w")
    return subprocess.Popen(["kubectl", "-n", a.namespace, "exec", pod, "-c", "balancer", "--", "python3", "-u", "-c",
                             PROBE % a.balancer_port], stdout=f, stderr=subprocess.STDOUT)


def probe_times(logdir, pod, t_action):
    """The pod's SIGTERM anchor: the first 'refused' of its in-pod 1 s TCP probe of its own port, after an 'ok' before
    the action (uvicorn closes its listening socket when it handles SIGTERM, so this is at or after SIGTERM)."""
    rows = []
    try:
        for line in open(os.path.join(logdir, pod + ".probe")):
            f = line.split()
            if len(f) == 2 and re.match(r"^\d+\.\d+$", f[0]):
                rows.append((float(f[0]), f[1]))
    except OSError:
        pass
    ok_before = any(r == "ok" and t < t_action for t, r in rows)
    refused = next((t for t, r in rows if r == "refused" and t > t_action), None)
    return {"samples": len(rows), "ok_before_action": ok_before, "first_refused": refused,
            "last_ok": max((t for t, r in rows if r == "ok"), default=None),
            "errors": sorted({r for _, r in rows if r.startswith("error")})}


def trace_lines(logdir):
    """{correlation id: (pod, trace line)} from the followed balancer logs (the --trace-file lines on stdout)."""
    out = {}
    for fn in os.listdir(logdir):
        if not fn.endswith(".log"):
            continue
        for line in open(os.path.join(logdir, fn), errors="replace"):
            parts = line.split(" ", 1)
            if len(parts) == 2 and parts[1].startswith("{"):
                try:
                    j = json.loads(parts[1])
                except ValueError:
                    continue
                if j.get("session"):
                    out.setdefault(j["session"], []).append((fn[:-4], j))
    return out


def follow_decode(a, logdir):
    """Follows the decode's log into <logdir>/decode.log for the whole check: `kubectl logs` without -f reads only the
    current file, and the kubelet rotates a busy decode log (10 MiB) within minutes."""
    f = open(os.path.join(logdir, "decode.log"), "w")
    return subprocess.Popen(["kubectl", "-n", a.namespace, "logs", "-f", "--timestamps", "--since=30s", decode_pod(a)]
                            + (["-c", a.decode_container] if a.decode_container else []), stdout=f, stderr=subprocess.STDOUT)


def decode_posts(a, since, logdir=None):
    """[(t, source ip)] of the decode's 'POST /v1/chat/completions' access lines since epoch time `since` (from the
    followed log in <logdir>/decode.log when there is one)."""
    path = os.path.join(logdir, "decode.log") if logdir else None
    if path and os.path.exists(path):
        out = open(path, errors="replace").read()
    else:
        out = sh(["kubectl", "-n", a.namespace, "logs", decode_pod(a), "--timestamps", "--since-time", iso(since)]
                 + (["-c", a.decode_container] if a.decode_container else [])).stdout
    res = []
    for line in out.splitlines():
        m = re.search(r'INFO:\s+([0-9a-fA-F.:]+):\d+ - "POST /v1/chat/completions', line)
        if m:
            res.append((parse_ts(line.split(" ", 1)[0]), m.group(1)))
    return res


def pod_events(a, names):
    items = kjson(a, "get", "events")["items"]
    out = {n: [] for n in names}
    for ev in items:
        t = ev.get("eventTime") or ev.get("lastTimestamp") or ev.get("firstTimestamp")
        for n in names:
            if (ev.get("involvedObject") or {}).get("name") == n or n in (ev.get("message") or ""):
                out[n].append({"reason": ev.get("reason"), "object": (ev.get("involvedObject") or {}).get("name"),
                               "message": (ev.get("message") or "")[:200], "time": t})
    return out


def judge_streams(a, s, w, logdir, th, es, targets, t_action):
    """Attributes each long stream to a balancer pod and checks the D-REV-68 span condition for the target pods.
    Returns (record, error or None, condition met)."""
    traces = trace_lines(logdir)
    posts = [x for x in decode_posts(a, s["t_long_start"] - 5, logdir) if x[0] >= s["t_long_start"] - 5]
    ip = {n: w.pods.get(n, {}).get("ip") for n in w.pods if not n.startswith("_")}
    evs = pod_events(a, targets)
    anchors = {}
    for n in targets:
        e = w.pods.get(n, {})
        pr = probe_times(logdir, n, t_action)
        # the transition of the pod's IP into draining after the action (an IP can be reused by a later pod while the
        # earlier pod's target still drains, so a draining state already present before the action does not count)
        drain_start, prev = None, None
        for t, v in th.timeline.get(ip.get(n), []) if ip.get(n) else []:
            if v[0] == "draining" and prev not in (None, "draining") and t >= t_action:
                drain_start = t
                break
            prev = v[0]
        dreq = parse_ts(e["deletion"]) - float(e["deletion_grace_s"]) if "deletion" in e and e.get("deletion_grace_s") is not None else None
        kill = [parse_ts(x["time"]) for x in evs[n] if x["reason"] == "Killing" and x["time"]]
        es_tl = es.timeline.get(ip.get(n), [])
        anchors[n] = {"ip_recorded": bool(ip.get(n)), "probe": pr, "sigterm_anchor_first_refused": pr["first_refused"],
                      "target_draining_start": drain_start,
                      "target_health_timeline": th.timeline.get(ip.get(n), []),
                      "endpointslice_timeline": es_tl,
                      "endpointslice_first_not_ready": next((t for t, v in es_tl if v[0] is False), None),
                      "delete_request": dreq, "deletionTimestamp": e.get("deletion"),
                      "deletionGracePeriodSeconds": e.get("deletion_grace_s"),
                      "killing_event": min(kill) if kill else None,
                      "watch_first_saw_deletion": e.get("deletion_seen"), "action": t_action, "events": evs[n]}
        anchors[n]["gate"] = (None if pr["first_refused"] is None or drain_start is None
                              else max(pr["first_refused"], drain_start))
    streams, used = [], set()
    for x in s["long"]:
        tr = traces.get(x["id"], [])
        pod, line = (tr[0] if len(tr) == 1 else (None, None))
        backend = None
        if line and ip.get(pod) and line.get("d_headers_ms") is not None:
            # the closest decode line from the pod's IP within 2 s, each decode line used for one stream only
            t_d = line["recv_ns"] / 1e9 + line["d_headers_ms"] / 1e3
            c = sorted((abs(t - t_d), k) for k, (t, src) in enumerate(posts)
                       if src == ip[pod] and abs(t - t_d) <= 2 and k not in used)
            if c:
                used.add(c[0][1])
                backend = posts[c[0][1]][0]
        gate = anchors.get(pod, {}).get("gate") if pod in targets else None
        streams.append({"i": x["i"], "id": x["id"], "trace_lines": len(tr), "pod": pod,
                        "trace_status": line and line.get("status"), "backend_line_from_pod_ip": backend,
                        "attributed": bool(pod and backend is not None), "on_target_pod": pod in targets,
                        "first_event_before_action": x["t_first_event"] is not None and x["t_first_event"] < t_action,
                        "ok": x["ok"], "t_end": x["t_end"], "gate": gate,
                        "meets": bool(pod in targets and backend is not None and x["ok"] and x["t_first_event"] is not None
                                      and x["t_first_event"] < t_action and gate is not None and x["t_end"] > gate)})
    rec = {"anchors": anchors, "streams": streams, "target_health_poll_errors": th.errors[-20:],
           "endpointslice_poll_errors": es.errors[-20:]}
    err = None
    if any(s_["trace_lines"] == 0 for s_ in streams):
        err = "a long stream has no balancer trace line (log follow or trace missing)"
    elif any(not v["ip_recorded"] or not v["probe"]["ok_before_action"] for v in anchors.values()):
        err = "a target pod has no IP or its TCP probe did not run before the action"
    elif any(v["gate"] is None for n, v in anchors.items() if any(x["pod"] == n for x in streams)):
        err = "no SIGTERM anchor (probe refusal) or no ALB draining state recorded for a target pod that served a stream"
    # record only: the earlier rules (original: the pod's deletionTimestamp; D-REV-67: its delete request)
    rec["record_original_rule"] = any(x["ok"] and x["t_start"] < t_action and w.pods.get(n, {}).get("deletion")
                                      and x["t_end"] > parse_ts(w.pods[n]["deletion"])
                                      for x in s["long"] for n in targets)
    rec["record_d_rev_67_rule"] = any(st["pod"] in targets and st["ok"] and anchors[st["pod"]]["delete_request"]
                                      and st["t_end"] > anchors[st["pod"]]["delete_request"] for st in streams)
    return rec, err, any(x["meets"] for x in streams)


def ready_count(a):
    return sum(1 for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
               if not p["metadata"].get("deletionTimestamp") and any(
                   c.get("type") == "Ready" and c.get("status") == "True"
                   for c in (p.get("status") or {}).get("conditions") or []))


def run_with_watchers(a, name, targets_fn, action):
    """Common frame of rollout and drain: watchers, traffic, probes on the target pods, the action, judgement."""
    logdir = os.path.join(a.out, f"{name}-logs")
    w = PodWatch(a, logdir)
    w.start()
    dec = follow_decode(a, logdir)
    th = Poller(target_health_fn(a, target_group_arns(a)))
    es = Poller(endpointslice_fn(a))
    th.start()
    es.start()
    time.sleep(3)
    targets, ctx = targets_fn()
    probes = [start_probe(a, n, logdir) for n in targets]
    tr = Traffic(a, f"{name}-{int(now())}")
    tr.start()
    while now() < tr.t_long_start + a.lead:
        time.sleep(0.2)
    t_action = now()
    res = action(ctx)
    tr.stop(a.tail)
    time.sleep(3)
    th.halt.set()
    es.halt.set()
    w.stop()
    for p in probes + [dec]:
        if p.poll() is None:
            p.terminate()
    s = tr.summary()
    rec, err, met = judge_streams(a, s, w, logdir, th, es, targets, t_action)
    rec.update({"targets": targets, "t_action": iso(t_action), "pod_watch": w.pods, "traffic": s,
                "target_health": th.timeline, "endpointslices": es.timeline})
    return rec, err, met, s, res, t_action


def cmd_rollout(a):
    def targets():
        before = sorted(p["metadata"]["name"] for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"])
        return before, before

    def action(_):
        sh(["kubectl", "-n", a.namespace, "rollout", "restart", f"deployment/{a.balancer}"])
        st = sh(["kubectl", "-n", a.namespace, "rollout", "status", f"deployment/{a.balancer}", "--timeout=30m"],
                check=False)
        return {"rc": st.returncode, "stdout": st.stdout[-2000:], "t_done": now()}
    rec, err, met, s, res, t_action = run_with_watchers(a, "rollout", targets, action)
    before = set(rec["targets"])
    after = {p["metadata"]["name"] for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
             if not p["metadata"].get("deletionTimestamp")}
    rec.update({"balancer": a.balancer, "pods_before": sorted(before), "pods_after": sorted(after),
                "t_rollout_done": iso(res["t_done"]), "rollout_status": res["stdout"]})
    if err:
        return finish(a, "rollout", rec, "ERROR", err)
    checks = {"rollout_status_ok": res["rc"] == 0, "no_failed_long": not s["long_failed"],
              "no_failed_short": not s["short_failed"], "all_pods_replaced": bool(after) and not (before & after),
              "a_stream_of_an_old_pod_ends_after_its_sigterm_and_draining": met}
    rec["checks"] = checks
    bad = [k for k, v in checks.items() if not v]
    return finish(a, "rollout", rec, "OK" if not bad else "FAILED", " ".join(bad))


def cmd_drain(a):
    def targets():
        pods = kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
        node = a.node or (pods[0]["spec"].get("nodeName") if pods else None)
        if not node:
            raise RuntimeError("no balancer pod to find a node from; pass --node")
        return sorted(p["metadata"]["name"] for p in pods if p["spec"].get("nodeName") == node), node

    def action(node):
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
        return {"node": node, "dr": dr, "t_done": t_done, "min_ready": min_ready, "stop_poll": stop_poll, "pt": pt}
    rec, err, met, s, res, t_action = run_with_watchers(a, "drain", targets, action)
    res["stop_poll"].set()
    res["pt"].join()
    un = sh(["kubectl", "uncordon", res["node"]], check=False)
    time.sleep(5)
    placement = {p["metadata"]["name"]: p["spec"].get("nodeName")
                 for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]}
    dr = res["dr"]
    rec.update({"node": res["node"], "balancer_pods_on_node": rec["targets"], "t_drain": iso(t_action),
                "t_drain_done": iso(res["t_done"]), "drain_stdout": dr.stdout[-3000:], "drain_stderr": dr.stderr[-2000:],
                "uncordon_rc": un.returncode, "record_min_ready_balancers_during_drain": min(res["min_ready"]),
                "record_placement_after_uncordon": placement})
    if err:
        return finish(a, "drain", rec, "ERROR", err)
    checks = {"drain_exit_0": dr.returncode == 0, "no_failed_long": not s["long_failed"],
              "no_failed_short": not s["short_failed"],
              "a_stream_of_the_drained_pod_ends_after_its_sigterm_and_draining": met}
    rec["checks"] = checks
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
    ap.add_argument("--long-gap", type=float, default=1.0, help="rollout/drain: seconds between the long streams' starts")
    ap.add_argument("--balancer-service", default="dsv41-balancer", help="the balancer Service (its EndpointSlices)")
    ap.add_argument("--balancer-port", type=int, default=8000)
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
