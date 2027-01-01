# Provenance

This repository is our reorganization of the content of
[qingzwang/sglang-neuron](https://github.com/qingzwang/sglang-neuron) at commit
[`6b157ec`](https://github.com/qingzwang/sglang-neuron/tree/6b157ecca309b68fd8ff14f02eec9066b4a59a3d) (branch
`dsv41-trn2-pd-decode-v2`), called "the plugin" below. This page lists where each part comes from. "Ours" means
written or measured by us.

## Text

| Part | Source |
|---|---|
| Deployment procedure (prerequisites, software, node-local data, start / stop, 80 s rule, release configuration, benchmark procedure) | the plugin's `tools/dsv41/README.md` ("Prerequisites", "Deploy and start the pair", "Release switches", "Tests", "Decode v2") and `tools/dsv41/verify/PD_RETEST.md` |
| Instance and EFA setup (16 EFA interfaces, device indices, self-referencing security group, Elastic IP for outbound, RAID0 user-data) | the plugin's `tools/hy4/pd/MANUAL.md`, `nics.json`, `userdata.sh` (the same instance setup, written for another model); the Capacity Block placement note from the Amazon EC2 user guide |
| Why torch 2.14.0+cu130 and triton 3.8.0 are installed; nki-library through `NKILIB_SRC` | the plugin's `tools/dsv41/README.md`, "Prerequisites" |
| Known issues quoted in "Limitations" (depth 1 under real acceptance, batch-dependent outputs) | the plugin's `tools/dsv41/README.md`, "Decode v2" → "Known issues" |
| Fixes in "Troubleshooting" (locale-dependent hashes, `neuronx-cc` on `PATH`, token map in the decode store, pyarrow 27, stop retries, the venv on the DLAMI) | ours: problems we hit while following the plugin's steps on the DLAMI, and how we solved them |
| API behaviour (tool calls, reasoning, `reasoning_effort`, images, sampling parameters, endpoints, Messages and Responses) | ours: requests against our deployment; the Messages and Responses handlers and their defaults are SGLang's |

## Numbers

| Numbers | Source |
|---|---|
| "Published" AgentX numbers of the original model at c8 / c16 / c24 / c32 (TTFT, interactivity, TPOT, E2E, output throughput, per accelerator, decode period) | the plugin's `tools/dsv41/README.md`, section "With the size tables fitted on served AgentX traffic (`DSV41_MOE_SIZES=agx`, the default)", and `tools/dsv41/verify/results/sdk234_v2/agentx_agx.txt` |
| Published c16 re-test of a clean clone (TTFT mean 0.824 s, p90 1.435 s against 0.885 s / 1.628 s) and the clean-clone accuracy | the plugin's `tools/dsv41/README.md`, section "Re-test from a clean clone of this branch" |
| Published accuracy of the original model with the `agx` tables (GSM8K 97.12, MMLU-Pro 85.40, AIME ×8 pooled 74.03) | the same section "With the size tables ..." and `agentx_agx.txt` (run `v2sev`) |
| Startup times quoted from the plugin (prefill restart 8-12 min, store build ~30 min) | the plugin's `tools/dsv41/README.md` ("Known issues", "Prerequisites") |
| All other numbers (AgentX of 1214 and of the original model, accuracy of 1214, API checks, our times, layer 1) | ours, measured in December 2026 on two trn2.48xlarge with the versions in `config/versions.env`; per-point summaries in `results/agentx/` |

## Files

| File | Source |
|---|---|
| `scripts/*.sh`, `scripts/*.py` | ours. They call the plugin's scripts (`pd/fresh_pd.sh`, `pd/stop_pd.sh`, `pd/build_stores.sh`, `pd/build_token_map.sh`, `third_party/fetch_nkilib.sh`, `tools/build_nixl.sh`, `scripts/setup_sglang_main_env.sh`, `verify/install_clean.sh`, `evals/evals_pd.sh`); `run_agentx_point.sh` follows the logic of the plugin's `agentx/agx_run.sh` / `agx_watch.sh` and the metadata of `agentx/point_pd.env.template`; `setup_agentx.sh` follows InferenceX's `infx/bench/agentic/venv.py` |
| `config/user-data.sh` | the plugin's `tools/hy4/pd/userdata.sh`, plus the `vm.max_map_count` setting from the plugin's README |
| `config/versions.env` | ours: the versions we ran (the plugin and SGLang commits and the expected package hashes are those of the plugin's `PD_RETEST.md` and `upstream_pins.json`) |
| `config/model.lock.json` | the Hugging Face file list of `deepseek-ai/DeepSeek-V4.1-Flash-1214` at revision `1589ebaa` |
| `requirements/*.txt` | ours: `pip freeze` / `uv pip freeze` of the environments we measured with |
| `data/gsm8k_test_first5.json` | the first 5 questions of the GSM8K test split (openai/gsm8k, MIT) |
| `results/` | ours |
| `patches/layer1/*.patch` | ours: our changes to the plugin at `6b157ec` (image input, the Messages and Responses routes, the first-token check, the error cleanup), as `git format-patch` output; they modify plugin files and add new ones. The ViT and aligner implement the model's vision tower for the NeuronCores and were checked against the official reference code in the checkpoint's `inference/`; the image preprocessing and the Messages and Responses handlers are SGLang's |
| `patches/layer1/README*.md`, `series`, `layer.env`, `scripts/apply_patches.sh`, `scripts/set_vision.sh`, `scripts/set_api.sh`, `scripts/structured_output_example.py`, `CHANGELOG.md` | ours |
| `LICENSE` | the Apache License 2.0 text |
