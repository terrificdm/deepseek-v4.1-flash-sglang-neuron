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

Evidence rules (ACCEPTANCE 2027-01-02 04:20Z): the decode log is followed (kubectl logs -f) for the whole check,
from before the idle window of disconnect; the clocks of the decode and balancer nodes are measured against this host
at the start and the end (ERROR above 0.25 s uncertainty; a stream must end at or after its anchors plus that
uncertainty) and their timestamps converted; client durations and waits use
the monotonic clock. Long streams are matched to decode access lines one to one (least total difference, 2 s, same
pod IP; ERROR when the best matchings differ in which streams they match). Target health (boto3, one client) and the
EndpointSlices are sampled on a 1 s schedule and every sample is saved (<name>-samples.json); a gap over 3 s in the
key interval is an ERROR; a complete record in which a serving target never drains is FAILED target_never_draining.
Every follower and probe is recorded (PID, start, end, exit code, stderr); log followers resume a dropped stream
from their last saved line and record each reconnect; a decode follower that ends early (its pod gone), or a
successful stream without its decode line, is an ERROR. drain: exactly one Ready balancer on the node and another elsewhere
before it starts (else INVALID); the node is uncordoned in a finally block and checked (ERROR if it stays
unschedulable). Needs python3 with boto3 on the client.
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
    region = os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION")
    if region:   # AWS CLI v1 reads only AWS_DEFAULT_REGION: pass the region explicitly
        os.environ["AWS_DEFAULT_REGION"] = region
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
    silent = (r.get("m_headers") or r["m_end"]) - r["m_start"]   # monotonic clock
    rec.update({"request": body, "status": r["status"], "error": r.get("error"), "completion_tokens": ct,
                "silent_s": silent, "t_start": iso(r["t_start"]), "t_end": iso(r["t_end"]),
                "body_head": r["text"][:300]})
    if r["status"] == 200 and ct == a.max_tokens and silent > 60:
        return finish(a, "silent", rec, "OK", f"silent {silent:.1f} s, {ct} tokens")
    if r["status"] == 200 and ct == a.max_tokens and silent <= 60:
        return finish(a, "silent", rec, "INVALID", f"only {silent:.1f} s: rerun once with --max-tokens {2 * a.max_tokens}")
    return finish(a, "silent", rec, "FAILED", f"status {r['status']} tokens {ct} silent {silent:.1f} s {r.get('error') or ''}")


# ---- observation tools: child processes, clocks, the decode log
class Proc:
    """A child process (log follower, in-pod probe) whose PID, start, end, exit code and stderr are recorded."""

    def __init__(self, name, args, out_path):
        self.name, self.args, self.out_path, self.err_path = name, args, out_path, out_path + ".stderr"
        self.out, self.err = open(out_path, "w"), open(self.err_path, "w")
        self.t_start = now()
        self.p = subprocess.Popen(args, stdout=self.out, stderr=self.err)
        self.t_exit = self.rc = self.t_stop = None
        threading.Thread(target=self._wait, daemon=True).start()

    def _wait(self):
        self.rc = self.p.wait()
        self.t_exit = now()

    def alive(self):
        return self.t_exit is None

    def stop(self):
        if self.t_stop is None:
            self.t_stop = now()
            self.exited_before_stop = not self.alive()
            if self.alive():
                self.p.terminate()
                try:
                    self.p.wait(10)
                except subprocess.TimeoutExpired:
                    self.p.kill()
                time.sleep(0.2)
            self.out.close()
            self.err.close()

    def record(self):
        err = ""
        try:
            err = open(self.err_path, errors="replace").read()[-2000:]
        except OSError:
            pass
        return {"name": self.name, "pid": self.p.pid, "args": self.args, "t_start": self.t_start, "t_exit": self.t_exit,
                "t_stop": self.t_stop, "exit_code": self.rc, "stderr": err,
                "exited_before_stop": getattr(self, "exited_before_stop", None)}


class Follower:
    """kubectl logs -f of one pod into a file, resumed after a dropped stream: the API server can close a long stream
    (for example with an HTTP/2 GOAWAY). After a drop, a new `kubectl logs -f --since-time=<last saved timestamp>`
    appends to the same file (the overlap line is saved twice; readers drop exact duplicates); every drop is recorded.
    The follower ends on stop(), or when the pod is gone (then alive() turns false: pod_gone records it). Same
    interface as Proc (alive, stop, record, exited_before_stop)."""

    def __init__(self, name, a, pod, container, out_path, since=None):
        self.name, self.a, self.pod, self.container, self.out_path = name, a, pod, container, out_path
        self.err_path = out_path + ".stderr"
        self.since, self.reconnects, self.t_start = since, [], now()
        self.t_exit = self.rc = self.t_stop = None
        self.pod_gone = False
        self.halt = threading.Event()
        self.p = None
        self.pids = []
        open(out_path, "w").close()
        self.th = threading.Thread(target=self._loop, daemon=True)
        self.th.start()

    def _args(self, since):
        return (["kubectl", "-n", self.a.namespace, "logs", "-f", "--timestamps"]
                + (["--since-time", since] if since else []) + [self.pod]
                + (["-c", self.container] if self.container else []))

    def _last_ts(self):
        last = None
        try:
            for line in open(self.out_path, errors="replace"):
                m = re.match(r"^(\d{4}-\d\d-\d\dT[0-9:.]+Z) ", line)
                if m:
                    last = m.group(1)
        except OSError:
            pass
        return last

    def _loop(self):
        since = iso(self.since) if self.since else None
        while not self.halt.is_set():
            t0 = now()
            with open(self.out_path, "a") as out, open(self.err_path, "a") as err:
                self.p = subprocess.Popen(self._args(since), stdout=out, stderr=err)
                self.pids.append(self.p.pid)
                self.rc = self.p.wait()
            if self.halt.is_set():
                break
            gone = sh(["kubectl", "-n", self.a.namespace, "get", "pod", self.pod], check=False, timeout=20).returncode != 0
            self.reconnects.append({"started": t0, "dropped": now(), "rc": self.rc, "since": since, "pod_gone": gone})
            if gone:
                self.pod_gone = True
                break
            since = self._last_ts() or since
            time.sleep(1)
        self.t_exit = now()

    def alive(self):
        return self.t_exit is None

    def stop(self):
        if self.t_stop is None:
            self.t_stop = now()
            self.exited_before_stop = not self.alive()
            self.halt.set()
            if self.p and self.p.poll() is None:
                self.p.terminate()
                try:
                    self.p.wait(10)
                except subprocess.TimeoutExpired:
                    self.p.kill()
            self.th.join(15)

    def record(self):
        err = ""
        try:
            err = open(self.err_path, errors="replace").read()[-2000:]
        except OSError:
            pass
        return {"name": self.name, "pids": self.pids, "pod": self.pod, "t_start": self.t_start, "t_exit": self.t_exit,
                "t_stop": self.t_stop, "exit_code": self.rc, "stderr": err, "reconnects": self.reconnects,
                "pod_gone": self.pod_gone, "exited_before_stop": getattr(self, "exited_before_stop", None)}


def clock_sample(a, pod, container, n=7):
    """Offset of a pod's clock (= its node's clock) against this host. One kubectl exec runs a loop in the pod that
    prints `date +%s.%N` for each line it reads; once it runs, each line sent is bracketed by this host's clock
    (send, receive), so the exec setup is outside the bracket. The sample with the shortest round trip gives
    offset = pod - host midpoint, error bound = half that round trip."""
    samples, err = [], None
    try:
        p = subprocess.Popen(["kubectl", "-n", a.namespace, "exec", "-i", pod, "-c", container, "--", "sh", "-c",
                              "while read x; do date +%s.%N; done"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True, bufsize=1)
        p.stdin.write("warmup\n")
        p.stdin.flush()
        p.stdout.readline()
        for _ in range(n):
            t0, m0 = now(), time.monotonic()
            p.stdin.write("x\n")
            p.stdin.flush()
            line = p.stdout.readline()
            m1 = time.monotonic()
            t1 = t0 + (m1 - m0)
            try:
                tp = float(line.strip())
            except ValueError:
                continue
            samples.append({"t_send": t0, "t_recv": t1, "pod_time": tp, "rtt": m1 - m0,
                            "offset": tp - (t0 + t1) / 2, "error_bound": (m1 - m0) / 2})
            time.sleep(0.1)
        p.stdin.close()
        p.wait(10)
    except Exception as ex:  # no sample: Clocks.check reports it
        err = f"{type(ex).__name__}: {ex}"
    best = min(samples, key=lambda x: x["rtt"]) if samples else None
    return {"pod": pod, "container": container, "samples": samples, "best": best, "error": err}


class Clocks:
    """Clock offsets of the nodes that write evidence timestamps (balancer pods, decode pod), measured at the start and
    the end of a check; node times are converted to this host's clock with the start offset. ERROR when a node has no
    sample, or its uncertainty (error bound plus drift) exceeds MAX seconds (ACCEPTANCE 2027-01-02 04:40Z)."""
    MAX = 0.25

    def __init__(self, a):
        self.a, self.start, self.end = a, {}, {}

    def measure(self, which, pods):   # pods: [(pod, container, node)]
        tab = self.start if which == "start" else self.end
        for pod, container, node in pods:
            if node in tab and tab[node].get("best"):
                continue
            r = clock_sample(self.a, pod, container)
            r["node"] = node
            if r["best"]:
                tab[node] = r

    def offset(self, node):
        return self.start[node]["best"]["offset"]

    def to_host(self, t, node):
        return t - self.offset(node)

    def check(self, nodes):
        problems, summary = [], {}
        for n in nodes:
            st, en = self.start.get(n), self.end.get(n)
            if not st:
                problems.append(f"no clock sample for node {n}")
                continue
            drift = None if not en else en["best"]["offset"] - st["best"]["offset"]
            unc = st["best"]["error_bound"] + (abs(drift) if drift is not None else 0)
            summary[n] = {"offset_start": st["best"]["offset"], "error_bound_start": st["best"]["error_bound"],
                          "offset_end": en["best"]["offset"] if en else None, "drift": drift, "uncertainty": unc}
            if unc > self.MAX:
                problems.append(f"clock of node {n} uncertain by {unc:.3f} s")
        return summary, problems

    def record(self):
        return {"start": self.start, "end": self.end}


def decode_pod_info(a):
    pods = kjson(a, "get", "pods", "-l", a.decode_selector)["items"]
    if len(pods) != 1:
        raise RuntimeError(f"{len(pods)} pods match {a.decode_selector}, expected 1")
    return pods[0]["metadata"]["name"], pods[0]["spec"].get("nodeName")


def decode_pod(a):
    return decode_pod_info(a)[0]


def follow_decode(a, logdir, since):
    """Follows the decode's log (kubectl logs -f, from epoch time `since`) into <logdir>/decode.log for the whole
    check: without -f kubectl reads only the current file, and the kubelet rotates a busy decode log (10 MiB) within
    minutes. Resumed after a dropped stream (Follower)."""
    return Follower("decode-log", a, decode_pod(a), a.decode_container, os.path.join(logdir, "decode.log"), since)


def decode_lines(logdir, pattern):
    """[(node time, match)] of the lines of <logdir>/decode.log that match `pattern`."""
    res, seen = [], set()
    for line in open(os.path.join(logdir, "decode.log"), errors="replace"):
        if line in seen:   # the overlap line of a resumed follower
            continue
        seen.add(line)
        m = re.search(pattern, line)
        if m:
            try:
                res.append((parse_ts(line.split(" ", 1)[0]), m))
            except ValueError:
                pass
    return res


BATCH = r"Decode batch.*?#running-req: (\d+)"
POST = r'INFO:\s+([0-9a-fA-F.:]+):\d+ - "POST /v1/chat/completions'


# ---- disconnect
def cmd_disconnect(a):
    os.makedirs(a.out, exist_ok=True)
    logdir = os.path.join(a.out, "disconnect-logs")
    os.makedirs(logdir, exist_ok=True)
    pod, node = decode_pod_info(a)
    rec = {"url": a.url, "decode_pod": pod, "decode_node": node, "max_tokens": a.max_tokens}
    clocks = Clocks(a)
    clocks.measure("start", [(pod, a.decode_container, node)])
    t_pre = now()
    dec = follow_decode(a, logdir, t_pre - 1)
    try:
        time.sleep(a.idle_wait)

        def busy(lo, hi):   # Decode batch lines with N >= 1 in [lo, hi) of this host's clock
            return [(clocks.to_host(t, node), int(m.group(1))) for t, m in decode_lines(logdir, BATCH)
                    if int(m.group(1)) >= 1 and lo <= clocks.to_host(t, node) < hi]
        t_check = now()
        if busy(t_check - 30, t_check):
            rec["busy_lines_before"] = busy(t_check - 30, t_check)
            return finish(a, "disconnect", rec, "INVALID", "decode was not idle in the 30 s before the check")
        body = long_body(a.max_tokens, True)

        def stop(events):
            n = sum(1 for e in events if isinstance(e["data"], dict) and any(
                (c.get("delta") or {}).get("content") for c in e["data"].get("choices") or []))
            return n >= a.chunks and events[-1]["m"] - events[0]["m"] >= a.min_secs

        r = post_sse(a.url, "/v1/chat/completions", body, timeout=3600, stop=stop)
        rec.update({"request": body, "status": r["status"], "closed_early": r["closed_early"], "error": r.get("error"),
                    "t_start": iso(r["t_start"])})
        if not r["closed_early"]:
            return finish(a, "disconnect", rec, "FAILED", f"the stream did not reach the close point (status {r['status']})")
        t, t0 = r["t_close"], r["t_start"]
        chunks = sum(1 for e in r["events"] if isinstance(e["data"], dict) and any(
            (c.get("delta") or {}).get("content") for c in e["data"].get("choices") or []))
        toks = (chat_usage(r["events"]) or {}).get("completion_tokens")
        m_first = next((e["m"] for e in r["events"]), r["m_start"])
        rec.update({"t_close": iso(t), "content_chunks_before_close": chunks, "tokens_before_close": toks})
        if not toks:
            return finish(a, "disconnect", rec, "ERROR", "no usage.completion_tokens in the stream (stream_options): "
                          "the check could not be evaluated")
        rate = toks / max(r["m_close"] - m_first, 1e-3)
        remaining = (a.max_tokens - toks) / rate
        rec.update({"rate_tokens_per_s": rate, "remaining_s_if_not_released": remaining})
        while time.monotonic() < r["m_close"] + 120 + 2:   # monotonic wait to t + 120 s (plus 2 s for the log)
            time.sleep(0.5)
        after = post_json(a.url, "/v1/chat/completions", short_body(), timeout=300)
        rec["after_request_status"] = after["status"]
        alive = dec.alive()
    finally:
        dec.stop()
    clocks.measure("end", [(pod, a.decode_container, node)])
    csum, cprob = clocks.check([node])
    rec.update({"decode_follower": dec.record(), "clocks": clocks.record(), "clock_summary": csum})
    if not alive or dec.record()["exited_before_stop"]:
        return finish(a, "disconnect", rec, "ERROR", "the decode log follower ended before t + 120 s")
    if cprob:
        return finish(a, "disconnect", rec, "ERROR", "; ".join(cprob))
    pre = busy(t0 - 30, t0)
    during = busy(t0, t + 1e-9)
    late = [x for x in busy(t + 30, t + 120 + 1e-9) if x[0] > t + 30]
    allb = busy(t0 - 30, t + 120 + 1e-9)
    rec.update({"windows_host_clock": {"idle": [iso(t0 - 30), iso(t0)], "during": [iso(t0), iso(t)],
                                       "released": [iso(t + 30), iso(t + 120)]},
                "busy_lines_before": len(pre), "busy_lines_during": len(during), "busy_lines_after_t_plus_30": len(late),
                "last_busy_line_after_close_s": max((x[0] - t for x in allb if x[0] >= t), default=None),
                "decode_busy_lines_host_clock": [(iso(x), n) for x, n in allb][-400:]})
    if pre:
        return finish(a, "disconnect", rec, "INVALID", "decode was not idle in the 30 s before the request")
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
        self.short_threads, self.threads = [], []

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
               "t_end": r["t_end"], "duration_s_monotonic": r["m_end"] - r["m_start"],
               "body_head": (r.get("text") or "")[:300] or None}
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
        self.t_long_start, self.m_long_start = now(), time.monotonic()
        for i in range(self.a.long_streams):
            t = threading.Thread(target=self._long, args=(i,), daemon=True)
            t.start()
            self.threads.append(t)
            if i < self.a.long_streams - 1:
                time.sleep(self.a.long_gap)
        deadline = time.monotonic() + 120
        for e in self.first:
            e.wait(max(deadline - time.monotonic(), 0))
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


MAX_POLL_GAP = 3.0   # seconds between two successful samples (1 s schedule): a larger gap is an incomplete record


class Poller(threading.Thread):
    """Calls fn() on a fixed 1 s schedule (a slow call skips the missed ticks) and saves every sample: start, end, ok or
    error, the full {key: value} state. timeline {key: [[t, value]]} keeps the changes (t = the sample's end)."""

    def __init__(self, name, fn):
        super().__init__(daemon=True)
        self.name, self.fn, self.samples, self.timeline, self.halt = name, fn, [], {}, threading.Event()

    def run(self):
        m0, k = time.monotonic(), 0
        while not self.halt.is_set():
            ts = now()
            try:
                state, err = self.fn(), None
            except Exception as ex:  # a failed sample is recorded; the gap check decides whether it matters
                state, err = None, f"{type(ex).__name__}: {str(ex)[:200]}"
            te = now()
            self.samples.append({"t_start": ts, "t_end": te, "ok": err is None, "state": state, "error": err})
            if err is None:
                for key, v in state.items():
                    tl = self.timeline.setdefault(key, [])
                    if not tl or tl[-1][1] != v:
                        tl.append([te, v])
            k += 1
            while m0 + k < time.monotonic():
                k += 1
            self.halt.wait(max(m0 + k - time.monotonic(), 0))

    def max_gap(self, lo, hi):
        """The largest interval between consecutive successful samples (start times) that overlaps [lo, hi], counting
        the last sample at or before lo and the first at or after hi (infinite when either is missing)."""
        ts = sorted(x["t_start"] for x in self.samples if x["ok"])
        before = [t for t in ts if t <= lo]
        after = [t for t in ts if t >= hi]
        if not before or not after:
            return float("inf")
        pts = [before[-1]] + [t for t in ts if lo < t < hi] + [after[0]]
        return max(b_ - a_ for a_, b_ in zip(pts, pts[1:]))

    def state_at(self, key, t_before):
        """The key's value in the last successful sample that ended before t_before (None if absent)."""
        last = None
        for x in self.samples:
            if x["ok"] and x["t_end"] < t_before:
                last = (x["state"] or {}).get(key)
        return last

    def record(self):
        ok = [x for x in self.samples if x["ok"]]
        ts = [x["t_start"] for x in ok]
        return {"name": self.name, "samples": len(self.samples), "ok": len(ok),
                "errors": [x for x in self.samples if not x["ok"]][-50:],
                "max_gap_s": max((b - a_ for a_, b in zip(ts, ts[1:])), default=None)}


def target_group_arns(a, elb):
    ing = kjson(a, "get", "ingress", a.ingress)
    host = ((ing.get("status") or {}).get("loadBalancer") or {}).get("ingress", [{}])[0].get("hostname")
    lbs = elb.describe_load_balancers()["LoadBalancers"]
    arn = next(x["LoadBalancerArn"] for x in lbs if x["DNSName"].lower() == (host or "").lower())
    return [tg["TargetGroupArn"] for tg in elb.describe_target_groups(LoadBalancerArn=arn)["TargetGroups"]]


def elb_client():
    """One long-lived ELBv2 client (boto3): a call takes tens of milliseconds, so the 1 s schedule holds."""
    import boto3
    from botocore.config import Config
    return boto3.client("elbv2", region_name=os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION"),
                        config=Config(retries={"mode": "standard", "max_attempts": 3}, read_timeout=5, connect_timeout=5))


def target_health_fn(elb, arns):
    def fn():
        out = {}
        for arn in arns:
            for d in elb.describe_target_health(TargetGroupArn=arn)["TargetHealthDescriptions"]:
                out[d["Target"]["Id"]] = (d["TargetHealth"]["State"], d["TargetHealth"].get("Reason"))
        return out
    return fn


def endpointslice_fn(a):
    def fn():
        out = {}
        for es in json.loads(sh(["kubectl", "-n", a.namespace, "get", "endpointslices", "-l",
                                 f"kubernetes.io/service-name={a.balancer_service}", "-o", "json"],
                                timeout=5).stdout)["items"]:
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
    deletionGracePeriodSeconds; follows each pod's log (kubectl logs -f, a recorded Proc) into <logdir> once it runs."""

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
                        self.follow[md["name"]] = Follower(f"log:{md['name']}", self.a, md["name"], "balancer",
                                                           os.path.join(self.logdir, md["name"] + ".log"))
            except Exception as ex:  # a failed poll is recorded and retried
                self.pods.setdefault("_errors", []).append(str(ex)[:200])
            time.sleep(1)

    def stop(self):
        self.halt.set()
        self.join()
        time.sleep(5)
        for p in self.follow.values():
            p.stop()


def start_probe(a, pod, logdir):
    return Proc(f"probe:{pod}", ["kubectl", "-n", a.namespace, "exec", pod, "-c", "balancer", "--", "python3", "-u",
                                 "-c", PROBE % a.balancer_port], os.path.join(logdir, pod + ".probe"))


def probe_times(logdir, pod, t_action, to_host):
    """The pod's SIGTERM anchor: the first 'refused' of its in-pod 1 s TCP probe of its own port, after an 'ok' before
    the action (uvicorn closes its listening socket when it handles SIGTERM, so this is at or after SIGTERM). The
    probe's times are the pod's clock, converted with to_host."""
    rows = []
    try:
        for line in open(os.path.join(logdir, pod + ".probe")):
            f = line.split()
            if len(f) == 2 and re.match(r"^\d+\.\d+$", f[0]):
                rows.append((to_host(float(f[0])), f[1]))
    except OSError:
        pass
    ok_before = any(r == "ok" and t < t_action for t, r in rows)
    refused = next((t for t, r in rows if r == "refused" and t > t_action), None)
    return {"samples": len(rows), "ok_before_action": ok_before, "first_refused": refused,
            "last_ok": max((t for t, r in rows if r == "ok"), default=None),
            "errors": sorted({r for _, r in rows if r.startswith("error")})}


def trace_lines(logdir):
    """{correlation id: [(pod, trace line)]} from the followed balancer logs (the --trace-file lines on stdout)."""
    out = {}
    for fn in os.listdir(logdir):
        if not fn.endswith(".log") or fn == "decode.log":
            continue
        seen = set()
        for line in open(os.path.join(logdir, fn), errors="replace"):
            if line in seen:   # the overlap line of a resumed follower
                continue
            seen.add(line)
            parts = line.split(" ", 1)
            if len(parts) == 2 and parts[1].startswith("{"):
                try:
                    j = json.loads(parts[1])
                except ValueError:
                    continue
                if j.get("session"):
                    out.setdefault(j["session"], []).append((fn[:-4], j))
    return out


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


def match_backend(streams, posts, window=2.0):
    """Global one-to-one matching of long streams to decode access lines: stream k may take line j when the line comes
    from the stream's balancer pod IP and |t_line - t_stream| <= window; among the matchings with the most matched
    streams, the one with the least total difference. Returns (assignment {k: j}, ambiguous): ambiguous when two such
    maximum matchings leave different streams unmatched (the attribution result would depend on the choice)."""
    cand = {k: [(abs(posts[j][0] - st["t"]), j) for j in range(len(posts))
                if posts[j][1] == st["ip"] and abs(posts[j][0] - st["t"]) <= window]
            for k, st in streams.items() if st.get("t") is not None and st.get("ip")}
    best = {"n": -1, "cost": None, "assign": {}, "matched_sets": set()}
    keys = sorted(cand)

    def rec_(i, used, assign, cost):
        if i == len(keys):
            n = len(assign)
            ms = frozenset(assign)
            if n > best["n"]:
                best.update(n=n, cost=cost, assign=dict(assign), matched_sets={ms})
            elif n == best["n"]:
                best["matched_sets"].add(ms)
                if cost < best["cost"]:
                    best.update(cost=cost, assign=dict(assign))
            return
        k = keys[i]
        for d, j in cand[k]:
            if j not in used:
                assign[k] = j
                rec_(i + 1, used | {j}, assign, cost + d)
                del assign[k]
        rec_(i + 1, used, assign, cost)
    rec_(0, frozenset(), {}, 0.0)
    return best["assign"], len(best["matched_sets"]) > 1


def judge_streams(a, s, w, logdir, th, es, targets, t_action, clocks, dec_node, t_obs_end, unc):
    """Attributes each long stream to a balancer pod and checks the span condition (stream ends after the pod's
    SIGTERM anchor and its ALB draining start) for the target pods, with the node clocks converted to this host's
    clock. Returns (record, error or None, condition met, failures)."""
    traces = trace_lines(logdir)
    posts = [(clocks.to_host(t, dec_node), m.group(1)) for t, m in decode_lines(logdir, POST)]
    posts = [x for x in posts if x[0] >= s["t_long_start"] - 5]
    ip = {n: w.pods.get(n, {}).get("ip") for n in w.pods if not n.startswith("_")}
    node = {n: w.pods.get(n, {}).get("node") for n in w.pods if not n.startswith("_")}
    evs = pod_events(a, targets)
    anchors, failures = {}, []
    t_last_stream = max([x["t_end"] for x in s["long"]] + [t_action])
    for n in targets:
        e = w.pods.get(n, {})
        pr = probe_times(logdir, n, t_action, lambda t, nd=node.get(n): clocks.to_host(t, nd))
        # the transition of the pod's IP into draining after the action (an IP can be reused by a later pod while the
        # earlier pod's target still drains, so a draining state already present before the action does not count)
        drain_start, prev = None, th.state_at(ip.get(n), t_action) if ip.get(n) else None
        prev = prev[0] if prev else None
        for t, v in th.timeline.get(ip.get(n), []) if ip.get(n) else []:
            if t < t_action:
                continue
            if v[0] == "draining" and prev != "draining":
                drain_start = t
                break
            prev = v[0]
        baseline = th.state_at(ip.get(n), t_action) if ip.get(n) else None
        dreq = (parse_ts(e["deletion"]) - float(e["deletion_grace_s"])
                if "deletion" in e and e.get("deletion_grace_s") is not None else None)
        kill = [parse_ts(x["time"]) for x in evs[n] if x["reason"] == "Killing" and x["time"]]
        es_tl = es.timeline.get(ip.get(n), [])
        gap_th = th.max_gap(t_action - 2, t_last_stream)   # the key interval: the action to the last stream's end
        gap_es = es.max_gap(t_action - 2, t_last_stream)
        anchors[n] = {"ip_recorded": bool(ip.get(n)), "node": node.get(n), "probe": pr,
                      "sigterm_anchor_first_refused": pr["first_refused"], "target_draining_start": drain_start,
                      "target_baseline_before_action": baseline,
                      "target_health_timeline": th.timeline.get(ip.get(n), []), "endpointslice_timeline": es_tl,
                      "endpointslice_terminating": next((t for t, v in es_tl if v[2] is True and t >= t_action), None),
                      "endpointslice_first_not_ready": next((t for t, v in es_tl if v[0] is False), None),
                      "target_health_max_gap_s": gap_th, "endpointslice_max_gap_s": gap_es,
                      "delete_request": dreq, "deletionTimestamp": e.get("deletion"),
                      "deletionGracePeriodSeconds": e.get("deletion_grace_s"),
                      "killing_event": min(kill) if kill else None,
                      "watch_first_saw_deletion": e.get("deletion_seen"), "action": t_action, "events": evs[n]}
        # conservative side: a stream must end at or after max(SIGTERM anchor, draining start) + the clock uncertainty
        anchors[n]["clock_uncertainty_s"] = u = unc.get(node.get(n), 0.0)
        anchors[n]["gate"] = (None if pr["first_refused"] is None or drain_start is None
                              else max(pr["first_refused"], drain_start) + u)
    info = {}
    for x in s["long"]:
        tr = traces.get(x["id"], [])
        pod, line = (tr[0] if len(tr) == 1 else (None, None))
        t_d = None
        if line and line.get("d_headers_ms") is not None and node.get(pod) in clocks.start:
            t_d = clocks.to_host(line["recv_ns"] / 1e9 + line["d_headers_ms"] / 1e3, node[pod])
        info[x["i"]] = {"t": t_d, "ip": ip.get(pod), "pod": pod, "tr": tr, "line": line}
    assign, ambiguous = match_backend({k: v for k, v in info.items()}, posts)
    streams = []
    for x in s["long"]:
        d = info[x["i"]]
        pod = d["pod"]
        backend = posts[assign[x["i"]]][0] if x["i"] in assign else None
        gate = anchors.get(pod, {}).get("gate") if pod in targets else None
        streams.append({"i": x["i"], "id": x["id"], "trace_lines": len(d["tr"]), "pod": pod,
                        "trace_status": d["line"] and d["line"].get("status"), "trace_decode_headers_host": d["t"],
                        "backend_line_from_pod_ip": backend,
                        "backend_diff_s": None if backend is None else abs(backend - d["t"]),
                        "attributed": bool(pod and backend is not None), "on_target_pod": pod in targets,
                        "first_event_before_action": x["t_first_event"] is not None and x["t_first_event"] < t_action,
                        "ok": x["ok"], "t_end": x["t_end"], "gate": gate,
                        "meets": bool(pod in targets and backend is not None and x["ok"] and x["t_first_event"] is not None
                                      and x["t_first_event"] < t_action and gate is not None and x["t_end"] >= gate)})
    rec = {"anchors": anchors, "streams": streams, "decode_posts_host_clock": [(iso(t), src) for t, src in posts],
           "matching_ambiguous": ambiguous}
    err = None
    served = {st["pod"] for st in streams if st["pod"] in targets}
    if any(st_["trace_lines"] == 0 for st_ in streams):
        err = "a long stream has no balancer trace line (log follow or trace missing)"
    elif ambiguous:
        err = "ambiguous attribution: two best matchings of streams to decode lines differ in the matched streams"
    elif any(st_["ok"] and st_["backend_line_from_pod_ip"] is None for st_ in streams):
        err = "a long stream succeeded but has no decode access line from its balancer pod (decode log incomplete)"
    elif any(not v["ip_recorded"] or not v["probe"]["ok_before_action"] for v in anchors.values()):
        err = "a target pod has no IP or its TCP probe did not run before the action"
    else:
        for n in served:
            v = anchors[n]
            if v["target_health_max_gap_s"] > MAX_POLL_GAP or v["endpointslice_max_gap_s"] > MAX_POLL_GAP:
                err = (f"target health / EndpointSlice record of {n} incomplete (max gap "
                       f"{v['target_health_max_gap_s']:.1f} / {v['endpointslice_max_gap_s']:.1f} s)")
                break
            if v["sigterm_anchor_first_refused"] is None:
                err = f"no SIGTERM anchor (probe refusal) for {n}, which served a stream"
                break
            if v["target_draining_start"] is None:
                complete = (v["target_baseline_before_action"] is not None
                            and v["target_baseline_before_action"][0] != "draining"
                            and (v["endpointslice_terminating"] is not None or v["deletionTimestamp"]))
                if complete:
                    failures.append(f"target_never_draining {n}")
                else:
                    err = f"no ALB draining recorded for {n} and the record is not complete enough to judge"
                    break
    # record only: the earlier rules (original rule: the pod's deletionTimestamp; an earlier draft: its delete request)
    rec["record_original_rule"] = any(x["ok"] and x["t_start"] < t_action and w.pods.get(n, {}).get("deletion")
                                      and x["t_end"] > parse_ts(w.pods[n]["deletion"])
                                      for x in s["long"] for n in targets)
    rec["record_d_rev_67_rule"] = any(st["pod"] in targets and st["ok"] and anchors[st["pod"]]["delete_request"]
                                      and st["t_end"] > anchors[st["pod"]]["delete_request"] for st in streams)
    rec["t_last_stream_end"] = t_last_stream
    return rec, err, any(x["meets"] for x in streams), failures


def ready_balancers(a):
    return {p["metadata"]["name"]: p["spec"].get("nodeName")
            for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
            if not p["metadata"].get("deletionTimestamp") and any(
                c.get("type") == "Ready" and c.get("status") == "True"
                for c in (p.get("status") or {}).get("conditions") or [])}


def run_with_watchers(a, name, targets_fn, action, precheck=None):
    """Common frame of rollout and drain: clocks, watchers, traffic, probes on the target pods, the action, judgement.
    Every child process is stopped in a finally block. precheck(ctx) -> reason makes the run INVALID before traffic."""
    logdir = os.path.join(a.out, f"{name}-logs")
    os.makedirs(logdir, exist_ok=True)
    clocks = Clocks(a)
    dec_pod, dec_node = decode_pod_info(a)
    bal = [(p["metadata"]["name"], "balancer", p["spec"].get("nodeName"))
           for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
           if (p.get("status") or {}).get("phase") == "Running" and not p["metadata"].get("deletionTimestamp")]
    clocks.measure("start", [(dec_pod, a.decode_container, dec_node)] + bal)
    targets, ctx = targets_fn()
    if precheck:
        why = precheck(ctx)
        if why:
            return None, why, None, None, None, None, None
    elb = elb_client()
    w = PodWatch(a, logdir)
    th = Poller("target-health", target_health_fn(elb, target_group_arns(a, elb)))
    es = Poller("endpointslices", endpointslice_fn(a))
    dec, probes, res, tr = None, [], None, None
    try:
        w.start()
        dec = follow_decode(a, logdir, now() - 30)
        th.start()
        es.start()
        time.sleep(3)
        probes = [start_probe(a, n, logdir) for n in targets]
        time.sleep(2)
        tr = Traffic(a, f"{name}-{int(now())}")
        tr.start()
        while time.monotonic() < tr.m_long_start + a.lead:
            time.sleep(0.2)
        t_action = now()
        res = action(ctx)
        tr.stop(a.tail)
        time.sleep(3)
        dec_alive = dec.alive()
    finally:
        th.halt.set()
        es.halt.set()
        if w.is_alive():
            w.stop()
        for p in probes + ([dec] if dec else []):
            p.stop()
        if tr:
            tr.stop_short.set()
    t_obs_end = now()
    bal_end = [(n, "balancer", nd) for n, nd in ready_balancers(a).items()]
    clocks.measure("end", [(dec_pod, a.decode_container, dec_node)] + bal_end)
    s = tr.summary()
    nodes = sorted({dec_node} | {nd for _, _, nd in bal})
    csum, cprob = clocks.check(nodes)
    unc = {n: v["uncertainty"] for n, v in csum.items()}
    rec, err, met, fails = judge_streams(a, s, w, logdir, th, es, targets, t_action, clocks, dec_node, t_obs_end, unc)
    procs = [dec.record()] + [p.record() for p in probes] + [p.record() for p in w.follow.values()]
    if not err and (not dec_alive or dec.record()["exited_before_stop"]):
        err = "the decode log follower ended before the end of the check"
    if not err and cprob:
        err = "; ".join(cprob)
    rec.update({"targets": targets, "t_action": iso(t_action), "pod_watch": w.pods, "traffic": s,
                "target_health": th.timeline, "endpointslices": es.timeline, "clocks": clocks.record(),
                "clock_summary": csum, "processes": procs, "pollers": [th.record(), es.record()],
                "failures_from_record": fails})
    write_json(os.path.join(a.out, f"{name}-samples.json"), {"target_health": th.samples, "endpointslices": es.samples})
    return rec, err, met, s, res, t_action, fails


def cmd_rollout(a):
    def targets():
        before = sorted(p["metadata"]["name"] for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"])
        return before, before

    def action(_):
        sh(["kubectl", "-n", a.namespace, "rollout", "restart", f"deployment/{a.balancer}"])
        st = sh(["kubectl", "-n", a.namespace, "rollout", "status", f"deployment/{a.balancer}", "--timeout=30m"],
                check=False)
        return {"rc": st.returncode, "stdout": st.stdout[-2000:], "t_done": now()}
    rec, err, met, s, res, t_action, fails = run_with_watchers(a, "rollout", targets, action)
    before = set(rec["targets"])
    after = {p["metadata"]["name"] for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
             if not p["metadata"].get("deletionTimestamp")}
    rec.update({"balancer": a.balancer, "pods_before": sorted(before), "pods_after": sorted(after),
                "t_rollout_done": iso(res["t_done"]), "rollout_status": res["stdout"]})
    if err:
        return finish(a, "rollout", rec, "ERROR", err)
    checks = {"rollout_status_ok": res["rc"] == 0, "no_failed_long": not s["long_failed"],
              "no_failed_short": not s["short_failed"], "all_pods_replaced": bool(after) and not (before & after),
              "a_stream_of_an_old_pod_ends_after_its_sigterm_and_draining": met,
              "no_target_never_draining": not fails}
    rec["checks"] = checks
    bad = [k for k, v in checks.items() if not v]
    return finish(a, "rollout", rec, "OK" if not bad else "FAILED", " ".join(bad + fails))


def cmd_drain(a):
    def targets():
        pods = kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]
        node = a.node or (pods[0]["spec"].get("nodeName") if pods else None)
        if not node:
            raise RuntimeError("no balancer pod to find a node from; pass --node")
        return sorted(p["metadata"]["name"] for p in pods if p["spec"].get("nodeName") == node), node

    def precheck(node):   # exactly one Ready balancer on the node, another Ready balancer elsewhere
        rb = ready_balancers(a)
        on = [n for n, nd in rb.items() if nd == node]
        off = [n for n, nd in rb.items() if nd != node]
        if len(on) != 1 or not off:
            return f"placement before the drain: {len(on)} Ready balancer(s) on {node}, {len(off)} elsewhere"
        return None

    state = {"node": None, "uncordon": None}

    def action(node):
        state["node"] = node
        min_ready = [len(ready_balancers(a))]
        stop_poll = threading.Event()

        def poll():
            while not stop_poll.is_set():
                try:
                    min_ready.append(len(ready_balancers(a)))
                except Exception:
                    pass
                time.sleep(1)
        pt = threading.Thread(target=poll, daemon=True)
        pt.start()
        try:
            dr = sh(["kubectl", "drain", node, "--ignore-daemonsets", "--delete-emptydir-data", "--timeout=15m"],
                    check=False)
        finally:
            stop_poll.set()
            pt.join()
        return {"node": node, "dr": dr, "t_done": now(), "min_ready": min_ready}

    def uncordon():
        n = state["node"]
        if not n:
            return None
        un = sh(["kubectl", "uncordon", n], check=False)
        time.sleep(5)
        unsched = json.loads(sh(["kubectl", "get", "node", n, "-o", "json"]).stdout)["spec"].get("unschedulable")
        return {"rc": un.returncode, "stderr": un.stderr[-500:], "unschedulable_after": unsched,
                "ok": un.returncode == 0 and unsched is not True}
    try:
        rec, err, met, s, res, t_action, fails = run_with_watchers(a, "drain", targets, action, precheck)
    finally:
        state["uncordon"] = uncordon()
    if rec is None:
        return finish(a, "drain", {"reason_detail": err}, "INVALID", err)
    placement = {p["metadata"]["name"]: p["spec"].get("nodeName")
                 for p in kjson(a, "get", "pods", "-l", a.balancer_selector)["items"]}
    dr = res["dr"]
    rec.update({"node": res["node"], "balancer_pods_on_node": rec["targets"], "t_drain": iso(t_action),
                "t_drain_done": iso(res["t_done"]), "drain_stdout": dr.stdout[-3000:], "drain_stderr": dr.stderr[-2000:],
                "uncordon": state["uncordon"], "record_min_ready_balancers_during_drain": min(res["min_ready"]),
                "record_placement_after_uncordon": placement})
    if not (state["uncordon"] or {}).get("ok"):
        return finish(a, "drain", rec, "ERROR", "uncordon of the drained node did not succeed")
    if err:
        return finish(a, "drain", rec, "ERROR", err)
    checks = {"drain_exit_0": dr.returncode == 0, "no_failed_long": not s["long_failed"],
              "no_failed_short": not s["short_failed"],
              "a_stream_of_the_drained_pod_ends_after_its_sigterm_and_draining": met,
              "no_target_never_draining": not fails}
    rec["checks"] = checks
    bad = [k for k, v in checks.items() if not v]
    return finish(a, "drain", rec, "OK" if not bad else "FAILED", " ".join(bad + fails))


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
