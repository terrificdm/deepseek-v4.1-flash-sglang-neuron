# Changelog

The tutorial is organized in layers ([README, "Version layers"](README.md#version-layers)). Each layer has a git tag
in this repository.

## Layer 1: image input (`layer1-vision`)

- `patches/01-vision/`: four patches on qingzwang/sglang-neuron `6b157ec` (`series`, `layer.env` with the base and the
  resulting plugin tree, [README](patches/01-vision/README.md)). Image preprocessing on the CPU in both nodes'
  tokenizers; ViT and aligner on the prefill node's 64 NeuronCores with a device encoder cache; image rows routed with
  `bias_vl`; request limits; the balancer downloads `http(s)` image URLs once. Off unless `DSV41_VL=1`.
- The published patches only drop internal paths and reference numbers from comments and docstrings and set one test
  tool's default path to a neutral value; the product code behaves the same as the tested version.
  公开版本只去掉了注释里的内部路径和编号，并把一个测试工具的默认路径改为中性值，产品代码与测过的版本行为等价。
- `scripts/apply_patches.sh <layer> | --revert | --status`: puts the plugin checkout on a layer and checks the
  resulting tree.
- `scripts/set_vision.sh on|off`: switches image input in `pd.env` (`DSV41_VL`, `DSV41_BAL_FETCH_IMAGES`, the
  multimodal launch flags in `EXTRA`).
- README (English, Chinese): version layers, the image-input section, limitations rewritten for images, future work.
  `results/README.md` section 9: the measurements of layer 1.
- Measured: text-only AgentX c16 with images on 567.22 tok/s, TPOT p50 9.83 ms, TTFT mean 0.896 s (layer 0 with the
  same parser flags: 568.75, 9.83, 0.879); image TTFT p50 at concurrency 1 0.39-0.50 s; image throughput at
  concurrency 16 0.67-0.70 of text; DocVQA ANLS 0.966, MMMU-Pro 0.585, GSM8K 97.04 %.
- Known limitations: image throughput under heavy image load, slower tail in mixed traffic, a one-token answer can be
  empty with the reasoning parser on, one unexplained prefill restart in testing
  ([details](patches/01-vision/README.md#known-limitations)).

## Layer 0: text deployment (`layer0-text`)

- Step-by-step 1P1D deployment of DeepSeek-V4.1-Flash-1214 on two trn2.48xlarge with qingzwang/sglang-neuron
  `6b157ec` and SGLang `43881a7`, parameterized scripts, pinned versions.
- AgentX results for 1214 at concurrency 8, 16, 24 and 32, the reproduction of the published numbers with the original
  model, accuracy (GSM8K, MMLU-Pro, AIME 2025), API behaviour checks, a clean-room re-run of the README.
