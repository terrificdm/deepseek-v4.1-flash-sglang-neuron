#!/usr/bin/env python3
"""cluster_checks.py (run by cluster_checks.sh): the cluster and node checks of the deploy/eks validation (item 1).

Read-only queries (aws eks / ec2, kubectl) plus one short-lived `kubectl debug node` pod per trn2 node that reads the
node's devices and disks through chroot /host and is deleted afterwards. Writes <out>/cluster_checks.json and
<out>/raw/*; the last line is CLUSTER_CHECKS_OK or CLUSTER_CHECKS_FAILED <checks>.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from vcommon import write_json  # noqa: E402

RAW = None


def sh(args, check=True, timeout=600):
    p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if check and p.returncode != 0:
        raise RuntimeError(f"{' '.join(args)} -> {p.returncode}: {p.stderr.strip()[:800]}")
    return p.stdout


def jcall(name, args):
    out = sh(args)
    with open(os.path.join(RAW, name + ".json"), "w") as f:
        f.write(out)
    return json.loads(out)


def ver_ge(v, want):
    nums = lambda s: [int(x) for x in re.findall(r"\d+", s.split("-")[0])[:3]]  # noqa: E731
    return nums(v) >= nums(want)


# ---- a small evaluator for the DeviceClass CEL selectors used here: clauses joined by &&, each
#      device.driver == "x" | device.attributes["dom"].name == <string|bool|int> | device.attributes["dom"].name
CLAUSE_DRIVER = re.compile(r"""^device\.driver\s*==\s*["']([^"']+)["']$""")
CLAUSE_ATTR = re.compile(r"""^device\.attributes\[\s*["']([^"']+)["']\s*\]\.(\w+)(?:\s*==\s*(.+))?$""")


def attr_value(dev, driver, dom, name):
    attrs = dev.get("attributes") or (dev.get("basic") or {}).get("attributes") or {}
    v = attrs.get(f"{dom}/{name}")
    if v is None and dom == driver:
        v = attrs.get(name)
    if v is None:
        return None
    for k in ("string", "bool", "int", "version"):
        if k in v:
            return v[k]
    return None


def literal(s):
    s = s.strip()
    if s in ("true", "false"):
        return s == "true"
    if re.fullmatch(r"-?\d+", s):
        return int(s)
    m = re.fullmatch(r"""["'](.*)["']""", s)
    if m:
        return m.group(1)
    raise ValueError(f"unsupported CEL literal {s!r}")


def cel_eval(expr, driver, dev):
    """True/False, or raises ValueError for a construct this evaluator does not support."""
    lits = []

    def hide(m):  # string literals out of the way of the operator checks and the && split
        lits.append(m.group(0))
        return f"__LIT{len(lits) - 1}__"

    e = re.sub(r""""[^"]*"|'[^']*'""", hide, " ".join(expr.split()))
    if "||" in e or "!" in e.replace("!=", "") or "(" in e or "!=" in e:
        raise ValueError(f"unsupported CEL expression {expr!r}")
    unhide = lambda x: re.sub(r"__LIT(\d+)__", lambda m: lits[int(m.group(1))], x)  # noqa: E731
    for clause in [unhide(c.strip()) for c in e.split("&&")]:
        m = CLAUSE_DRIVER.match(clause)
        if m:
            if driver != m.group(1):
                return False
            continue
        m = CLAUSE_ATTR.match(clause)
        if m:
            v = attr_value(dev, driver, m.group(1), m.group(2))
            if m.group(3) is None:
                if v is not True:
                    return False
            elif v != literal(m.group(3)):
                return False
            continue
        raise ValueError(f"unsupported CEL clause {clause!r}")
    return True


def class_selects(dc, driver, dev):
    sels = [s["cel"]["expression"] for s in (dc.get("spec") or {}).get("selectors") or [] if "cel" in s]
    return all(cel_eval(x, driver, dev) for x in sels), sels


def driver_of_class(dc, default):
    for s in (dc.get("spec") or {}).get("selectors") or []:
        m = re.search(r"""device\.driver\s*==\s*["']([^"']+)["']""", (s.get("cel") or {}).get("expression", ""))
        if m:
            return m.group(1)
    return default


def node_debug(node, image, script, ns):
    """Runs `script` on the node (chroot /host) in a kubectl debug pod; returns its output. Deletes the pod."""
    p = subprocess.run(["kubectl", "debug", f"node/{node}", "-n", ns, "--profile=sysadmin", f"--image={image}",
                        "--attach=false", "--", "chroot", "/host", "sh", "-c", script],
                       capture_output=True, text=True, timeout=300)
    out = p.stdout + p.stderr
    m = re.search(r"(node-debugger-[\w.-]+?)(?:\s|$)", out)
    if not m:
        raise RuntimeError(f"kubectl debug did not report a pod name: {out}")
    pod = m.group(1)
    try:
        for _ in range(300):
            ph = sh(["kubectl", "-n", ns, "get", "pod", pod, "-o", "jsonpath={.status.phase}"], check=False)
            if ph in ("Succeeded", "Failed"):
                break
            time.sleep(2)
        return sh(["kubectl", "-n", ns, "logs", pod], check=False)
    finally:
        sh(["kubectl", "-n", ns, "delete", "pod", pod, "--wait=false"], check=False)


NODE_SCRIPT = r"""
echo "NEURON_DEVS $(ls /dev/neuron[0-9]* 2>/dev/null | wc -l)"
echo "EFA_DEVS $(ls /sys/class/infiniband/ 2>/dev/null | wc -l)"
echo "EFA_NAMES $(ls /sys/class/infiniband/ 2>/dev/null | tr '\n' ' ')"
src=$(findmnt -n -o SOURCE -T "%(hostpath)s" 2>/dev/null); echo "HOSTPATH_DEV $(readlink -f "${src%%%%[*}")"
echo "---MDSTAT"; cat /proc/mdstat
echo "---LSBLK"; lsblk -J -b -o NAME,MODEL,SIZE,TYPE,MOUNTPOINT
echo "---FINDMNT_HOSTPATH"; findmnt -J -b -T "%(hostpath)s" -o TARGET,SOURCE,FSTYPE,SIZE 2>&1
echo "---END"
"""


def parse_node(out):
    r = {"raw": out}
    m = re.search(r"NEURON_DEVS (\d+)", out)
    r["neuron_devs"] = int(m.group(1)) if m else None
    m = re.search(r"EFA_DEVS (\d+)", out)
    r["efa_devs"] = int(m.group(1)) if m else None
    sect = lambda a, b: out.split(a, 1)[1].split(b, 1)[0] if a in out and b in out else ""  # noqa: E731
    md = sect("---MDSTAT", "---LSBLK")
    arrays = re.findall(r"^(md\w+)\s*:\s*active\s+(raid\d+)\s+(.*)$", md, re.M)
    r["md_arrays"] = [{"name": n, "level": lv, "members": sorted(re.sub(r"\[\d+\]", "", x) for x in mem.split())}
                      for n, lv, mem in arrays]
    try:
        blk = json.loads(sect("---LSBLK", "---FINDMNT_HOSTPATH"))["blockdevices"]
    except ValueError:
        blk = []
    inst = [b for b in blk if b.get("type") == "disk" and "Instance Storage" in (b.get("model") or "")]
    r["instance_store"] = sorted(b["name"] for b in inst)
    r["instance_store_bytes"] = sum(int(b["size"]) for b in inst)
    mounts = {}

    def walk(b):
        for c in b.get("children") or []:
            if c.get("type", "").startswith("raid") and c.get("mountpoint"):
                mounts[c["name"]] = c["mountpoint"]
            walk(c)

    for b in blk:
        walk(b)
    r["md_mounts"] = mounts
    try:
        fm = json.loads(sect("---FINDMNT_HOSTPATH", "---END"))["filesystems"][0]
    except (ValueError, KeyError, IndexError):
        fm = None
    r["hostpath_mount"] = fm
    m = re.search(r"HOSTPATH_DEV (\S+)", out)
    r["hostpath_dev"] = m.group(1) if m else None
    return r


def main():
    global RAW
    ap = argparse.ArgumentParser()
    ap.add_argument("--cluster", default=os.environ.get("CLUSTER_NAME"))
    ap.add_argument("--trn2-nodegroup", default=os.environ.get("TRN2_NODEGROUP", "trn2-pd"))
    ap.add_argument("--cpu-nodegroup", default=os.environ.get("CPU_NODEGROUP", "cpu-system"))
    ap.add_argument("--capacity-reservation", default=os.environ.get("TRN2_CAPACITY_RESERVATION_ID"))
    ap.add_argument("--az", default=os.environ.get("PD_AZ"))
    ap.add_argument("--namespace", default=os.environ.get("NAMESPACE", "dsv41"))
    ap.add_argument("--hostpath", default=os.environ.get("PD_HOSTPATH", "/mnt/k8s-disks/0/dsv41"),
                    help="the PD pods' hostPath root on the trn2 nodes")
    ap.add_argument("--debug-image", default=os.environ.get("DEBUG_IMAGE",
                                                             "public.ecr.aws/amazonlinux/amazonlinux:2023-minimal"))
    ap.add_argument("--debug-namespace", default="default", help="namespace of the temporary node debug pods")
    ap.add_argument("--trn2-count", type=int, default=2, help="expected trn2 nodes (1 while only one has joined)")
    ap.add_argument("--neuron-class", default="neuron.aws.com")
    ap.add_argument("--efa-class", default="efa.networking.k8s.aws")
    ap.add_argument("--k8s-version", default=os.environ.get("K8S_VERSION", "1.37"))
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    for k in ("cluster", "capacity_reservation", "az"):
        if not getattr(a, k):
            ap.error(f"--{k.replace('_', '-')} is required (or its environment variable)")
    aws = os.environ.get("AWS_CLI", "aws")
    RAW = os.path.join(a.out, "raw")
    os.makedirs(RAW, exist_ok=True)
    C, rec = {}, {}

    cl = jcall("cluster", [aws, "eks", "describe-cluster", "--name", a.cluster, "--output", "json"])["cluster"]
    addons = {}
    for ad in ("vpc-cni", "kube-proxy", "eks-pod-identity-agent", "coredns"):
        try:
            x = jcall(f"addon-{ad}", [aws, "eks", "describe-addon", "--cluster-name", a.cluster, "--addon-name", ad,
                                      "--output", "json"])["addon"]
            addons[ad] = {"status": x["status"], "version": x["addonVersion"]}
        except RuntimeError as e:
            addons[ad] = {"status": None, "error": str(e)[:300]}
    rec["cluster_version"], rec["addons"] = cl["version"], addons
    C["1.h.version"] = cl["version"] == a.k8s_version
    C["1.h.addons_active"] = all(v.get("status") == "ACTIVE" for v in addons.values())
    C["1.h.vpc_cni_ge_1.18.5"] = bool(addons["vpc-cni"].get("version")) and ver_ge(addons["vpc-cni"]["version"], "1.18.5")

    ngs = {}
    for ng in (a.trn2_nodegroup, a.cpu_nodegroup):
        x = jcall(f"nodegroup-{ng}", [aws, "eks", "describe-nodegroup", "--cluster-name", a.cluster,
                                      "--nodegroup-name", ng, "--output", "json"])["nodegroup"]
        ngs[ng] = {"status": x["status"], "capacityType": x.get("capacityType"),
                   "issues": (x.get("health") or {}).get("issues") or []}
    rec["nodegroups"] = ngs
    t_ng, c_ng = ngs[a.trn2_nodegroup], ngs[a.cpu_nodegroup]
    C["1.a.nodegroup"] = t_ng["status"] == "ACTIVE" and t_ng["capacityType"] == "CAPACITY_BLOCK" and not t_ng["issues"]

    nodes = jcall("nodes", ["kubectl", "get", "nodes", "-o", "json"])["items"]
    lab = lambda n, k: n["metadata"]["labels"].get(k)  # noqa: E731
    ready = lambda n: any(c["type"] == "Ready" and c["status"] == "True" for c in n["status"]["conditions"])  # noqa: E731
    trn = [n for n in nodes if lab(n, "eks.amazonaws.com/nodegroup") == a.trn2_nodegroup]
    cpu = [n for n in nodes if lab(n, "eks.amazonaws.com/nodegroup") == a.cpu_nodegroup]
    tnames = {n["metadata"]["name"] for n in trn}
    cnames = {n["metadata"]["name"] for n in cpu}
    iid = {n["metadata"]["name"]: n["spec"]["providerID"].rsplit("/", 1)[-1] for n in trn}
    insts = {}
    if iid:
        for r in jcall("trn2-instances", [aws, "ec2", "describe-instances", "--instance-ids", *iid.values(),
                                          "--output", "json"])["Reservations"]:
            for i in r["Instances"]:
                insts[i["InstanceId"]] = {"cr": i.get("CapacityReservationId"), "lifecycle": i.get("InstanceLifecycle"),
                                          "az": i["Placement"]["AvailabilityZone"], "type": i["InstanceType"]}
    rec["trn2_nodes"] = {n["metadata"]["name"]: {"ready": ready(n), "instance": insts.get(iid[n["metadata"]["name"]]),
                                                 "labels": n["metadata"]["labels"], "taints": n["spec"].get("taints"),
                                                 "allocatable": n["status"].get("allocatable")} for n in trn}
    C["1.a.trn2_nodes"] = len(trn) == a.trn2_count and all(
        ready(n) and lab(n, "node.kubernetes.io/instance-type") == "trn2.48xlarge"
        and lab(n, "topology.kubernetes.io/zone") == a.az and lab(n, "eks.amazonaws.com/capacityType") == "CAPACITY_BLOCK"
        and (insts.get(iid[n["metadata"]["name"]]) or {}).get("cr") == a.capacity_reservation
        and (insts.get(iid[n["metadata"]["name"]]) or {}).get("lifecycle") == "capacity-block" for n in trn)

    pods = jcall("pods", ["kubectl", "get", "pods", "-A", "-o", "json"])["items"]
    owner = lambda p: [o["kind"] for o in p["metadata"].get("ownerReferences") or []]  # noqa: E731
    on_trn = [p for p in pods if p["spec"].get("nodeName") in tnames and "DaemonSet" not in owner(p)
              and p["status"].get("phase") in ("Pending", "Running")]
    pd = [p for p in on_trn if p["metadata"]["namespace"] == a.namespace
          and re.search(r"prefill|decode", p["metadata"]["name"])]
    other = [f"{p['metadata']['namespace']}/{p['metadata']['name']}" for p in on_trn
             if p not in pd and not p["metadata"]["name"].startswith("node-debugger-")]
    sel_ok = all(all(lab(n, k) == v for k, v in (p["spec"].get("nodeSelector") or {}).items())
                 for p in pd for n in trn if n["metadata"]["name"] == p["spec"]["nodeName"])
    taint_ok = all(any(t.get("effect") == "NoSchedule" and not t["key"].startswith("node.kubernetes.io/")
                       for t in n["spec"].get("taints") or []) for n in trn)
    rec["pods_on_trn2"] = {"pd": [p["metadata"]["name"] for p in pd], "other": other}
    C["1.b.labels_taints"] = taint_ok and sel_ok and not other

    def running(pat):
        return [f"{p['metadata']['namespace']}/{p['metadata']['name']}" for p in pods
                if re.search(pat, p["metadata"]["name"]) and p["status"].get("phase") == "Running"]

    dps = {"neuron_device_plugin": running(r"neuron-device-plugin"),
           "efa_device_plugin": running(r"efa-k8s-device-plugin|aws-efa-k8s-device-plugin")}
    rec["device_plugins_running"] = dps
    neuron_ext = {n["metadata"]["name"]: {k: v for k, v in (n["status"].get("allocatable") or {}).items()
                                          if k.startswith("aws.amazon.com/neuron") and str(v) != "0"} for n in trn}

    dcs = {d["metadata"]["name"]: d for d in jcall("deviceclasses", ["kubectl", "get", "deviceclasses", "-o", "json"])["items"]}
    slices = jcall("resourceslices", ["kubectl", "get", "resourceslices", "-o", "json"])["items"]
    ndrv = driver_of_class(dcs.get(a.neuron_class, {}), a.neuron_class)
    rec["neuron_driver"] = ndrv
    per = {}
    unsupported = []
    for n in tnames:
        cnt = {"neuron": 0, "efa": 0, "neuron_types": {}, "efa_devices": []}
        for s in slices:
            sp = s["spec"]
            if sp.get("nodeName") != n:
                continue
            for dev in sp.get("devices") or []:
                if sp["driver"] == ndrv:
                    cnt["neuron"] += 1
                    t = attr_value(dev, ndrv, ndrv, "resourceType")
                    cnt["neuron_types"][str(t)] = cnt["neuron_types"].get(str(t), 0) + 1
                if sp["driver"] == "dra.net" and a.efa_class in dcs:
                    try:
                        ok, sels = class_selects(dcs[a.efa_class], "dra.net", dev)
                    except ValueError as e:
                        unsupported.append(str(e))
                        ok, sels = False, None
                    if ok:
                        cnt["efa"] += 1
                        cnt["efa_devices"].append(dev.get("name"))
        per[n] = cnt
    rec["resourceslices"] = per
    rec["efa_class_selectors"] = [s.get("cel", {}).get("expression") for s in
                                  (dcs.get(a.efa_class, {}).get("spec") or {}).get("selectors") or []]
    rec["cel_unsupported"] = sorted(set(unsupported))

    nodeinfo = {}
    for n in sorted(tnames):
        out = node_debug(n, a.debug_image, NODE_SCRIPT % {"hostpath": a.hostpath}, a.debug_namespace)
        with open(os.path.join(RAW, f"node-{n}.txt"), "w") as f:
            f.write(out)
        nodeinfo[n] = parse_node(out)
    rec["node_inside"] = {k: {x: y for x, y in v.items() if x != "raw"} for k, v in nodeinfo.items()}

    C["1.c.neuron_dra"] = bool(tnames) and a.neuron_class in dcs and all(
        per[n]["neuron"] == 16 and nodeinfo[n]["neuron_devs"] == 16 for n in tnames) \
        and not any(neuron_ext.values()) and not dps["neuron_device_plugin"]
    C["1.d.efa_dra"] = bool(tnames) and a.efa_class in dcs and not unsupported and all(
        per[n]["efa"] == 16 and nodeinfo[n]["efa_devs"] == 16 for n in tnames) and not dps["efa_device_plugin"]

    def raid_ok(info):
        r0 = [x for x in info["md_arrays"] if x["level"] == "raid0"]
        if len(r0) != 1 or not info["instance_store"]:
            return False
        members = {re.sub(r"^(nvme\d+n\d+)p\d+$", r"\1", m) for m in r0[0]["members"]}
        mp = info["md_mounts"].get(r0[0]["name"])
        fm = info["hostpath_mount"] or {}
        size = int(fm.get("size") or 0)
        return (members == set(info["instance_store"]) and len(info["instance_store"]) == 4 and bool(mp)
                and info.get("hostpath_dev") == "/dev/" + r0[0]["name"]
                and size >= 0.95 * info["instance_store_bytes"])

    C["1.e.nvme_raid0"] = bool(tnames) and all(raid_ok(nodeinfo[n]) for n in tnames)
    rec["cpu_nodes"] = {n["metadata"]["name"]: {"ready": ready(n), "type": lab(n, "node.kubernetes.io/instance-type"),
                                                "zone": lab(n, "topology.kubernetes.io/zone")} for n in cpu}
    C["1.f.cpu_nodes"] = c_ng["status"] == "ACTIVE" and len(cpu) == 2 and all(
        ready(n) and lab(n, "node.kubernetes.io/instance-type") == "m7i.xlarge"
        and lab(n, "topology.kubernetes.io/zone") == a.az for n in cpu)

    dep = jcall("coredns", ["kubectl", "-n", "kube-system", "get", "deployment", "coredns", "-o", "json"])
    want = dep["spec"].get("replicas") or 0
    have = (dep.get("status") or {}).get("readyReplicas") or 0
    dns = [p for p in pods if p["metadata"]["namespace"] == "kube-system"
           and (p["metadata"].get("labels") or {}).get("k8s-app") == "kube-dns" and p["status"].get("phase") == "Running"]
    dns_nodes = [p["spec"].get("nodeName") for p in dns]
    rec["coredns"] = {"replicas": want, "ready": have, "nodes": dns_nodes}
    C["1.g.coredns"] = addons["coredns"].get("status") == "ACTIVE" and want >= 2 and have == want and \
        bool(dns_nodes) and all(x in cnames for x in dns_nodes) and len(set(dns_nodes)) == min(want, 2)

    lbc = [p for p in pods if (p["metadata"].get("labels") or {}).get("app.kubernetes.io/name") == "aws-load-balancer-controller"]
    lbc_ok = bool(lbc) and all(p["spec"].get("nodeName") in cnames and any(
        c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions") or []) for p in lbc)
    rec["lbc_pods"] = {p["metadata"]["name"]: p["spec"].get("nodeName") for p in lbc}
    C["1.h.lbc"] = lbc_ok

    rec["checks"] = C
    bad = [k for k, v in C.items() if not v]
    rec["verdict"] = "OK" if not bad else "FAILED"
    write_json(os.path.join(a.out, "cluster_checks.json"), rec)
    for k, v in C.items():
        print(f"{k:28s} {'OK' if v else 'FAILED'}")
    print("CLUSTER_CHECKS_OK" if not bad else "CLUSTER_CHECKS_FAILED " + " ".join(bad))
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
