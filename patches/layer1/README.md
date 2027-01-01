# Layer 1: images, Messages and Responses (`patches/layer1`)

[中文版](README.zh-CN.md)

Layer 1 adds three things to the 1P1D deployment of this tutorial:

- **Image input** for DeepSeek-V4.1-Flash-1214, optional and off by default, split the way GPU deployments split it:
  the image preprocessing runs on the CPU (SGLang's DeepSeek-V4.1 image processor, PIL backend, in both nodes'
  tokenizer processes), and the vision tower (ViT, 32 blocks) and the aligner run on the prefill node's 64
  NeuronCores, inside the same engine as the language model. Two image requests are computed together in the
  first-token step, as two text requests are. The decode node only handles the prompt ids on the host.
- **Anthropic Messages and OpenAI Responses**: `/v1/messages`, `/v1/messages/count_tokens` and `/v1/responses`
  through the balancer, served by SGLang's own handlers on both nodes.
- **Changes for every request**: a finiteness check before first-token sampling, validation errors without server
  paths or routing fields, and inline-only images in front of the chat renderer when images are on.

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

The six patches of [series](series) apply to qingzwang/sglang-neuron `6b157ec` with `git am`. After them the plugin
tree is `6b4bf48c...` ([layer.env](layer.env)): it is the code we tested, apart from comments, docstrings and one
test-tool default ([Notes on the code](#notes-on-the-code)).

| Patch | Files | What it does |
|---|---|---|
| 0001 `dsv41vl` | `sglang_neuron/models/dsv41/dsv41vl/` (new: `vit.py`, `vlprog.py`, `encache.py`, `plan.py`, `admit.py`, `__init__.py`) | ViT + aligner on the 64 prefill ranks (TP4 × CP16, three compiled buckets of 2048 / 4608 / 9216 patches); a per-rank device encoder cache (18,431 rows; an image seen before is not encoded again); the per-request image plan and its admission rules; the image admission hook in both tokenizers (sizes, pixels, base64, a per-node decode budget) and, in front of the chat renderer, the rule that chat, messages and responses requests carry only data URLs; the image ("VL") variants of the encoder and tail programs (image rows of the embedding, `bias_vl` expert routing on image rows, the Engram image mask), the image warm-up, and the batched first tokens of two image requests |
| 0002 `dsv41` | `dsv41cp/{batch,engine,mlp}.py`, `dsv41pf/layer.py`, `dsv41serve/{prefill_host_cp,nonfinite,launch,model}.py` | With `DSV41_VL=1`: passes each request's images to the prefill engine, adds the image warm-up stage at start, pairs an image request only with another image request in the batched first-token call, routes image rows with `bias_vl`, checks the launch flags. For every request: `nonfinite.py` checks the first-token logits before sampling; a NaN or inf fails that request (both members of a batched call) with a 5xx, prints one `DSV41_NONFINITE_LOGITS` line, saves the case, and tells the decode of a streamed request that its transfer failed |
| 0003 `dsv41serve` | `dsv41serve/worker.py` | With `DSV41_VL=1`: the decode keeps prompt ids as int64 (image positions hold identity values) and maps them to the pad id for its own lookups |
| 0004 `balancer` | `disaggregation/{balancer,body_limit,vl_fetch,protocols}.py` | A request-body limit (default 192 MiB) on the balancer, and on the nodes when `DSV41_VL=1`; with `DSV41_BAL_FETCH_IMAGES=1` the balancer downloads `http(s)` image URLs once and inlines them, so neither node fetches anything; the routes `/v1/messages`, `/v1/messages/count_tokens` and `/v1/responses` with each protocol's stream, error and retry rules; a 400 for an image where SGLang would drop it; error answers without server addresses or source locations |
| 0005 `dsv41api` | `dsv41api/{__init__,responses_guard,error_scrub}.py`, `general_plugin.py` | With `DSV41_API_RESPONSES_GUARD=1`: at most 16 MiB of `reasoning.encrypted_content` decompressed per Responses request. On every DeepSeek-V4.1 launch: request-validation errors without source locations and with the PD routing fields' values replaced by `<redacted>`. `general_plugin.py` registers these hooks and the image hooks; a hook whose pinned SGLang source does not match refuses the launch |
| 0006 `pd tools` | `tools/dsv41/pd/{fresh_pd,pd_remote}.sh`, `tools/dsv41/vision/{vl_tokcheck,vl_perf,vlcommon}.py`, `tools/dsv41/vision/testdata/perf_seeds.json` | With `DSV41_VL=1`, `fresh_pd.sh` compares the image preprocessing of both nodes' tokenizers before it starts the servers (`vl_tokcheck.py`) and, after the text warm-up, sends one untimed and three timed image requests (`vl_perf.py --startup`); `pd_remote.sh` re-exports the driver's `DSV41_PD_ENV` after the remote login files |

With `DSV41_VL` unset or `0` none of the image modules is imported. The first-token check, the error cleanup and the
balancer's body limit (192 MiB) are always on; the two API routes work once `openai` 2.8.0 is on the servers' import
path ([scripts/set_api.sh](../../scripts/set_api.sh)).

## Apply and enable

After [Step 3](../../README.md#step-3-install-the-software) and [Step 4](../../README.md#step-4-ssh-between-the-nodes-and-pdenv)
(or on an existing layer-0 deployment). **Decode node**: stop the pair if it runs:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/stop_pd.sh
```

**Both nodes**:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && git pull    # this repository with patches/layer1
bash scripts/apply_patches.sh layer1   # API_ON ... (md5 ...), then APPLY_OK layer1 (tree 6b4bf48c...)
bash scripts/set_vision.sh on          # only for image input: VISION_ON ... (md5 ...), the same md5 on both nodes
```

**Decode node**: start the pair as in Step 6 and wait for `START_OK`:

```bash
nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/start_serve.log
```

- [scripts/apply_patches.sh](../../scripts/apply_patches.sh) checks that the checkout is on layer 0 and unmodified,
  creates the local branch `tutorial/layer1`, applies the patches with `git am`, checks the resulting tree, then runs
  `scripts/set_api.sh on`. `apply_patches.sh layer1 --code-only` only applies the patches (no root needed), for
  example on a scratch clone named by `DSV41_REPO`.
- [scripts/set_api.sh](../../scripts/set_api.sh) `on` installs `openai==2.8.0` into `$DSV41_ROOT/openai_pkg` (the
  wheel's sha256 is pinned in [config/versions.env](../../config/versions.env); `pip --no-deps --no-index
  --require-hashes` into a staging directory, checked against the wheel's file list, then renamed) and writes two lines
  into `pd.env`: `DSV41_EXTRA_PYTHONPATH=$DSV41_ROOT/openai_pkg` and `DSV41_API_RESPONSES_GUARD=1`. Any failure stops
  before the rename, and `pd.env` stays as it was. SGLang's Responses code needs openai 2.8.0; the serving venv has
  2.6.1 and is not changed.
- [scripts/set_vision.sh](../../scripts/set_vision.sh) `on` writes `DSV41_VL=1`, `DSV41_BAL_FETCH_IMAGES=1`,
  `SGLANG_WARMUP_TIMEOUT=3600` and

  ```bash
  EXTRA='--enable-multimodal --image-processor-backend pil --limit-mm-data-per-request {"image":64} --tool-call-parser deepseekv41 --reasoning-parser deepseek-v41'
  ```

  (the plugin's `serve_pd.sh` splits `EXTRA` on blanks, so the JSON has none).
- With images on, the start log shows `VL_TOKCHECK prefill <digest>` and `VL_TOKCHECK decode <digest>` (equal), then
  `VL_STARTUP_TTFT large|medium|small <seconds>` before `FRESH_PD_READY`; both servers' logs have
  `API_RESPONSES_GUARD on 16777216`.
- The first start with images on compiles the image programs: 26.3 minutes to `FRESH_PD_READY` on empty compile
  caches (up to 36 minutes in other runs), 15.5 minutes for a restart from the caches (layer 0: 10.3-12.5 minutes).
  SGLang's default warm-up limit of 1800 s would stop the prefill during such a start; `SGLANG_WARMUP_TIMEOUT=3600`
  raises it. With images off the start compiles the same programs as layer 0.
- The prefill saves each request whose first-token logits are not finite under `DSV41_PF_NONFINITE_DIR` (default
  `$PF_ROOT/nonfinite`, that is `/mnt/nvme/dsv41/prefill/nonfinite`): `ids.npy` (prompt token ids), `logits.npy`,
  `images.json` (image identities and spans, no pixels), `meta.json`, at most 32 cases a process. The files can be
  deleted at any time; `DSV41_PF_NONFINITE_DIR=off` keeps only the log line.

Requests: [README, Layer 1](../../README.md#layer-1-images-messages-and-responses) (images, `/v1/messages`,
`/v1/responses`, structured output on the client side).

## Switch off or go back

| Goal | Both nodes | Then |
|---|---|---|
| Text only, layer-1 code | `bash scripts/set_vision.sh off` | restart the pair |
| Layer-1 code without `/v1/responses` | `bash scripts/set_api.sh off` (removes the two lines; `openai_pkg` moves to `openai_pkg.off`) | restart the pair |
| Back to layer 0 | `bash scripts/set_vision.sh off && bash scripts/apply_patches.sh --revert` (`--revert` runs `set_api.sh off` first) | restart the pair (the programs compile again) |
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
| Image sources at the nodes | inline only: a `data:image/...;base64,` URL (chat, messages, responses) or raw base64 (`/generate`) | 400 "only inline images are accepted ..." |
| Image URLs at the balancer | `http`/`https`, ports 80 and 443 (`DSV41_BAL_FETCH_PORTS` adds ports), public addresses only (no loopback, private, link-local or metadata address), at most 3 redirects, 10 s, 20 MiB | 400 "image fetch refused: <reason>" |
| Images SGLang would drop (Messages: `system`, an assistant's `tool_result`, nested deeper, a `file` source; Responses: `system` / `developer` messages, tool outputs, a `file_id` only) | refused | 400 "image not deliverable: <where>" |
| Decompressed `reasoning.encrypted_content` per Responses request | 16 MiB (`DSV41_API_RESPONSES_GUARD=1`) | 400 "reasoning.encrypted_content decodes to more than 16777216 bytes in one request" |
| Video, audio | outside the model: the model itself takes only text and image input (the 1214 model card's task type is image-text-to-text; its configuration and chat template have only an image placeholder) | 400 |
| Caller-provided `mm_hashes` | not supported | 400 |

## Verification

The patches were tested on two trn2.48xlarge with the same software as layer 0 (Neuron SDK 2.34.0, SGLang `43881a7`,
1214 weights). The runs the items were judged on used one and the same tested code; two numbers come from runs on
earlier code and are marked as such ([results/README.md, section 9](../../results/README.md#9-layer-1)). Three sets
of acceptance items were registered before the device runs (a revision was registered again before the measurements
it affects) and judged by a script: image input (47 items), the two APIs (39 items) and the changes for every
request (23 items). Not all of them were met; the items not met, and what was relaxed after a measurement, are
listed in [results/README.md, section 9](../../results/README.md#9-layer-1). Summary:

- **Text path unchanged**: 16 text prompts bitwise identical to layer 0 on one node, twice; with images off the
  prefill and decode compile the same programs as layer 0 (69 and 18 on empty caches); text first tokens and prompt
  ids on the pair equal those of layer 0.
- **Image pairs against single image requests**: the batched image programs give the same values as the batched
  text programs on rows that no image touches (3 encoder programs × 3 buckets, no difference); the first-token
  logits of a pair match those of the same two requests computed one at a time (cosine ≥ 0.99999999999996); the two
  members of a pair never see each other's images; under load 93-98 % of the image requests ran paired.
- **Vision tower against the reference**: image preprocessing equal to the official reference (`inference/` of the
  checkpoint); ViT outputs within the error of the reference's own bf16 path; first tokens of image prompts equal to
  the CPU reference model.
- **Functions**: several images, an image across chunk boundaries, two different images with the same text (no
  mixing), prefix-cache hits, cancellation, encoder-cache eviction (478 evictions, 188 re-encodes, same first
  tokens), images with tool calls and thinking, `/generate` with images, the limits above.
- **Messages and Responses**: text, thinking, parallel tool calls and their round trip, an agent loop, count_tokens,
  streaming event order, error formats, refused images and URLs, the 16 MiB limit (unit test at the limit and one
  byte over it, and 1 GiB requests through the balancer and to each node directly), stateless multi-turn replay,
  the three entries at concurrency 16 for 10 minutes (983 / 971 / 997 requests, no HTTP error, no restart).
- **First-token check**: requests with injected NaN/inf logits fail with 500 (a pair: both members), other requests
  and the next ones are not affected, the server does not restart, the request's engine state is released and the
  case is saved; streamed requests end with an error within 0.27-0.42 s, the failure sent to all 64 decode
  endpoints. A two-hour soak with image and text requests (14,777 and 17,173) had no non-200 answer, no restart and
  no non-finite logits.
- **Error answers**: no server path, source location, internal address or routing-field value in the error answers
  of malformed requests, in a unit test of the cleanup and through the balancer.
- **Accuracy** (200-question subsets, no thinking, greedy): DocVQA ANLS 0.964 (0.037 without the image); MMMU-Pro
  (standard, 10 options) 0.585 (0.355 without the image), 0.77 with thinking; GSM8K 1279/1319 with images on, and
  1274 / 1276 / 1277 over chat / messages / responses.

## Measured impact

AgentX c16, 3600 s, benchmark mode (as Step 9), text only:

| Configuration | Output tok/s | TPOT p50 (ms) | Interactivity p50 | TTFT mean (s) | TTFT p90 (s) |
|---|---:|---:|---:|---:|---:|
| Layer 0, no parser flags (the table of Step 9) | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 |
| Layer 0 with the parser flags | 569.27 | 9.82 | 101.81 | 0.883 | 1.566 |
| Layer 1, images off | 568.12 | 9.85 | 101.48 | 0.874 | 1.519 |
| Layer 1, images on | 567.87 | 9.82 | 101.84 | 0.887 | 1.578 |
| Layer 1, images on, without the openai 2.8.0 directory | 567.72 | 9.82 | 101.77 | 0.886 | 1.563 |
| Layer 1, images on, without the openai 2.8.0 directory, plus 1 image request every 5 s (958 image requests) | 567.10 | 9.89 | 101.09 | 0.951 | 1.746 |

Image requests (one new image + a short question, through the balancer):

| | Large 1302×1302 (994 image tokens) | Medium 1024×768 (496) | Small 544×544 (184) |
|---|---:|---:|---:|
| TTFT p50 at concurrency 1, image / text of the same length (s) | 0.503 / 0.303 | 0.428 / 0.292 | 0.384 / 0.283 |
| Requests/s at concurrency 16, image / text (64 output tokens) | 3.80 / 4.64 (0.82) | 4.22 / 4.82 (0.88) | 4.54 / 5.09 (0.89) |
| TPOT p50 at concurrency 16, image / text (ms) | 15.1 / 12.4 | 15.1 / 12.2 | 15.6 / 12.3 |
| TTFT p90 at concurrency 16, image / text (s) | 3.27 / 2.80 | 2.95 / 2.71 | 2.65 / 2.53 |

- Computed one at a time in the first-token step (measured on a build without the pairing), image requests reached
  0.67-0.70 of text at concurrency 16 and their TTFT p90 was 1.1-1.4 s above text; paired, 0.82-0.89 and 0.12-0.47 s.
- The same image asked again (encoder-cache hit): TTFT 0.525 s; an 11th turn with 10 images in its history: 1.11 s.
- The two APIs at concurrency 1 (20 requests each, against chat in the same run): TTFT median 0.295 s (messages),
  0.294 s (responses), 0.294 s (chat); decode speed median 64.5, 64.3, 64.2 tok/s.
- Prefill device memory per logical core (24 GiB): with images on 23.03-23.27 GiB at ready, up to 23.36 GiB after 300
  image requests (layer 0: 21.2-21.4); decode unchanged (19.32-19.36 GiB).

## Known limitations

- **Image answers decode more slowly.** At concurrency 16 with every request carrying an image, TPOT is 22-27 %
  above text requests of the same length: the speculative acceptance length of image answers is lower (2.53 against
  2.94-3.18; the draft layers get the same input at image positions as in the official reference, a property of the
  model). Requests per second are 0.82-0.89 of text.
- **Mixed traffic has a slower tail**: AgentX c16 plus one image request every 5 s measured TTFT p90 1.746 s against
  1.563 s in the same configuration without the image requests (+12 %; the rows "Layer 1, images on, without the
  openai 2.8.0 directory" in [Measured impact](#measured-impact)); throughput and TPOT stayed the same. A diagnosis
  run did not find the cause.
- **Prefill memory headroom with images on**: 23.03-23.36 GiB of 24 GiB per logical core, less than the 1 GiB of
  headroom we aim for. No test ran out of memory (including a 2-hour soak and a 300-request stress run). The cause is
  the 9 batched image programs (the prefill compile cache holds 115 programs with images on); they are compiled only
  with images on.
- **A start with images on is long**: 26-36 minutes on empty compile caches; it needs `SGLANG_WARMUP_TIMEOUT=3600`
  (`set_vision.sh on` writes it), or SGLang's 1800 s warm-up limit stops the prefill.
- **NaN/inf logits at first-token sampling**, cause unknown: seen twice in our tests (once on a text request in
  the text control round of a 300 s image throughput run, once in a one-hour AgentX run with images off); replays of
  the same traffic did not reproduce either. With the check, only the affected request fails (both members of a
  batched call; the partner's error text on the decode is SGLang's `Failed due to an unknown reason from another
  rank`) and the server keeps serving. Clients should retry on 5xx. The saved case does not record where the cached
  prefix came from.
- **The failure notice of a streamed request can be lost**: the prefill sends it to each decode endpoint over
  SGLang's KV status channel without blocking and retries for at most 0.5 s. When the channel is down, or a message
  is taken in but never reaches the decode, the client's stream ends only at the decode's waiting timeout (3600 s
  in the plugin's `serve_pd.sh`). The other prefill-side failures (an image refused at admission, an engine
  invariant) do not notify the decode either; they were like that before these patches.
- **Error cleanup on very large bodies**: the node cleans a validation error's text in time linear in its size,
  about 0.2 s per MiB on 2-8 MiB bodies; extrapolated, a body near the 192 MiB limit built for it could hold the
  node's event loop for about 40 s.
- **A one-token answer can come back empty** with the parser flags: if the only generated token is `</think>`, the
  first part of a multi-byte character or `\n\n`, the answer has no `content` and no `reasoning_content`
  (`finish_reason` `length`), with thinking on or off, streamed or not. SGLang on GPUs answers the same way.
  Benchmark clients count it as an error (0-3 warm-up requests per AgentX hour).
- **Strict validation in newer SDKs fails**: openai SDK 3.76.1 on non-streamed chat answers
  (`metadata.weight_versions` is a list), anthropic SDK 2.25.0 on non-streamed Messages answers with thinking on (no
  `signature` in the `thinking` block). The usual calls work and lose no field.
- The prefill restart loop of layer 0 applies; a restart also re-runs the image warm-up.

## Notes on the code

- The published files differ from the tested ones only in that internal paths and internal reference numbers were
  removed from comments and docstrings, and the default results directory of one test tool (`vlcommon.py`) was
  changed to the current directory. The product code behaves the same as the tested version: each Python file has
  the same syntax tree as the tested file once docstrings are removed (in `vlcommon.py` apart from that default),
  every file has the same number of lines, and the shell scripts differ only in comment lines. Internal references
  are left where removing them would change more than a comment line or a docstring:
  - numbers of sections of our design notes and of our acceptance items, which are not part of this repository:
    two start-up error messages in `launch.py` (`DESIGN 4.1`, `DESIGN 4.5`), two trailing comments in `fresh_pd.sh`
    (`(DESIGN 9)`, `(C-2)`) and the `note` field of `perf_seeds.json` (`DESIGN 13.1`);
  - the measurement scripts of patch 0006 write their results as records of our acceptance items: `vl_perf.py`
    names the items in its code (`write_part("R-2", ...)`, `write_part("R-3", ...)`, `write_part("R-4", ...)`,
    `item_dir("R-2")`, `item_dir("R-3")`), and `vlcommon.py` (`write_part`, `item_dir`) keeps the directory of our
    test setup, `/mnt/nvme/dsv41_vision`: results go to its `results` when it exists, else to `DSV41_CTL_RESULTS` or
    to `results/P2` under `WORK` (the current directory by default), and `DSV41_VRESULTS` overrides all of them;
    test images are read from its `testdata` unless `DSV41_TESTDATA` is set. The start-up checks of `fresh_pd.sh`
    use neither directory.
- The ViT residual stream is fp32 (the attention and MLP outputs are added in fp32; the image embedding written to the
  encoder cache is bf16). The official reference keeps the residual in bf16. With fp32 the ViT output is closer to an
  fp32 computation than the reference's own bf16 path.
- `--enable-multimodal` makes SGLang set `TOKENIZERS_PARALLELISM=false` for the tokenizer; the chat encoder of
  DeepSeek-V4.1 then encodes long prompts on one thread (0.585 s instead of 0.083 s for 505k tokens, on both nodes).
  The patch restores the variable to its previous value after the tokenizer is created, which differs from upstream
  SGLang. HF tokenizers turns its parallelism off by itself in forked processes; our stress runs and soaks showed no
  problem.
- The hooks pin the SGLang functions they wrap (`43881a7`) by the md5 of their source; another SGLang build refuses to
  start instead of running unchecked code.
