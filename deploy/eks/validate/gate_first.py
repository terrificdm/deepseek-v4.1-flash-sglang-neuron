#!/usr/bin/env python3
"""gate_first.py: first tokens of the 16 text gate prompts through the balancer, compared with the reference.

  python3 gate_first.py --url <balancer or ALB URL> --ids-dir <dir with <name>.npy> --out <dir> [--tag <run tag>]

Each prompt, in the order of gate_reference.json, is one POST /generate with its token ids, temperature 0 and
max_new_tokens 1, sent after the previous one returned, with a unique x-correlation-id header. The first token is output_ids[0]. The token-id files are
checked against the sha256 values in gate_reference.json before any request (a mismatch ends the run without
requests). Send these as the first client requests after the pair is ready.

Writes <out>/gate_first.json; the last line is GATE_FIRST_OK 16/16 or GATE_FIRST_FAILED <reason>. Stdlib only.
"""
import argparse
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from vcommon import now, post_json, read_npy_int, sha256_file, write_json  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--ids-dir", required=True)
    ap.add_argument("--ref", default=os.path.join(HERE, "gate_reference.json"))
    ap.add_argument("--out", required=True)
    ap.add_argument("--tag", default=str(int(now())))
    ap.add_argument("--timeout", type=int, default=900)
    a = ap.parse_args()
    ref = json.load(open(a.ref))
    order = ref["order"]
    rec = {"url": a.url, "ref_file": os.path.abspath(a.ref), "ref_sha256": sha256_file(a.ref), "tag": a.tag,
           "t_start": now(), "inputs": {}, "prompts": {}}
    bad = []
    for n in order:
        p = os.path.join(a.ids_dir, f"{n}.npy")
        got = sha256_file(p) if os.path.exists(p) else None
        rec["inputs"][n] = {"path": p, "sha256": got, "expected": ref["prompts"][n]["ids_sha256"]}
        if got != ref["prompts"][n]["ids_sha256"]:
            bad.append(n)
    if bad:
        rec["verdict"] = "FAILED"
        rec["reason"] = f"token-id files missing or not matching the frozen sha256: {bad}"
        write_json(os.path.join(a.out, "gate_first.json"), rec)
        print("GATE_FIRST_FAILED inputs", " ".join(bad))
        return 1
    same = 0
    for n in order:
        ids = read_npy_int(os.path.join(a.ids_dir, f"{n}.npy"))
        body = {"input_ids": ids, "sampling_params": {"temperature": 0, "max_new_tokens": 1},
                "rid": f"eks-gate-{n}-{a.tag}"}
        cid = f"eks-gate-{n}-{a.tag}"   # x-correlation-id: the balancer trace's session field (gate_quiet.py)
        r = post_json(a.url, "/generate", body, timeout=a.timeout, headers={"x-correlation-id": cid})
        j = r["json"] if isinstance(r["json"], dict) else {}
        first = (j.get("output_ids") or [None])[0]
        want = ref["prompts"][n]["first_token"]
        ok = r["status"] == 200 and first == want
        same += ok
        rec["prompts"][n] = {"status": r["status"], "first": first, "want": want, "equal": ok, "len": len(ids),
                             "correlation_id": cid, "t_start": r["t_start"], "t_end": r["t_end"], "error": r.get("error"),
                             "body_head": None if r["status"] == 200 else r["text"][:500]}
        print(f"{n:8s} status {r['status']} first {first} want {want} {'OK' if ok else 'DIFF'}", flush=True)
    rec["t_end"] = now()
    rec["equal"] = same
    rec["verdict"] = "OK" if same == len(order) else "FAILED"
    write_json(os.path.join(a.out, "gate_first.json"), rec)
    print(f"GATE_FIRST_{rec['verdict']} {same}/{len(order)}")
    return 0 if rec["verdict"] == "OK" else 1


if __name__ == "__main__":
    sys.exit(main())
