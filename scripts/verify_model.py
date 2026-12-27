#!/usr/bin/env python3
"""verify_model.py <model dir> [--sha256] [--workers N]: check a downloaded checkpoint against config/model.lock.json
(the Hugging Face file list of the pinned revision). Always: every file present with the listed size, and the git blob
hash of every non-LFS file (config, tokenizer, chat template, inference code). --sha256: also the sha256 of every LFS
file (reads all ~510 GB; a few minutes on the RAID0 with 16 workers). Ends with MODEL_OK or MODEL_FAILED. stdlib only."""
import argparse, hashlib, json, os, sys
from concurrent.futures import ProcessPoolExecutor

LOCK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "config", "model.lock.json")


def blob_sha1(path):
    h = hashlib.sha1()
    h.update(b"blob %d\0" % os.path.getsize(path))
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(16 << 20), b""):
            h.update(chunk)
    return path, h.hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model_dir")
    ap.add_argument("--sha256", action="store_true")
    ap.add_argument("--workers", type=int, default=16)
    a = ap.parse_args()
    lock = json.load(open(LOCK))
    bad = []
    lfs = []
    for f in lock["files"]:
        p = os.path.join(a.model_dir, f["path"])
        if not os.path.isfile(p):
            bad.append(f"missing {f['path']}")
            continue
        if os.path.getsize(p) != f["size"]:
            bad.append(f"size {f['path']}: {os.path.getsize(p)} != {f['size']}")
            continue
        if "git_blob" in f:
            if blob_sha1(p) != f["git_blob"]:
                bad.append(f"content {f['path']}: git blob hash differs")
        else:
            lfs.append((p, f["sha256"]))
    if a.sha256 and not bad:
        want = dict(lfs)
        with ProcessPoolExecutor(a.workers) as ex:
            for p, h in ex.map(sha256, [p for p, _ in lfs]):
                if h != want[p]:
                    bad.append(f"sha256 {os.path.relpath(p, a.model_dir)}")
    total = sum(f["size"] for f in lock["files"])
    print(f"{lock['repo_id']} @ {lock['revision']}: {lock['file_count']} files, {total} bytes; "
          f"sizes + small-file hashes checked{', sha256 of ' + str(len(lfs)) + ' LFS files checked' if a.sha256 else ''}")
    for b in bad[:20]:
        print("  " + b)
    print("MODEL_OK" if not bad else f"MODEL_FAILED ({len(bad)} problems)")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
