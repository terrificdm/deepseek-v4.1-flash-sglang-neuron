# Changelog

The tutorial has two layers ([README, "Version layers"](README.md#version-layers)). Each layer has a git tag in this
repository.

## Layer 1: images, Messages and Responses (`layer1`)

- `patches/layer1/`: six patches on qingzwang/sglang-neuron `6b157ec` (`series`, `layer.env` with the base and the
  resulting plugin tree, [README](patches/layer1/README.md)):
  - image input, off unless `DSV41_VL=1`: preprocessing on the CPU in both nodes' tokenizers; ViT and aligner on the
    prefill node's 64 NeuronCores with a device encoder cache; image rows routed with `bias_vl`; two image requests
    computed together in the first-token step; request limits; the balancer downloads `http(s)` image URLs once;
  - Anthropic `/v1/messages` (with `count_tokens`) and OpenAI `/v1/responses` through the balancer, served by SGLang's
    own handlers on both nodes; at most 16 MiB of decompressed `reasoning.encrypted_content` per request;
  - for every request: a NaN/inf check before first-token sampling (the request fails, the server keeps serving, the
    case is saved); validation errors without server paths or routing fields; with images on, only data-URL images
    in front of the chat renderer.
- The published patches differ from the tested code only in that internal paths and reference numbers were dropped
  from comments and docstrings and one test tool's default path was set to a neutral value; the product code behaves
  the same as the tested version. The internal references that remain are listed in the patch README
  ([Notes on the code](patches/layer1/README.md#notes-on-the-code)).
- `scripts/apply_patches.sh layer1 [--code-only] | --revert | --status`: puts the plugin checkout on a layer, checks
  the resulting tree and runs `scripts/set_api.sh on`.
- `scripts/set_api.sh on|off`: openai 2.8.0 in a directory of its own (the wheel's sha256 pinned in
  `config/versions.env`) and the two `pd.env` lines of the APIs.
- `scripts/set_vision.sh on|off`: switches image input in `pd.env` (`DSV41_VL`, `DSV41_BAL_FETCH_IMAGES`, the
  multimodal launch flags in `EXTRA`, `SGLANG_WARMUP_TIMEOUT=3600`).
- `scripts/structured_output_example.py`: structured output done by the client.
- README (English, Chinese): version layers, the layer-1 section (images, Messages, Responses, behaviour compared with
  chat), structured output on the client side in Step 7, limitations, future work, troubleshooting.
  `results/README.md` section 9: the measurements of layer 1.
- Measured: AgentX c16 text traffic, images off (568.12 tok/s) or on (567.87), within 0.4 % of layer 0 with the same
  parser flags on throughput, TPOT and interactivity and within 3.1 % on TTFT; image TTFT p50 at concurrency 1
  0.38-0.50 s; image throughput at concurrency 16 0.82-0.89 of text; DocVQA ANLS 0.964, MMMU-Pro 0.585, GSM8K
  1279/1319; GSM8K over chat / messages / responses 1274 / 1276 / 1277.
- Not all registered acceptance items were met ([results/README.md, section 9](results/README.md#9-layer-1)). Known
  limitations: image answers decode 22-27 % more slowly, slower tail in mixed traffic, less prefill memory headroom
  with images on, a one-token answer can be empty, strict validation in newer SDKs fails, NaN/inf first-token logits
  of unknown cause (they now fail only that request) ([details](patches/layer1/README.md#known-limitations)).

## Layer 0: text deployment (`layer0-text`)

- Step-by-step 1P1D deployment of DeepSeek-V4.1-Flash-1214 on two trn2.48xlarge with qingzwang/sglang-neuron
  `6b157ec` and SGLang `43881a7`, parameterized scripts, pinned versions.
- AgentX results for 1214 at concurrency 8, 16, 24 and 32, the reproduction of the published numbers with the original
  model, accuracy (GSM8K, MMLU-Pro, AIME 2025), API behaviour checks, a clean-room re-run of the README.
