#!/usr/bin/env python3
"""baremetal_checks.py: checks of the image smoke test on plain hosts (docker, before moving to EKS; item 2 pre).

On each node, for its server container (prefill or decode) and, on the node that runs it, the balancer container:
  baremetal_checks.py node --role prefill|decode --container NAME [--balancer-container NAME]
                           --image REPO@sha256:DIGEST [--log FILE ...] --out node.json   (as root: it reads
                           /proc/<pid>/environ of the container processes)
    the containers run the image with that digest, host networking, 16 /dev/neuron* devices and the EFA devices
    passed in (or privileged, recorded), SGLANG_DISAGGREGATION_NIXL_BACKEND=LIBFABRIC, images on (DSV41_VL=1 and
    --enable-multimodal); the logs (docker logs plus the --log files) have "Backend LIBFABRIC was instantiated"; the
    VL_TOKCHECK prefill|decode digests found in that log are recorded.
Then, anywhere:
  baremetal_checks.py combine prefill.json decode.json --out DIR
    both nodes passed and the VL_TOKCHECK digests of prefill and decode (from either log) are equal -> BAREMETAL_OK, else BAREMETAL_FAILED <checks>.
Stdlib only; needs docker on the nodes.
"""
import argparse
import json
import os
import re
import subprocess
import sys


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def inspect(name):
    p = sh(["docker", "inspect", name])
    if p.returncode != 0:
        raise RuntimeError(f"docker inspect {name}: {p.stderr.strip()}")
    return json.loads(p.stdout)[0]


def proc_env_cmd(cid):
    """Environment and command lines of the container's processes (sglang servers) via docker top + /proc."""
    top = sh(["docker", "top", cid, "-eo", "pid,args"]).stdout.splitlines()[1:]
    procs = []
    for line in top:
        pid, _, args = line.strip().partition(" ")
        if "sglang" in args or "python" in args:
            env = {}
            try:
                raw = open(f"/proc/{pid}/environ", "rb").read().split(b"\0")
                env = dict(x.decode(errors="replace").split("=", 1) for x in raw if b"=" in x)
            except OSError:
                env = None
            procs.append({"pid": pid, "args": args[:2000], "env_sel": None if env is None else {
                k: env.get(k) for k in ("SGLANG_DISAGGREGATION_NIXL_BACKEND", "DSV41_VL", "SGLANG_WARMUP_TIMEOUT")}})
    return procs


def node(a):
    ci = inspect(a.container)
    img = inspect(ci["Image"])
    repo, digest = a.image.split("@", 1)
    hc = ci["HostConfig"]
    devs = [d.get("PathOnHost") for d in hc.get("Devices") or []]
    env = dict(x.split("=", 1) for x in ci["Config"].get("Env") or [] if "=" in x)
    dl = sh(["docker", "logs", a.container])
    log = dl.stdout + dl.stderr + "".join(open(f, errors="replace").read() for f in a.log or [])
    procs = proc_env_cmd(ci["Id"])
    tok = dict(re.findall(r"VL_TOKCHECK\s+(prefill|decode)\s+(\S+)", log))   # role -> digest (the last line of each)
    rec = {"role": a.role, "container": a.container, "image_id": ci["Image"], "repo_digests": img.get("RepoDigests"),
           "network_mode": hc.get("NetworkMode"), "privileged": hc.get("Privileged"), "cap_add": hc.get("CapAdd"),
           "devices": devs, "env_sel": {k: env.get(k) for k in ("SGLANG_DISAGGREGATION_NIXL_BACKEND", "DSV41_VL")},
           "processes": procs, "libfabric_lines": len(re.findall(r"Backend LIBFABRIC was instantiated", log)),
           "vl_tokcheck": tok}
    neuron = [d for d in devs if re.fullmatch(r"/dev/neuron\d+", d or "")]
    efa = [d for d in devs if (d or "").startswith("/dev/infiniband")]
    env_any = lambda k, v: env.get(k) == v or any((p["env_sel"] or {}).get(k) == v for p in procs)  # noqa: E731
    C = {
        "image_digest": f"{repo}@{digest}" in (img.get("RepoDigests") or []),
        "host_network": hc.get("NetworkMode") == "host",
        "neuron_devices": len(neuron) == 16 or bool(hc.get("Privileged")),
        "efa_devices": bool(efa) or bool(hc.get("Privileged")),
        "nixl_libfabric_env": env_any("SGLANG_DISAGGREGATION_NIXL_BACKEND", "LIBFABRIC"),
        "nixl_libfabric_log": rec["libfabric_lines"] >= 1,
        "vision_on": env_any("DSV41_VL", "1") and any("--enable-multimodal" in p["args"] for p in procs),
    }
    rec["record_neuron_devices"], rec["record_efa_devices"] = len(neuron), len(efa)
    if a.balancer_container:
        bi = inspect(a.balancer_container)
        bimg = inspect(bi["Image"])
        rec["balancer"] = {"container": a.balancer_container, "repo_digests": bimg.get("RepoDigests"),
                           "network_mode": bi["HostConfig"].get("NetworkMode"),
                           "privileged": bi["HostConfig"].get("Privileged")}
        C["balancer_image_digest"] = f"{repo}@{digest}" in (bimg.get("RepoDigests") or [])
    rec["checks"] = C
    with open(a.out, "w") as f:
        json.dump(rec, f, indent=1)
    bad = [k for k, v in C.items() if not v]
    print(f"BAREMETAL_NODE_{'OK' if not bad else 'FAILED'} {a.role} {' '.join(bad)}".rstrip())
    return 0 if not bad else 1


def combine(a):
    p, d = json.load(open(a.files[0])), json.load(open(a.files[1]))
    C = {f"{x['role']}.{k}": v for x in (p, d) for k, v in x["checks"].items()}
    C["roles"] = {p["role"], d["role"]} == {"prefill", "decode"}
    C["same_image"] = p["image_id"] == d["image_id"]
    tok = dict(p["vl_tokcheck"] or {})
    tok.update(d["vl_tokcheck"] or {})   # the start log of either node may print both lines
    rec_tok = tok
    C["vl_tokcheck_equal"] = set(tok) == {"prefill", "decode"} and tok["prefill"] == tok["decode"]
    C["balancer_checked"] = "balancer" in p or "balancer" in d
    rec = {"nodes": [p, d], "vl_tokcheck": rec_tok, "checks": C}
    bad = [k for k, v in C.items() if not v]
    rec["verdict"] = "OK" if not bad else "FAILED"
    os.makedirs(a.out, exist_ok=True)
    with open(os.path.join(a.out, "baremetal_checks.json"), "w") as f:
        json.dump(rec, f, indent=1)
    print("BAREMETAL_OK" if not bad else "BAREMETAL_FAILED " + " ".join(bad))
    return 0 if not bad else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    n = sp.add_parser("node")
    n.add_argument("--role", choices=["prefill", "decode"], required=True)
    n.add_argument("--container", required=True)
    n.add_argument("--balancer-container")
    n.add_argument("--image", required=True)
    n.add_argument("--log", action="append", help="more log files to search (repeatable), besides docker logs")
    n.add_argument("--out", required=True)
    c = sp.add_parser("combine")
    c.add_argument("files", nargs=2)
    c.add_argument("--out", required=True)
    a = ap.parse_args()
    return node(a) if a.cmd == "node" else combine(a)


if __name__ == "__main__":
    sys.exit(main())
