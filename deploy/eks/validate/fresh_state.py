#!/usr/bin/env python3
"""fresh_state.py: before the first start on EKS, shows that the trn2 nodes hold no restored derived caches (item 6.b)
and records whether a compile cache is present (item 6.c).

  fresh_state.py --nodes N1,N2 --empty DIR[,DIR...] [--record DIR[,DIR...]] --out DIR

For each node and each host path: present or not, number of files, bytes (through a short-lived `kubectl debug node`
pod, chroot /host, deleted afterwards). The --empty paths (the derived caches) must be absent or empty on every node;
the --record paths (the compile cache) are recorded only. Ends with FRESH_STATE_OK or FRESH_STATE_FAILED <paths>.
"""
import argparse
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from cluster_checks import node_debug  # noqa: E402
from vcommon import write_json  # noqa: E402

SCRIPT = r"""for d in %s; do
  if [ -e "$d" ]; then echo "PATH $d present $(find "$d" -type f 2>/dev/null | wc -l) $(du -sb "$d" 2>/dev/null | cut -f1)"
  else echo "PATH $d absent 0 0"; fi
done"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--nodes", required=True)
    ap.add_argument("--empty", required=True)
    ap.add_argument("--record", default="")
    ap.add_argument("--debug-image", default=os.environ.get("DEBUG_IMAGE", "public.ecr.aws/amazonlinux/amazonlinux:2023-minimal"))
    ap.add_argument("--debug-namespace", default="default")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    empty = [x for x in a.empty.split(",") if x]
    record = [x for x in a.record.split(",") if x]
    for p in empty + record:
        if not re.fullmatch(r"/[A-Za-z0-9._/-]+", p):
            ap.error(f"unsupported path {p!r}")
    rec, bad = {}, []
    for n in [x for x in a.nodes.split(",") if x]:
        out = node_debug(n, a.debug_image, SCRIPT % " ".join(empty + record), a.debug_namespace)
        rows = {m[0]: {"state": m[1], "files": int(m[2]), "bytes": int(m[3] or 0)}
                for m in re.findall(r"^PATH (\S+) (present|absent) (\d+) (\d*)$", out, re.M)}
        rec[n] = {"paths": rows, "raw": out}
        for p in empty:
            r = rows.get(p)
            if r is None or r["files"] != 0:
                bad.append(f"{n}:{p}")
    res = {"nodes": rec, "must_be_empty": empty, "recorded": record, "not_empty": bad,
           "verdict": "OK" if not bad else "FAILED"}
    write_json(os.path.join(a.out, "fresh_state.json"), res)
    print("FRESH_STATE_OK" if not bad else "FRESH_STATE_FAILED " + " ".join(bad))
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
