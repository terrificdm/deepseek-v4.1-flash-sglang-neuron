# Layer 1: image input (`patches/01-vision`)

[中文版](README.zh-CN.md)

Image input for DeepSeek-V4.1-Flash-1214 on the 1P1D deployment of this tutorial, split the way GPU deployments split
it: the image preprocessing runs on the CPU (SGLang's DeepSeek-V4.1 image processor, PIL backend, in both nodes'
tokenizer processes), and the vision tower (ViT, 32 blocks) and the aligner run on the prefill node's 64
NeuronCores, inside the same engine as the language model. The decode node only handles the prompt ids on the host.

These patches are our work on top of qingzwang/sglang-neuron `6b157ec` (layer 0). They are not part of that
repository.

- [What changes](#what-changes)
- [Apply and enable](#apply-and-enable)
- [Switch off or go back](#switch-off-or-go-back)
- [Request limits](#request-limits)
- [Verification](#verification)
- [Measured impact](#measured-impact)
- [Known limitations](#known-limitations)
- [Notes on the code](#notes-on-the-code)

## What changes

The four patches of [series](series) apply to qingzwang/sglang-neuron `6b157ec` with `git am`. After them the plugin
tree is `5291d48f...` ([layer.env](layer.env)): it is the code we tested, apart
from comments, docstrings and one test-tool default ([Notes on the code](#notes-on-the-code)).

| Patch | Files | What it does |
|---|---|---|
| 0001 `dsv41vl` | `sglang_neuron/models/dsv41/dsv41vl/` (new: `vit.py`, `vlprog.py`, `encache.py`, `plan.py`, `admit.py`, `__init__.py`) | ViT + aligner on the 64 prefill ranks (TP4 × CP16, three compiled buckets of 2048 / 4608 / 9216 patches); a per-rank device encoder cache (18,431 rows; an image seen before is not encoded again); the per-request image plan and its admission rules; the image admission hook in both tokenizers (sizes, pixels, base64, a per-node decode budget); the image ("VL") variants of the encoder and tail programs: image rows of the embedding, `bias_vl` expert routing on image rows, the Engram image mask |
| 0002 `dsv41` | `general_plugin.py`, `dsv41cp/{batch,engine,mlp}.py`, `dsv41pf/layer.py`, `dsv41serve/{launch,model,prefill_host_cp,worker}.py` | With `DSV41_VL=1`: registers the tokenizer hooks, passes each request's images to the prefill engine, adds an image warm-up stage at start, keeps image requests out of the batched first-token pairing, keeps prompt ids as int64 (image positions carry identity values) and maps them to the pad id on the decode host, checks the launch flags |
| 0003 `balancer` | `disaggregation/{balancer,body_limit,vl_fetch}.py` | A request-body limit (default 192 MiB) on the balancer, and on the nodes when `DSV41_VL=1`; with `DSV41_BAL_FETCH_IMAGES=1` the balancer downloads `http(s)` image URLs once and inlines them, so neither node fetches anything |
| 0004 `pd tools` | `tools/dsv41/pd/{fresh_pd,pd_remote}.sh`, `tools/dsv41/vision/{vl_tokcheck,vl_perf,vlcommon}.py`, `tools/dsv41/vision/testdata/perf_seeds.json` | With `DSV41_VL=1`, `fresh_pd.sh` compares the image preprocessing of both nodes' tokenizers before it starts the servers (`vl_tokcheck.py`) and, after the text warm-up, sends one untimed and three timed image requests (`vl_perf.py --startup`); `pd_remote.sh` re-exports the driver's `DSV41_PD_ENV` after the remote login files |

With `DSV41_VL` unset or `0` none of the image modules is imported and the serving path is that of layer 0 (measured
below). Only the balancer's body limit (192 MiB) is always on.

## Apply and enable

After [Step 3](../../README.md#step-3-install-the-software) and [Step 4](../../README.md#step-4-ssh-between-the-nodes-and-pdenv)
(or on an existing layer-0 deployment). **Decode node**: stop the pair if it runs:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/stop_pd.sh
```

**Both nodes**:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && git pull    # this repository with patches/01-vision
bash scripts/apply_patches.sh 01-vision    # APPLY_OK 01-vision (tree 5291d48f...)
bash scripts/set_vision.sh on              # VISION_ON ... (md5 ...): the md5 must be the same on both nodes
```

**Decode node**: start the pair as in Step 6 and wait for `START_OK`:

```bash
nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/start_serve.log
```

- [scripts/apply_patches.sh](../../scripts/apply_patches.sh) checks that the checkout is on layer 0 and unmodified,
  creates the local branch `tutorial/01-vision`, applies the patches with `git am` and checks the resulting tree.
- [scripts/set_vision.sh](../../scripts/set_vision.sh) `on` writes three settings into `pd.env`:
  `DSV41_VL=1`, `DSV41_BAL_FETCH_IMAGES=1` and

  ```bash
  EXTRA='--enable-multimodal --image-processor-backend pil --limit-mm-data-per-request {"image":64} --tool-call-parser deepseekv41 --reasoning-parser deepseek-v41'
  ```

  (the plugin's `serve_pd.sh` splits `EXTRA` on blanks, so the JSON has none).
- The start log shows `VL_TOKCHECK prefill <digest>` and `VL_TOKCHECK decode <digest>` (equal), then
  `VL_STARTUP_TTFT large|medium|small <seconds>` before `FRESH_PD_READY`.
- The first start after the patches compiles programs again (the image programs at least). Measured with images on:
  22.0 minutes to `FRESH_PD_READY` on empty compile caches, 14.0 minutes for a restart from the caches (layer 0:
  10.3-12.5 minutes); the difference is the image warm-up.

**Send an image** (decode node, `U` and `M` as in Step 7). A local file as a data URL:

```bash
IMG=$(base64 -w0 /path/to/picture.jpg)
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 256,
  "messages": [{"role": "user", "content": [
    {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,'$IMG'"}},
    {"type": "text", "text": "What is in this picture? Answer in one sentence."}]}]}'
```

- An `https://` URL in `image_url.url` also works through the balancer (`:8000`): the balancer downloads it.
- Several images in one message, images in earlier turns, thinking (`chat_template_kwargs.thinking`) and tool calls
  work together with images.
- Native `/generate`: `"image_data": ["<data URL or base64>"]` and one `<｜deepseek_image｜>` placeholder per image in
  the prompt text (what the checkpoint's `encoding/encoding.py` renders for an `image_url` part); the image is used (it
  is no longer dropped). A different number of placeholders and images returns 400.
- In Python with the `openai` package, pass the same `content` list.

## Switch off or go back

| Goal | Both nodes | Then |
|---|---|---|
| Text only, layer-1 code | `bash scripts/set_vision.sh off` | restart the pair |
| Back to layer 0 | `bash scripts/set_vision.sh off && bash scripts/apply_patches.sh --revert` | restart the pair (the programs compile again) |
| Check the layer | `bash scripts/apply_patches.sh --status` | |

With images off, the behaviour for image requests is that of layer 0: a chat message with `image_url` returns 400,
and `/generate` ignores `image_data`.

## Request limits

| Limit | Value | Over the limit |
|---|---|---|
| Images per request | 64 (`--limit-mm-data-per-request {"image":64}`) | 400 "65 images in one request; at most 64" |
| One image | 20 MiB of bytes; 89,478,485 pixels (Pillow's default); a side at most 32,768 | 400 |
| All images of a request | 128 MiB (`DSV41_VL_MAX_REQ_IMAGE_BYTES`); 128,000,000 pixels (`DSV41_VL_MAX_REQ_PIXELS`) | 400 |
| Request body | 192 MiB on the balancer and the nodes (`DSV41_BAL_MAX_BODY_BYTES`, `DSV41_VL_MAX_BODY_BYTES`) | 413 |
| Image decoding at the same time | 256,000,000 pixels per node (`DSV41_VL_MAX_INFLIGHT_PIXELS`) | the request waits (no error) |
| Image formats | what Pillow opens (PNG, JPEG, GIF, WebP, BMP, ...) | 400 "image bytes cannot be decoded" |
| Image sources at the nodes | inline only: a `data:image/...;base64,` URL or raw base64 | 400 "only inline images are accepted ..." |
| Image URLs at the balancer | `http`/`https`, ports 80 and 443 (`DSV41_BAL_FETCH_PORTS` adds ports), public addresses only (no loopback, private, link-local or metadata address), at most 3 redirects, 10 s, 20 MiB | 400 "image fetch refused: <reason>" |
| Video, audio, caller-provided `mm_hashes` | not supported | 400 |

## Verification

The patches were tested on two trn2.48xlarge with the same software as layer 0 (SDK 2.34.0, SGLang `43881a7`,
1214 weights), against 47 acceptance items registered before the device runs, judged by a script. Summary
(details: [results/README.md, section 9](../../results/README.md#9-image-input-layer-1)):

- **Text path unchanged**: 16 text prompts bitwise identical to layer 0 on one node; the text programs and their
  number are unchanged (prefill 69, decode 18 NEFFs on fresh caches, as layer 0); text first tokens and prompt ids on
  the pair equal those of layer 0.
- **Vision tower against the reference**: image preprocessing bitwise equal to the official reference
  (`inference/` of the checkpoint) on 30 images; ViT outputs on 12 image shapes within the error of the reference's
  own bf16 path; first token of 14 image prompts equal to the CPU reference model, KL median 1.9e-5.
- **Functions**: several images, an image across chunk and sub-chunk boundaries, two different images with the same
  text (no mixing), prefix-cache hits, cancellation, encoder-cache eviction, images with tool calls and thinking,
  `/generate` with images, the limits above.
- **Accuracy** (200-question subsets, no thinking, greedy): DocVQA ANLS 0.966 (0.037 without the image); MMMU-Pro
  (standard, 10 options) 0.585 (0.355 without the image), 0.78 with thinking; GSM8K 1280/1319 (97.04 %).

## Measured impact

AgentX c16, 3600 s, benchmark mode (as Step 9), text only:

| Configuration | Output tok/s | TPOT p50 (ms) | Interactivity p50 | TTFT mean (s) | TTFT p90 (s) |
|---|---:|---:|---:|---:|---:|
| Layer 0, no parser flags (the table of Step 9) | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 |
| Layer 0 with the parser flags | 568.75 | 9.83 | 101.70 | 0.879 | 1.575 |
| Layer 1, images off (`set_vision.sh off`) | 567.90 | 9.83 | 101.71 | 0.886 | 1.529 |
| Layer 1, images on, text-only traffic | 567.22 | 9.83 | 101.64 | 0.896 | 1.536 |
| Layer 1, images on, plus 1 image request every 5 s (955 image requests) | 567.25 | 9.89 | 101.06 | 0.948 | 1.754 |

Image requests (one cold image + a short question, through the balancer):

| | Large 1302×1302 (994 image tokens) | Medium 1024×768 (496) | Small 544×544 (184) |
|---|---:|---:|---:|
| TTFT p50 at concurrency 1, image / text of the same length (s) | 0.499 / 0.301 | 0.436 / 0.291 | 0.389 / 0.283 |
| Requests/s at concurrency 16, image / text (64 output tokens) | 3.12 / 4.68 (0.67) | 3.38 / 4.82 (0.70) | 3.56 / 5.11 (0.70) |
| TPOT p50 at concurrency 16, image / text (ms) | 14.6 / 12.4 | 14.9 / 12.1 | 15.0 / 12.3 |
| TTFT p90 at concurrency 16, image / text (s) | 4.16 / 2.76 | 3.87 / 2.71 | 3.63 / 2.51 |
| ViT device time of the bucket used (9216 / 4608 / 2048 patches, ms) | 39.4 | 34.5 | 28.2 |

- The same image asked again (encoder-cache hit): TTFT 0.498 s; an 11th turn with 10 images in its history: 1.14 s.
- Prefill device memory: at most 22.67 GiB of 24 GiB per logical core (layer 0: 21.2-21.4); decode unchanged.

## Known limitations

- **Image throughput at high concurrency is about 0.7 of text.** At concurrency 16 with every request carrying an
  image, requests per second are 0.67-0.70 of text requests of the same length, TPOT is 18-23 % higher and
  TTFT p90 1.1-1.4 s higher. Two causes: text requests are computed two at a time in the first-token step and image
  requests one at a time (0.388 s for two text requests against 0.287 s for one image request; the image work
  itself adds only about 0.03-0.04 s), and the speculative acceptance length of image answers is lower (2.53-2.55
  against 2.94-3.18; the draft layers do not see the image, a property of the model).
- **Mixed traffic has a slower tail**: AgentX c16 plus one image request every 5 s measured TTFT p90 1.754 s against
  1.536 s without the image requests (+14 %); throughput and TPOT stayed the same.
- **A one-token answer can come back empty or as "�"** with the reasoning parser and thinking on: if the only
  generated token is `</think>`, the parser removes it and the response has no content; if it is the first part of a
  multi-byte character, the response is "�". It happened to 1-2 warm-up requests of the benchmark client in AgentX
  runs (the client counts them as errors), also with images off, never without the parser flags; it comes from SGLang's
  reasoning parser and detokenizer.
- **One unexplained prefill restart**: once, in a 300 s throughput run, the prefill's first-token sampling met
  NaN/inf logits; the scheduler restarted (about 3 minutes) and 5,079 requests in flight or arriving got HTTP 502.
  It did not happen again in 58,067 later requests with images on (including a 2-hour soak of 29,637 requests and a
  targeted replay of that run; a replay on layer 0 did not reproduce it either). The failing step, sampling the first
  token of a text request, is not changed by the patches; the cause is not known. Clients should retry on 502.
- The prefill restart loop of layer 0 applies; a restart also re-runs the image warm-up.
- `/v1/messages` and `/v1/responses` still return 404 through the balancer.

## Notes on the code

- The published files differ from the tested ones only in that internal paths and internal reference numbers were
  removed from comments and docstrings (and from the `note` field of `perf_seeds.json`), and the default results
  directory of one test tool (`vlcommon.py`) was changed to the current directory. The product code behaves the same
  as the tested version: each Python file has the same syntax tree as the tested file once docstrings are removed (in
  `vlcommon.py` apart from that default), every file has the same number of lines, and the shell scripts differ only
  in comments. Two start-up error messages in `launch.py` still name sections of our design notes (`DESIGN 4.1`,
  `DESIGN 4.5`), which are not part of this repository.
- The ViT residual stream is fp32 (the attention and MLP outputs are added in fp32; the image embedding written to the
  encoder cache is bf16). The official reference keeps the residual in bf16. With fp32 the ViT output is closer to an
  fp32 computation than the reference's own bf16 path (error ratio 0.44-0.76 of the reference's on 12 shapes); with
  bf16 one shape (1024×768) exceeded our bound (1.22 against 1.2).
- `--enable-multimodal` makes SGLang set `TOKENIZERS_PARALLELISM=false` for the tokenizer; the chat encoder of
  DeepSeek-V4.1 then encodes long prompts on one thread (0.585 s instead of 0.083 s for 505k tokens, on both nodes).
  The patch restores the variable to its previous value after the tokenizer is created, which differs from upstream
  SGLang. HF tokenizers turns its parallelism off by itself in forked processes; our stress runs and a 2-hour soak
  showed no problem.
- The helper scripts of patch 0004 carry paths of our test setup (the results directory on a node) that the start-up
  checks do not use.
