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
- [9. Image input (layer 1)](#9-image-input-layer-1)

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
  `/v1/messages` return 404.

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

## 9. Image input (layer 1)

Layer 1 ([patches/01-vision](../patches/01-vision/README.md)) on the same two nodes and software as sections 1-2,
plugin tree `5291d48f` (= `6b157ec` + the four patches), images on unless noted (`set_vision.sh on`). The runs used the
tested code, which differs from this tree only in comments, docstrings and one test-tool default. Measured
2026-12-27 to 2026-12-29 against 47 acceptance items that we registered before the first device run and judged with
a script; the judgement: **41 met, 6 not met** (listed at the end of this section).

**Text path**

| Check | Result |
|---|---|
| 16 text prompts on one node, layer 1 against layer 0 | bitwise identical outputs |
| Text programs on fresh compile caches, images off | prefill 69, decode 18 NEFFs (layer 0: 69, 18); with images on the prefill adds the image programs (106), the decode none; a restart compiles nothing |
| Text first token and prompt ids on the pair (14 prompts, tool and thinking requests) | equal to layer 0 |
| GSM8K (1,319, no thinking, greedy, real acceptance) | 1280 correct, 97.04 % (layer 0: 96.89, runs of one build 96.89-97.27) |

**AgentX c16, 3600 s, benchmark mode (`AL=3.51`), text-only traffic**

| Configuration | Output tok/s | TPOT p50 (ms) | Interactivity p50 | TTFT mean (s) | TTFT p90 (s) | Cache hit | Client errors |
|---|---:|---:|---:|---:|---:|---:|---:|
| Layer 0, no parser flags (section 2) | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 | 0.968 | 0 |
| Layer 0, parser flags | 568.75 | 9.83 | 101.70 | 0.879 | 1.575 | 0.968 | 0 |
| Layer 1, images off | 567.90 | 9.83 | 101.71 | 0.886 | 1.529 | 0.968 | 1 |
| Layer 1, images on | 567.22 | 9.83 | 101.64 | 0.896 | 1.536 | 0.968 | 2 |
| Layer 1, images on, plus one image request every 5 s | 567.25 | 9.89 | 101.06 | 0.948 | 1.754 | 0.966 | 1 |

- Against the first row: images on changes output throughput by -0.08 %, TPOT -0.6 %, interactivity +0.5 %, TTFT
  mean +4.6 %, p90 +2.4 %; against layer 0 with the parser flags (the same launch flags apart from the image ones):
  -0.27 %, 0 %, -0.05 %, +1.8 %, -2.5 %.
- The client errors are warm-up requests whose only generated token was `</think>` (removed by the reasoning parser:
  empty answer) or half of a multi-byte character; see [Known limitations](../patches/01-vision/README.md#known-limitations).
- In the last row the image client sent 955 requests (318 large, 318 medium, 319 small, all different images), 0
  errors, image TTFT p50 0.510 s.

**Image requests** (one cold image + a short question, `stream`, temperature 0, no thinking, through the balancer;
text controls have the same prompt token count)

| | Large 1302×1302 | Medium 1024×768 | Small 544×544 |
|---|---:|---:|---:|
| Image tokens | 994 | 496 | 184 |
| Concurrency 1, 20 pairs: TTFT p50 image / text (s) | 0.499 / 0.301 | 0.436 / 0.291 | 0.389 / 0.283 |
| Concurrency 16, 300 s, 64 output tokens: requests/s image / text | 3.12 / 4.68 | 3.38 / 4.82 | 3.56 / 5.11 |
| same: output tok/s image / text | 200 / 300 | 216 / 308 | 228 / 327 |
| same: TPOT p50 image / text (ms) | 14.6 / 12.4 | 14.9 / 12.1 | 15.0 / 12.3 |
| same: TTFT p90 image / text (s) | 4.16 / 2.76 | 3.87 / 2.71 | 3.63 / 2.51 |
| ViT device time of the bucket (ms) | 39.4 (9216) | 34.5 (4608) | 28.2 (2048) |

- At concurrency 16 the prefill device was busy 90-93 % of the time with image requests; text requests were computed
  two per first-token call (0.388 s a call), image requests one per call (0.287 s). Draft acceptance length: 2.53-2.55
  with images, 2.94-3.18 for the text controls.
- Same image again: TTFT 0.498 s. An 11th turn with 10 images in the history: 1.14 s.
- For comparison, the ViT on the host CPU (the reference code, 16-32 threads) took 4.2-6.0 s for the large size,
  1.1-2.1 s for 1024×768 and 0.30-1.45 s for 544×544.

**Accuracy** (no thinking, greedy, real acceptance; 200 questions each, `random.Random(0).sample`)

| Benchmark | With the images | Same questions without the images |
|---|---:|---:|
| DocVQA (validation), ANLS | 0.966 | 0.037 |
| MMMU-Pro (standard, 10 options), accuracy | 0.585 (0.78 with thinking) | 0.355 |

DeepSeek publishes no DocVQA or MMMU-Pro number for 1214; these subsets check that the image path works, they are not
comparable to a published score.

**Other measurements**

| Item | Result |
|---|---|
| Prefill device memory per logical core (24 GiB) | 22.65 GiB at ready, 22.67 after 300 image requests (layer 0: 21.2-21.4) |
| Decode device memory | unchanged (19.36 GiB) |
| Start with images on: empty caches / restart | 22.0 / 14.0 minutes to `FRESH_PD_READY` |
| 300 image requests at concurrency 8 (new and repeated images, follow-ups, 2-4 images a request) | 0 errors, same first token for every repeat |
| 40 large images × 3 rounds against the encoder cache (eviction) | 0 errors, 476 evictions, 186 re-encodes, same first tokens |
| 2-hour soak, image and text rounds alternating, concurrency 16 | 29,637 requests, all 200 |

**Not met** (by the registered rules; we publish layer 1 with these stated):

| Item | What was measured | Rule |
|---|---|---|
| Image throughput at concurrency 16 | 0.67-0.70 of text; TPOT +18-23 %; TTFT p90 +1.11 to +1.40 s | ≥ 0.80 of text; TPOT ≤ +5 %; TTFT p90 ≤ +0.30 / +0.45 / +0.75 s |
| Mixed traffic | TTFT p90 1.754 s; 1 client error | ≤ 1.10 × the images-on point (1.690 s); 0 errors |
| AgentX c16 with images on | every metric within its bound; 2 client errors | 0 errors |
| No compile and no restart while serving | one run had the prefill restart of [Known limitations](../patches/01-vision/README.md#known-limitations) (5,079 requests HTTP 502) and its programs compiled again after the restart | 0 |
| Run records | the run with the restart has 2 engine starts; backups of our development code were not checked on 2 of the 3 test days | 1 start per run; a checked backup on every test day |
