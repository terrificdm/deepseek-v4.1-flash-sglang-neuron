#!/usr/bin/env python3
"""summarize_agentx.py <agg_<tag>.json> [--conc N]: the main metrics of one AgentX point (InferenceX aggregated JSON,
plus the error count of aiperf's summary and the decode log next to it), compared with our measured 1214 point of the
same concurrency (results/README.md). The tolerance column is the one we used against the published reference:
throughput, TPOT p50 and interactivity p50 within 5 %, TTFT mean and p90 within 25 % (TTFT moves between hours of the
same configuration). stdlib only."""
import argparse, glob, json, os, re

# DeepSeek-V4.1-Flash-1214, our B round (3600 s a point, AL 3.51, fresh pair a point); results/README.md
OURS = {
    8: dict(tput=312.50, tpot_p50=9.24, int_p50=108.13, ttft_mean=0.667, ttft_p90=0.976, ok=1048, cache=0.970),
    16: dict(tput=567.70, tpot_p50=9.89, int_p50=101.13, ttft_mean=0.856, ttft_p90=1.501, ok=2160, cache=0.968),
    24: dict(tput=875.14, tpot_p50=10.32, int_p50=96.84, ttft_mean=1.109, ttft_p90=2.098, ok=3210, cache=0.972),
    32: dict(tput=1063.75, tpot_p50=10.68, int_p50=93.65, ttft_mean=2.631, ttft_p90=7.490, ok=3831, cache=0.972),
}
TOL = dict(tput=5, tpot_p50=5, int_p50=5, ttft_mean=25, ttft_p90=25)
NAMES = dict(tput="output throughput tok/s", tpot_p50="TPOT p50 ms", int_p50="interactivity p50 tok/s/user",
             ttft_mean="TTFT mean s", ttft_p90="TTFT p90 s", ok="successful requests", cache="cache hit rate")

ap = argparse.ArgumentParser()
ap.add_argument("agg")
ap.add_argument("--conc", type=int)
a = ap.parse_args()
j = json.load(open(a.agg))
d = os.path.dirname(os.path.abspath(a.agg))
L, T = j["request_metrics"]["latency"], j["request_metrics"]["throughput"]
m = dict(tput=T["output"]["tokens_per_second"], tpot_p50=1e3 * L["tpot"]["p50"], int_p50=L["full_response_intvty"]["p50"],
         ttft_mean=L["ttft"]["mean"], ttft_p90=L["ttft"]["p90"], ok=j.get("num_requests_successful"),
         cache=j.get("server_metrics", {}).get("cache", {}).get("overall_cache_hit_rate"))
err = None
ap_json = os.path.join(d, "aiperf_artifacts", "profile_export_aiperf.json")
if os.path.exists(ap_json):
    aj = json.load(open(ap_json))
    err = sum(e.get("count", 0) for e in aj.get("error_summary") or [])
depth2 = dropped = None
for f in glob.glob(os.path.join(d, "dec_*.log")):
    txt = open(f, errors="ignore").read()
    depth2 = "decode launches queued at depth 2" in txt
    dr = re.findall(r"dropped totals: (\d+) of (\d+) calls, (\d+) layer-calls, (\d+) experts", txt)
    dropped = int(dr[-1][3]) if dr else None
ref = OURS.get(a.conc)
print(f"AgentX point {os.path.basename(a.agg)}: concurrency {a.conc}, total requests {j.get('num_requests_total')} "
      f"(the first ones are warm-up), errors {err}, decode queued at depth 2: {depth2}, experts dropped: {dropped}, "
      f"VOID: {os.path.exists(os.path.join(d, 'VOID'))}")
print(f"| metric | this run | ours (1214, c{a.conc}) | difference | within |" if ref else "| metric | this run |")
print("|---|---:|---:|---:|---|" if ref else "|---|---:|")
for k, v in m.items():
    if v is None:
        continue
    vs = f"{v:.3f}" if isinstance(v, float) else str(v)
    if ref:
        r = ref[k]
        diff = 100.0 * (v - r) / r
        tol = TOL.get(k)
        within = "-" if tol is None else ("yes" if abs(diff) <= tol else f"NO (±{tol} %)")
        print(f"| {NAMES[k]} | {vs} | {r} | {diff:+.1f} % | {within} |")
    else:
        print(f"| {NAMES[k]} | {vs} |")
ok = err == 0 and not os.path.exists(os.path.join(d, "VOID"))
print("AGENTX_POINT_OK" if ok else "AGENTX_POINT_CHECK (errors or VOID: see the files next to the JSON)")
