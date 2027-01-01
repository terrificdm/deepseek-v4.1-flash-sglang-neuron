# Measured results

All numbers on this page were measured by us on two trn2.48xlarge (one prefill node, one decode node) in December
2026, except the "published" columns, which are quoted from
[qingzwang/sglang-neuron](https://github.com/qingzwang/sglang-neuron/tree/6b157ecca309b68fd8ff14f02eec9066b4a59a3d/tools/dsv41)
at commit `6b157ec` (sources named under each table).

- [1. Setup](#1-setup)
- [2. AgentX: DeepSeek-V4.1-Flash-1214](#2-agentx-deepseek-v41-flash-1214)
- [3. AgentX: reproduction of the published numbers (original DeepSeek-V4.1-Flash)](#3-agentx-reproduction-of-the-published-numbers-original-deepseek-v41-flash)
- [4. 1214 against the original model](#4-1214-against-the-original-model)
- [5. Accuracy (1214)](#5-accuracy-1214)
- [6. API behaviour checks (1214)](#6-api-behaviour-checks-1214)
- [7. Times](#7-times)
- [8. Files](#8-files)
- [9. Layer 1](#9-layer-1)

## 1. Setup

| Item | Value |
|---|---|
| Instances | 2× trn2.48xlarge in one Capacity Block, one Availability Zone, 16 EFA interfaces each, 4 instance-store NVMe drives as RAID0 on `/mnt/nvme` (6.9 TB) |
| AMI | Deep Learning AMI Neuron (Ubuntu 24.04) SDK 2.34.0 20261203 |
| Neuron | neuronx-cc 2.29.16866.0, NKI 0.8.0, torch-neuronx 2.14.3.1.4, runtime 2.36.8.0, driver 2.32.6.0, EFA installer 1.52.0 |
| Code | qingzwang/sglang-neuron `6b157ec` (branch `dsv41-trn2-pd-decode-v2`), SGLang `43881a7`, deepseek-recipe 0.2.0, NIXL overlay 075b2397 + 9 patches, nki-library 7c9c5314 + patch |
| Serving venv extras | torch 2.14.0+cu130, triton 3.8.0, py-spy 0.4.4 |
| Package hashes (`install_clean.sh`, `LC_ALL=C`) | dsv41cp 9f683e0e, dsv41pf 121597c9, dsv41gk a2599ecc, dsv41serve bff131ff |
| Models | `deepseek-ai/DeepSeek-V4.1-Flash-1214` @ `1589ebaa` (section 2); `deepseek-ai/DeepSeek-V4.1-Flash` @ `314113f8` (section 3) |
| Engine switches | none set (the plugin's defaults, size table `agx`) |
| Benchmark client | AgentX `agentx profile`, InferenceX `8daf7a2`, agentx-harness 1.0.14, pyarrow 26.0.1; dataset `semianalysis_cc_traces_weka_062126` (393 conversations); client on the decode node |
| Benchmark procedure | per point: fresh pair with `AL=3.51` (synthetic acceptance), 3600 s, then InferenceX's aggregation; order c16, c32, c8, c24 |

The AgentX points ran before the launch commands gained the two parser flags (`--tool-call-parser deepseekv41
--reasoning-parser deepseek-v41`). The parsers run in the servers' tokenizer process on the host; in our phase-0
check the flags did not change the prompt token ids or the number of generated tokens of any request (section 6).

`AL=3.51` is the plugin's AgentX benchmark mode: the decode accepts draft tokens with a synthetic golden acceptance
length of 3.51, so the decode can queue launches two deep. The generated text is not the model's output. The AgentX
traces carry token counts, not text, so their requests have no meaningful answer either; this is how the published
numbers were measured as well. Real serving runs with real acceptance (decode at depth 1).

## 2. AgentX: DeepSeek-V4.1-Flash-1214

Each row is one 3600 s point on a freshly started pair. All four points: 0 errors, decode log `decode launches queued
at depth 2`, 0 experts dropped, no prefill restart, no Traceback.

| Concurrency | Output tok/s | TTFT mean / p50 / p90 / p95 (s) | TPOT p50 / p90 (ms) | Interactivity p50 / p90 (tok/s/user) | E2E p50 / p90 (s) | Requests OK | Cache hit rate | Per accelerator total / output (tok/s) |
|---:|---:|---|---|---|---|---:|---:|---|
| 8 | 312.50 | 0.667 / 0.530 / 0.976 / 1.239 | 9.24 / 10.08 | 108.13 / 99.15 | 4.31 / 24.76 | 1048 | 0.970 | 1222.8 / 9.77 |
| 16 | 567.70 | 0.856 / 0.629 / 1.501 / 2.013 | 9.89 / 10.89 | 101.13 / 91.80 | 4.04 / 22.66 | 2160 | 0.968 | 2471.3 / 17.74 |
| 24 | 875.14 | 1.109 / 0.764 / 2.098 / 2.758 | 10.32 / 11.52 | 96.84 / 86.75 | 4.89 / 26.29 | 3210 | 0.972 | 4116.8 / 27.35 |
| 32 | 1063.75 | 2.631 / 1.089 / 7.490 / 11.887 | 10.68 / 11.89 | 93.65 / 84.09 | 7.25 / 28.98 | 3831 | 0.972 | 5233.1 / 33.24 |

- Output throughput is the sum over both nodes; "per accelerator" divides by 32 (16 Trainium2 devices a node).
- Field paths in the InferenceX JSON: `request_metrics.throughput.output.tokens_per_second`,
  `request_metrics.latency.{ttft,tpot,e2el,full_response_intvty}`, `server_metrics.cache.overall_cache_hit_rate`.
- At concurrency 32 the decode's 16 slots are full and requests wait for a slot; that wait sets the TTFT there.
- "Requests OK" counts the requests after the client's warm-up requests.

**Clean-room re-run of c16.** On the same two instances, in new directories (a new `DSV41_ROOT`, new clones, new venvs,
a new download of the weights, new stores, empty compile caches), following this tutorial's README from Step 1 with
the parser flags on: 0 errors, `decode launches queued at depth 2`, 0 experts dropped, no prefill restart, no
Traceback. Against the c16 row above: output throughput 568.51 tok/s (+0.1 %), TTFT mean / p90
0.862 / 1.521 s (+0.7 % / +1.3 %), TPOT p50 9.85 ms (-0.4 %), interactivity p50
101.48 tok/s/user (+0.3 %), 2157 requests OK, cache hit rate 0.968
([agentx/cleanroom_1214_c16.summary.json](agentx/cleanroom_1214_c16.summary.json)).

## 3. AgentX: reproduction of the published numbers (original DeepSeek-V4.1-Flash)

Before switching to 1214 we ran the original `deepseek-ai/DeepSeek-V4.1-Flash` (revision `314113f8`, the revision
the published numbers were measured on) with the same code and procedure, as a check that the deployment matches the
published one. Each cell: published / ours (difference).

| Concurrency | Output tok/s | TTFT mean (s) | TTFT p90 (s) | TPOT p50 (ms) | Interactivity p50 (tok/s/user) | Decode period a call (ms) |
|---:|---|---|---|---|---|---|
| 8 | 312.0 / 312.22 (+0.1 %) | 0.668 / 0.658 (-1.5 %) | 1.021 / 0.970 (-5.0 %) | 9.2 / 9.25 | 108.12 / 108.07 (-0.0 %) | 34.07 / 31.74 |
| 16 | 567.5 / 569.65 (+0.4 %) | 0.859 / 0.839 (-2.3 %) | 1.523 / 1.488 (-2.3 %) | 9.9 / 9.90 | 100.91 / 100.95 (+0.0 %) | 33.35 / 33.51 |
| 24 | 874.6 / 872.60 (-0.2 %) | 1.121 / 1.127 (+0.5 %) | 2.088 / 2.075 (-0.6 %) | 10.4 / 10.38 | 96.16 / 96.25 (+0.1 %) | 35.61 / 35.96 |
| 32 | 1054.9 / 1061.89 (+0.7 %) | 2.687 / 2.542 (-5.4 %) | 7.593 / 7.136 (-6.0 %) | 10.8 / 10.72 | 92.74 / 93.24 (+0.5 %) | 37.58 / 37.82 |

More columns, published / ours:

| Concurrency | TTFT p50 / p95 (s) | TPOT p90 (ms) | Interactivity p90 | E2E p50 / p90 (s) | Per accelerator total / output (tok/s) |
|---:|---|---|---|---|---|
| 8 | 0.520 / 1.289 · 0.524 / 1.218 | 10.1 · 10.05 | 98.90 · 99.45 | 4.31 / 24.47 · 4.31 / 24.71 | 1221 / 9.75 · 1221.7 / 9.76 |
| 16 | 0.635 / 2.047 · 0.616 / 1.973 | 10.9 · 10.94 | 91.28 · 91.23 | 4.01 / 22.63 · 3.99 / 22.67 | 2469 / 17.73 · 2479.0 / 17.80 |
| 24 | 0.782 / 2.758 · 0.773 / 2.810 | 11.7 · 11.67 | 85.50 · 85.59 | 5.01 / 26.61 · 4.96 / 26.15 | 4098 / 27.33 · 4131.3 / 27.27 |
| 32 | 1.150 / 11.819 · 1.043 / 11.453 | 12.2 · 12.09 | 81.73 · 82.71 | 7.50 / 29.55 · 7.21 / 29.05 | 5217 / 32.96 · 5214.2 / 33.18 |

- Published: tools/dsv41/README.md, section "With the size tables fitted on served AgentX traffic
  (`DSV41_MOE_SIZES=agx`, the default)", table with columns `v2sc8` / `v2sc16` / `v2sc24` / `v2sc32`, and
  tools/dsv41/verify/results/sdk234_v2/agentx_agx.txt (same numbers, plus the decode periods), both at commit `6b157ec`.
  The published table gives throughput and TPOT to one decimal; the differences are against those values.
- Our tolerance for this check: throughput, TPOT p50 and interactivity p50 within ±5 %, TTFT mean and p90 within
  ±25 % (TTFT moves between hours of one configuration: the published re-test of a clean clone at c16 gave TTFT mean
  0.824 s and p90 1.435 s against 0.885 s and 1.628 s of the measured hour, same README, section "Re-test from a
  clean clone of this branch"). All 20 checked values are inside.
- Ours: 0 errors on all four points; cache hit rate 0.968-0.972; `decode launches queued at depth 2`; 0 experts
  dropped.
- Our decode period is approximate: from the decode log's rank-0 queue line (every 64 calls), Δtime / Δcalls between
  the 10th and 90th percentile lines, idle gaps included. The published value may be computed differently.

## 4. 1214 against the original model

Same code, compile caches, switches, `AL=3.51`, procedure and order; only the checkpoint and its chat template differ.
Each cell: original / 1214 (difference).

| Concurrency | Output tok/s | TPOT p50 (ms) | Interactivity p50 | TTFT mean (s) | TTFT p90 (s) |
|---:|---|---|---|---|---|
| 8 | 312.22 / 312.50 (+0.1 %) | 9.25 / 9.24 (-0.1 %) | 108.07 / 108.13 (+0.1 %) | 0.658 / 0.667 (+1.4 %) | 0.970 / 0.976 (+0.6 %) |
| 16 | 569.65 / 567.70 (-0.3 %) | 9.90 / 9.89 (-0.1 %) | 100.95 / 101.13 (+0.2 %) | 0.839 / 0.856 (+2.0 %) | 1.488 / 1.501 (+0.9 %) |
| 24 | 872.60 / 875.14 (+0.3 %) | 10.38 / 10.32 (-0.6 %) | 96.25 / 96.84 (+0.6 %) | 1.127 / 1.109 (-1.6 %) | 2.075 / 2.098 (+1.1 %) |
| 32 | 1061.89 / 1063.75 (+0.2 %) | 10.72 / 10.68 (-0.4 %) | 93.24 / 93.65 (+0.4 %) | 2.542 / 2.631 (+3.5 %) | 7.136 / 7.490 (+5.0 %) |

- 1214 is as fast as the original within ±0.6 % on throughput, TPOT and interactivity; the TTFT differences are within
  the hour-to-hour spread quoted above.
- The mean output length per request is the same in both runs (for example c16: 953.9 / 954.0 tokens), so the load
  was the same.
- The routing of 1214 enters the decode's MoE overflow region less often (layer-calls in the region: c16 11.42 % /
  7.67 %, c32 22.90 % / 16.56 %); no expert was dropped in either run. The size table (`agx`) was not refitted for 1214.
- Both checkpoints render prompts identically: SGLang renders DeepSeek-V4.1 prompts with deepseek-recipe, not with the
  checkpoint's Jinja template (the prompt token counts of our smoke requests were identical for both models).

## 5. Accuracy (1214)

Real acceptance, no thinking, greedy (AIME ×8: temperature 0.9, top-p 1.0), 16 concurrent, through the balancer, with
the plugin's `tools/dsv41/evals/evals_pd.sh` and data built by `scripts/build_evaldata.py`. The run was made without
the two parser flags.

| Set | 1214 (ours) | Published, original model with the `agx` tables |
|---|---|---|
| GSM8K (1,319, test split) | 96.89 (1278 / 1319) | 97.12 |
| MMLU-Pro (1,000 questions, seed 0) | 84.40 (844 / 1000) | 85.40 |
| AIME 2025 greedy (30) | 73.33 (22 / 30) | not published for this build |
| AIME 2025 ×8 (240 samples) | 72.08 (173 / 240), one run | 74.03, three ×8 runs pooled (73.33 / 76.67 / 72.08) |

- Published: tools/dsv41/README.md, end of the section "With the size tables fitted on served AgentX traffic", and
  tools/dsv41/verify/results/sdk234_v2/agentx_agx.txt (run `v2sev`). The same README reports, for a fresh clone of the
  branch on two pairs, GSM8K 96.97 / 97.04, MMLU-Pro 84.60 / 84.80 and AIME ×8 pooled 71.25 / 72.36 (section "Re-test
  from a clean clone of this branch").
- GSM8K uses the same questions and is directly comparable. The published MMLU-Pro selection is described only as
  "1000, seed 0"; ours is `random.Random(0).sample(range(12032), 1000)` over the test split, which need not be the
  same questions. AIME varies a lot between runs; compare it as a range.
- The published accuracy is of the original model; 1214 has no published accuracy on this deployment.
- Data md5 (from `scripts/build_evaldata.py`): `gsm8k.json` ff23fa12fcb1e76262f18afe6e2b1744, `mmlupro1000.json`
  b71144f12df01da0987224a839c78ad4, `aime2025.json` 51fa3b95233f0f61ce2143387852f106.

## 6. API behaviour checks (1214)

Measured on the real-acceptance pair, once with the release launch commands and once with the two parser flags added on
both servers (the configuration of this tutorial). Temperature 0.

| Request | Without the parser flags | With `--tool-call-parser deepseekv41 --reasoning-parser deepseek-v41` |
|---|---|---|
| 3 tools, "call them all at once" (non-streamed and streamed) | 200, the model's DSML tool-call block left in `content`, no `tool_calls`, `finish_reason` stop | 200, 3 entries in `message.tool_calls` (get_weather Beijing, get_weather Shanghai, get_local_time Tokyo), arguments valid JSON, `finish_reason` tool_calls; streamed as `tool_calls` deltas with indices 0, 1, 2 |
| next turn with the 3 tool results | — | 200, correct summary of the three results |
| `chat_template_kwargs: {"thinking": true}` | reasoning and `</think>` left in `content` | reasoning in `message.reasoning_content`, answer in `content`; streamed as `reasoning_content` deltas, then `content` |
| no thinking argument | prompt ends with `</think>`: no reasoning | same |
| `chat_template_kwargs: {"enable_thinking": true}` | no effect (same as no argument) | same |
| `reasoning_effort: 0.2` / `0.9` (top-level float) | thinking on, prompt line `Reasoning Effort: 20` / `90` | same |
| `reasoning_effort: "low"` / `"max"` | prompt line `Reasoning Effort: 50` / `100` | same |
| `chat_template_kwargs: {"thinking": true, "reasoning_effort": 90}` | prompt line `Reasoning Effort: 90` | same |
| `reasoning_effort: 30` (top-level integer) | 400 (validation error) | same |
| `tool_choice: "required"` or a named function | 400 | 400 |
| `parallel_tool_calls: false` | not enforced (3 calls) | not enforced |
| assistant message with `"tool_calls": []` in the history | 400 | 400 |
| chat message with an `image_url` part | 400 "Model only supports text input" | (not re-run) |
| `/generate` with `image_data` | 200; the image is ignored: output and prompt token count equal those of the same request without the image | (not re-run) |

- Prompt token ids and generated token counts were identical with and without the parser flags on the five requests
  compared (411 / 435 / 31 / 57 / 411 prompt tokens; 132 / 140 / 37 / 31 / 132 generated tokens).
- On a hard AIME problem (2025 I #13, 3 runs each) the mean output length went from 4,916 tokens at `reasoning_effort`
  0.2 to 8,786 at 0.9, and from 5,615 to 7,822 with `chat_template_kwargs` 20 and 90; all answers were correct.
- Sampling parameters (a later run of the same build with the parser flags): `temperature`, `top_p`, `top_k` up to
  256, `min_p`, `seed` and `stop` are accepted; `presence_penalty`, `frequency_penalty`, `repetition_penalty`,
  `logit_bias`, `n` = 2, `logprobs` with `top_logprobs` 2, `top_k` 300 and `response_format` with a JSON schema return
  400 (each with a message naming the parameter).
- Through the balancer, `/v1/chat/completions`, `/generate` and `/v1/models` answer; `/v1/responses` and
  `/v1/messages` returned 404 on layer 0 (layer 1 adds them, [section 9](#9-layer-1)).

## 7. Times

| Step | Time |
|---|---|
| Model download (510 GB, each node from Hugging Face) | about 2 minutes in our runs |
| Software setup (`setup_node.sh` steps) | 4-6 minutes |
| Decode stores (`build_stores.sh`) | 19-25 minutes, ~1.1 TB |
| Token map | under 1 minute |
| First start, empty compile caches | 26.7 minutes to `FRESH_PD_READY` (prefill: 810 GB weight cache built, programs compiled; decode: kernels compiled) |
| First start of 1214 with the compile caches of the original model | 19.9 minutes (the compiled programs do not depend on the weights; the weight cache is rebuilt) |
| Later starts | 10.3-10.7 minutes |
| Clean-room run of this README: software / stores / first start / later start | 3.7-3.9 / 20.3 / 29.6 / 12.5 minutes (the start times include `start_pd.sh`'s stop and 80 s wait) |
| One AgentX point (3600 s) | about 1.6 hours with start and aggregation |
| Accuracy suite | about 22 minutes |

## 8. Files

`agentx/<model>_c<N>.summary.json`: the numbers of sections 2 and 3 per point (`a_flash` = original model, `b_1214` =
1214, `cleanroom_1214` = the clean-room re-run of section 2), extracted from the InferenceX JSON, aiperf's summary and the decode log. The full aggregated JSONs and logs
stay with us; they contain host-specific details.

## 9. Layer 1

Layer 1 ([patches/layer1](../patches/layer1/README.md)) on the same two nodes and software as sections 1-2, plugin
tree `6b4bf48c` (= `6b157ec` + the six patches). The runs that the items below were judged on used one and the same
tested code, which differs from this tree in comments, docstrings and one test-tool default only. Two numbers come
from runs on earlier code, and the text says so where they appear: the count of non-finite logits covers every device
run, and the image throughput without the pairing was measured on a build without it. Measured 2026-12-30 to
2026-12-31 (UTC) against three sets of acceptance items that we registered before the device runs and judged with a
script; where a set was revised later, the revision was registered again before the measurements it affects:

| Set | Items | Met | Not met |
|---|---:|---:|---:|
| Image input | 47 | 43 | 4 |
| Messages and Responses | 39 | 37 | 2 |
| Changes for every request | 23 | 18 | 5 |

Some items of the last set check this repository's text, the patches against the tested code, and our records of the
runs and backups; two of them (the re-run of the other two sets, and AgentX) follow from items of those sets that were
not met. **Not all items are met.** The items not met are listed at the end of this section.

No threshold or baseline was changed after a measurement. Three things were relaxed after a measurement:

- Two conditions for starting the image set's runs (no non-finite logits in the runs before it; the prefill memory
  of the soak run) no longer held, and the runs went ahead. Neither changed a judgement.
- The tool that compares the published patches with the tested code counted one line as a code change: a trailing
  comment with an internal reference number was removed from a line inside an open `{`, and the tool tokenized that
  line on its own, which fails for such a line. We corrected the tool after seeing this output; with the correction
  the check passed. The correction was reviewed; on the same inputs only that line changed class, and the file's
  syntax tree equals the tested one.

Two rules were relaxed before their first measurement. The console scripts that pip installs into the openai 2.8.0
directory are compared from line 2 on, and line 1 (the interpreter path pip writes) is checked against the expected
value. For single-node runs, whose logs are named after the run, copying the logs back for the count of non-finite
logits may wait until before the next paired run; this changes when the logs are collected, not what is counted.
Both changes were registered again before the measurements they affect.

**Text path**

| Check | Result |
|---|---|
| 16 text prompts on one node, layer 1 against layer 0 (two sequences) | bitwise identical outputs |
| Programs on fresh compile caches | images off: prefill 69, decode 18 NEFFs (layer 0: 69, 18); images on: prefill 115 (the image programs, 9 of them for image pairs), decode 18; a restart compiles nothing |
| Text first token and prompt ids on the pair (14 prompts, tool and thinking requests) | equal to layer 0 |
| Prompt ids, sampling parameters and greedy output over chat, messages and responses | equal on both nodes |
| GSM8K (1,319, no thinking, greedy, real acceptance, images on) | 1279 correct, 96.97 % (layer 0: 96.89) |

**AgentX c16, 3600 s, benchmark mode (`AL=3.51`), text-only traffic**

| Configuration | Output tok/s | TPOT p50 (ms) | Interactivity p50 | TTFT mean (s) | TTFT p90 (s) | Cache hit | Client errors |
|---|---:|---:|---:|---:|---:|---:|---:|
| Layer 0, no parser flags (section 2) | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 | 0.968 | 0 |
| Layer 0, parser flags | 569.27 | 9.82 | 101.81 | 0.883 | 1.566 | 0.968 | 1 |
| Layer 1, images off, the two APIs on (the default after `apply_patches.sh layer1`) | 568.12 | 9.85 | 101.48 | 0.874 | 1.519 | 0.968 | 3 |
| Layer 1, images on, without the openai 2.8.0 directory | 567.72 | 9.82 | 101.77 | 0.886 | 1.563 | 0.968 | 1 |
| Layer 1, images on, the two APIs on | 567.87 | 9.82 | 101.84 | 0.887 | 1.578 | 0.968 | 0 |
| Layer 1, images on, without the openai 2.8.0 directory, plus one image request every 5 s | 567.10 | 9.89 | 101.09 | 0.951 | 1.746 | 0.966 | 1 |

- Against layer 0 with the parser flags (the second row, measured in the same days): images off changes output
  throughput by -0.20 %, TPOT +0.3 %, interactivity -0.3 %, TTFT mean -1.0 %, p90 -3.1 %; images on with the APIs
  -0.25 %, 0 %, +0.02 %, +0.4 %, +0.7 %.
- The client errors are warm-up requests whose only generated token was `</think>`, the first part of a multi-byte
  character or `\n\n`: the answer is empty and the client counts it as an error; see
  [Known limitations](../patches/layer1/README.md#known-limitations).
- In the last row the image client sent 958 requests (319 large, 319 medium, 320 small, all different images), 0
  errors, image TTFT p50 0.511 s.

**Image requests** (one new image + a short question, `stream`, temperature 0, no thinking, through the balancer;
text controls have the same prompt token count)

| | Large 1302×1302 | Medium 1024×768 | Small 544×544 |
|---|---:|---:|---:|
| Image tokens | 994 | 496 | 184 |
| Concurrency 1, 20 pairs: TTFT p50 image / text (s) | 0.503 / 0.303 | 0.428 / 0.292 | 0.384 / 0.283 |
| Concurrency 16, 300 s, 64 output tokens: requests/s image / text | 3.80 / 4.64 | 4.22 / 4.82 | 4.54 / 5.09 |
| same: output tok/s image / text | 243 / 297 | 270 / 308 | 291 / 326 |
| same: TPOT p50 image / text (ms) | 15.1 / 12.4 | 15.1 / 12.2 | 15.6 / 12.3 |
| same: TTFT p90 image / text (s) | 3.27 / 2.80 | 2.95 / 2.71 | 2.65 / 2.53 |

- Image requests are computed two per first-token call, as text requests are. Computed one per call (measured on
  the same requests with a build without the pairing), they reached 0.67 / 0.70 / 0.70 of text and TTFT p90
  +1.40 / +1.16 / +1.12 s.
- Draft acceptance length (the pairing changes only the prefill): 2.53-2.55 with images, 2.94-3.18 for the text
  controls. The draft layers get the same input at image positions as in the official reference and in SGLang on GPUs.
- Same image again: TTFT 0.525 s. An 11th turn with 10 images in the history: 1.11 s.

**Accuracy** (no thinking, greedy, real acceptance; 200 questions each, `random.Random(0).sample`)

| Benchmark | With the images | Same questions without the images |
|---|---:|---:|
| DocVQA (validation), ANLS | 0.964 | 0.037 |
| MMMU-Pro (standard, 10 options), accuracy | 0.585 (0.77 with thinking) | 0.355 |

DeepSeek publishes no DocVQA or MMMU-Pro number for 1214; these subsets check that the image path works, they are not
comparable to a published score.

**Messages and Responses** (images on, the two APIs on, through the balancer)

| Check | Result |
|---|---|
| Existing paths: chat prompt ids, first tokens, the balancer's bytes for chat / `/generate` / `/v1/completions` | unchanged |
| Device programs of three runs with the APIs | prefill 115, decode 34 before and after each run; 0 compiles after ready |
| Messages: text, thinking, tools (parallel, round trip, agent loop), count_tokens, stream events, errors, images | met |
| Responses: text, reasoning, tools, stateless replay, stream events, errors, images | met |
| Image and request rules: refused images and URLs, downloads, the 16 MiB `encrypted_content` limit, no secrets in the logs | met |
| GSM8K (1,319) over chat / messages / responses | 1274 / 1276 / 1277 |
| Concurrency 1, 20 requests each: TTFT median chat / messages / responses (s) | 0.294 / 0.295 / 0.294 |
| same: decode speed median (tok/s) | 64.2 / 64.5 / 64.3 |
| Mixed traffic, the three entries at concurrency 16 for 10 minutes | 983 / 971 / 997 requests, 0 HTTP errors, 0 restarts; strict SDK validation failed on 484 chat and 67 messages answers (see "Not met") |
| Structured output example of the README, over chat | JSON 10/10, tool call 10/10, every case on the first try |

**Changes for every request**

| Check | Result |
|---|---|
| Injected NaN/inf logits, non-streamed and streamed, single and paired | the request fails with 500 (a pair: both), other requests unaffected, no restart, its engine state released, the case saved; a streamed request ends with an error in 0.27-0.42 s, the failure sent to 64 of 64 decode endpoints |
| Two-hour soak, image and text requests | 7,304 s, 14,777 image and 17,173 text requests, 0 non-200 answers, 0 restarts, 0 non-finite logits |
| Non-finite logits without injection, all device runs (including runs on earlier code) | 1 case in 66 runs, in a run on earlier code (see "Not met") |
| Error answers of malformed requests, unit test and through the balancer | no server path, source location, internal address or routing-field value |
| Non-inline images in chat, messages and responses (`file://`, `ftp://`, a path) | refused before the renderer with one message, 400 as before |
| Usual SDK calls (openai SDK 3.76.1, anthropic SDK 2.25.0; 8 uses, streamed and not) | no error, no lost field |
| One-token answers: 4 tokens × thinking on / off × streamed or not | as registered: empty for `</think>`, half a multi-byte character and `\n\n`, the same as SGLang on GPUs |
| The default configuration (images off, the two APIs on): functions and text against layer 0 | met |

**Other measurements**

| Item | Result |
|---|---|
| Prefill device memory per logical core (24 GiB), images on | 23.03-23.27 GiB at ready, up to 23.36 after 300 image requests (layer 0: 21.2-21.4) |
| Decode device memory | unchanged (19.32-19.36 GiB) |
| Start with images on: empty caches / restart | 26.3 / 15.5 minutes to `FRESH_PD_READY` |
| 300 image requests at concurrency 8 (new and repeated images, follow-ups, several images a request) | 0 errors, same first token for every repeat |
| 40 large images × 3 rounds against the encoder cache (eviction) | 0 errors, 478 evictions, 188 re-encodes, same first tokens |

**Not met** (by the registered rules; we publish layer 1 with these stated):

| Set | Item | What was measured | Rule |
|---|---|---|---|
| Image input | Image throughput at concurrency 16 | requests/s 0.82-0.89 of text and TTFT p90 +0.12 to +0.47 s (both within their bounds); TPOT 22-27 % above text | TPOT ≤ text × 1.05 |
| Image input | Mixed traffic | TTFT p90 1.746 s; 1 client error | ≤ 1.10 × the images-on point in the same configuration (the row "Layer 1, images on, without the openai 2.8.0 directory" above, 1.563 s): 1.720 s; 0 errors |
| Image input | AgentX c16 with images on | every metric within its bound; 1 client error, and 1 in the layer-0 point with the parser flags that it is compared with | 0 errors |
| Image input | Prefill device memory | 23.03-23.36 GiB per logical core | ≤ 23.0 GiB (1 GiB headroom) |
| Messages and Responses | Baseline check of the set | fails by its rule: it requires the image set to pass as a whole | — |
| Messages and Responses | Mixed traffic over the three entries | 0 HTTP errors; strict SDK validation (`model_validate`) failed on 484 of 983 chat and 67 of 971 messages answers | 0 protocol errors |
| Changes for every request | No non-finite logits in any device run | 1 case: a text request in a one-hour AgentX run with images off failed alone and the server kept serving; the run was on the code before the failure notice to the decode was added, so this streamed request waited 1,944.6 s for its decode; 8 replays stayed finite | 0 cases |
| Changes for every request | AgentX c16 in the default configuration | every metric within its bound; 3 client errors | 0 errors |
| Changes for every request | AgentX without regression, from the two other sets | the Messages and Responses item met; the image set's item not met (the row "AgentX c16 with images on" above: every metric within its bound, 1 client error in its point and 1 in the layer-0 point it is compared with) | the AgentX items of both sets met |
| Changes for every request | The image set and the Messages and Responses set, re-run in full on the tested code | every run complete, isolated and on the reviewed code; neither set is met as a whole (the rows above) | both sets met as a whole |
| Changes for every request | Content of this repository | the registered scan rule for public IPv4 addresses matches two lines of patch 0002 (new code in `nonfinite.py`, and unchanged context of `prefill_host_cp.py`), in the tree and in the history. Both lines compare with the fake bootstrap address that SGLang gives warm-up requests (the constant `FAKE_BOOTSTRAP_HOST` in `sglang/srt/disaggregation/utils.py`), not an address of ours. Every other content check met | 0 matches |
