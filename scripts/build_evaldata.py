#!/usr/bin/env python3
"""build_evaldata.py <outdir>: the EVALDATA directory of the plugin's tools/dsv41/evals/evals_pd.sh (the fields its
eval_acc.py reads), built from public Hugging Face datasets at pinned commits. Run it with the serving venv's python
($DSV41_ROOT/venv/bin/python: it has pyarrow and huggingface_hub).
gsm8k.json: openai/gsm8k main test, all 1319, {id: index, q: question, a: text after '####' (commas removed)}
mmlupro1000.json: TIGER-Lab/MMLU-Pro test (12032), random.Random(0).sample(range(N), 1000) in sample order,
  {id: question_id, q: question, opts: options, cat: category, a: answer letter}. The original selection is not public
  (evals_pd.sh only says "1000, seed 0"), so the items need not be the original ones.
aime2025.json: MathArena/aime_2025 (AIME 2025 I + II, 30), {id: problem_idx (1-30), q: problem, a: answer as str}"""
import json, random, sys
import pyarrow.parquet as pq
from huggingface_hub import hf_hub_download
O = sys.argv[1]
SHA = {"openai/gsm8k": "740312add88f781978c0658806c59bc2815b9866", "TIGER-Lab/MMLU-Pro": "b189ec765aa7ed75c8acfea42df31fdae71f97be",
       "MathArena/aime_2025": "c94da77eb22bbd6439e62a323bec18493a421302"}
def rows(repo, f):
    return pq.read_table(hf_hub_download(repo, f, repo_type="dataset", revision=SHA[repo])).to_pylist()
g = rows("openai/gsm8k", "main/test-00000-of-00001.parquet")
gs = [{"id": i, "q": r["question"], "a": r["answer"].split("####")[-1].strip().replace(",", "")} for i, r in enumerate(g)]
m = rows("TIGER-Lab/MMLU-Pro", "data/test-00000-of-00001.parquet")
idx = random.Random(0).sample(range(len(m)), 1000)
ms = [{"id": m[i]["question_id"], "q": m[i]["question"], "opts": list(m[i]["options"]), "cat": m[i]["category"], "a": m[i]["answer"]} for i in idx]
a = rows("MathArena/aime_2025", "data/train-00000-of-00001.parquet")
As = [{"id": int(r["problem_idx"]), "q": r["problem"], "a": str(r["answer"])} for r in sorted(a, key=lambda r: int(r["problem_idx"]))]
for n, d in (("gsm8k.json", gs), ("mmlupro1000.json", ms), ("aime2025.json", As)):
    json.dump(d, open(f"{O}/{n}", "w"), ensure_ascii=False)
print("gsm8k", len(gs), "mmlu_pro_total", len(m), "mmlupro", len(ms), "aime", len(As))
print("mmlupro answer letter = options index of answer_index: checked separately")
print("aime sample", As[0]["id"], As[0]["a"], As[-1]["id"], As[-1]["a"], "keys", list(a[0].keys()))
