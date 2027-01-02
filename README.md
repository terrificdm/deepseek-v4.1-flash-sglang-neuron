# Tutorial: Deploy DeepSeek-V4.1-Flash-1214 on two AWS trn2 nodes (SGLang-neuron, 1 prefill + 1 decode)

[中文版](README.zh-CN.md)

> **Origin of this content.** This repository is our reorganization of the content of
> [qingzwang/sglang-neuron](https://github.com/qingzwang/sglang-neuron) (branch `dsv41-trn2-pd-decode-v2`, commit
> [`6b157ec`](https://github.com/qingzwang/sglang-neuron/tree/6b157ecca309b68fd8ff14f02eec9066b4a59a3d/tools/dsv41)).
> The model code, the deployment scripts, the release configuration and the published reference numbers are from that
> repository. We arranged them as a step-by-step tutorial for `DeepSeek-V4.1-Flash-1214`, wrapped the steps in
> parameterized scripts and added our own measurements. No file of qingzwang/sglang-neuron or SGLang is copied here:
> the scripts clone both at pinned commits. Details: [NOTICE](NOTICE), [PROVENANCE.md](PROVENANCE.md).
> The optional layer 1 ([patches/layer1](patches/layer1/README.md): image input, the Anthropic Messages and OpenAI
> Responses APIs, and fixes) is our own change on top of that commit, shipped as patches.

This tutorial serves [deepseek-ai/DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214)
on two **trn2.48xlarge** instances with SGLang and the sglang-neuron plugin, prefill and decode disaggregated: one
prefill node and one decode node, 64 ranks each, 1M-token context, KV hand-off over NIXL / EFA, DSPARK speculative
decoding, an OpenAI-compatible endpoint with structured tool calls and reasoning output. It then reproduces the AgentX
benchmark numbers.

Flow: launch two instances → host setup → download the weights → install the software → SSH between the nodes and
the site settings → build the node-local data → start the pair → send requests → smoke test → benchmark.

**On Amazon EKS:** [deploy/eks/](deploy/eks/README.md) deploys the same service on an EKS cluster (managed node
groups, trn2 on a Capacity Block, Neuron and EFA devices through DRA, an ALB in front), with the scripts, manifests
and image build. Its [What was validated](deploy/eks/README.md#what-was-validated) section says which parts we ran
(including a from-zero rebuild with the guide's own commands) and which checks failed.

## Contents

- [Overview](#overview)
- [Version layers](#version-layers)
- [Prerequisites](#prerequisites)
- [Step 0. Launch the two instances](#step-0-launch-the-two-instances)
- [Step 1. Host setup and check](#step-1-host-setup-and-check)
- [Step 2. Download the weights](#step-2-download-the-weights)
- [Step 3. Install the software](#step-3-install-the-software)
- [Step 4. SSH between the nodes and pd.env](#step-4-ssh-between-the-nodes-and-pdenv)
- [Step 5. Build the node-local data](#step-5-build-the-node-local-data)
- [Step 6. Start the pair](#step-6-start-the-pair)
- [Step 7. Send requests](#step-7-send-requests)
- [Step 8. Smoke test](#step-8-smoke-test)
- [Step 9. Benchmark (AgentX)](#step-9-benchmark-agentx)
- [Accuracy (optional)](#accuracy-optional)
- [Layer 1: images, Messages and Responses](#layer-1-images-messages-and-responses)
- [Stopping, restarting, recovery](#stopping-restarting-recovery)
- [Limitations](#limitations)
- [Future work](#future-work)
- [Before production](#before-production)
- [Troubleshooting](#troubleshooting)
- [Repository layout](#repository-layout)
- [Related resources](#related-resources)
- [License](#license)

## Overview

```
client ──> balancer (decode node :8000) ──┬──> prefill server (prefill node :30000): 64 ranks, TP4 x CP16, 1M context
                                          └──> decode server  (decode node  :30001): 64 ranks, 16 slots, DSPARK drafter
prefill ══ KV records over NIXL LIBFABRIC / EFA (device to device) ══> decode
```

- **Model**: DeepSeek-V4.1-Flash-1214, 40 layers, 384 routed FP4 experts (top-6) + 1 shared expert, 3 DSPARK draft
  layers. The official checkpoint is used; the decode's FP8 expert stores are converted from it on the node.
- **Serving features**: `/v1/chat/completions` (streamed and not), structured `tool_calls` (parallel calls included),
  thinking with `reasoning_content`, `reasoning_effort`, 1,048,064-token context, prefix cache with a host tier
  (HiCache).
- **Layer 1** ([Version layers](#version-layers)): image input (optional, off by default), and Anthropic's
  `/v1/messages` and OpenAI's `/v1/responses` through the same balancer.
- **Not supported yet** (details in [Limitations](#limitations)): structured output / JSON mode (a client-side way:
  [Structured output (client side)](#structured-output-client-side)), `tool_choice: "required"` or a named function,
  penalties / `logit_bias` / `n` > 1 / `logprobs`.

Measured on DeepSeek-V4.1-Flash-1214 (AgentX, 3600 s a point, benchmark mode; [results/README.md](results/README.md)):

| Concurrency | Output tok/s (both nodes) | TTFT mean / p90 (s) | TPOT p50 (ms) | Interactivity p50 (tok/s/user) | Errors |
|---:|---:|---|---:|---:|---:|
| 8 | 312.50 | 0.667 / 0.976 | 9.24 | 108.13 | 0 |
| 16 | 567.70 | 0.856 / 1.501 | 9.89 | 101.13 | 0 |
| 24 | 875.14 | 1.109 / 2.098 | 10.32 | 96.84 | 0 |
| 32 | 1063.75 | 2.631 / 7.490 | 10.68 | 93.65 | 0 |

The same deployment with the original DeepSeek-V4.1-Flash reproduced the numbers published in qingzwang/sglang-neuron
within ±0.7 % on throughput, TPOT and interactivity and within -6.0 % to +0.5 % on TTFT mean and p90 (all four points;
[results/README.md, section 3](results/README.md#3-agentx-reproduction-of-the-published-numbers-original-deepseek-v41-flash)).
Accuracy of 1214 on this deployment: GSM8K 96.89, MMLU-Pro (1,000) 84.40, AIME 2025 ×8 72.08.

Time from two fresh instances to the first request, as measured:

| Step | Time |
|---|---|
| Step 2, download 510 GB on each node | about 2 minutes in our runs (depends on bandwidth to Hugging Face) |
| Step 3, software | 4-6 minutes |
| Step 5, decode stores | 19-25 minutes |
| Step 6, first start (empty compile caches) | 27-30 minutes; later starts 10.5-12.5 minutes |
| Step 9, one AgentX point | about 1 h 35 min |

## Version layers

The tutorial has two layers. Layer 0 is the plugin commit as published; layer 1 is a set of patches on top of it,
applied with [scripts/apply_patches.sh](scripts/apply_patches.sh). You can stop at layer 0. Changes per layer:
[CHANGELOG.md](CHANGELOG.md).

| Layer | What it adds | How to get it | Measured impact | Known limitations |
|---|---|---|---|---|
| 0 (`layer0-text`) | the text deployment of Steps 0-9: qingzwang/sglang-neuron `6b157ec` as published | Steps 0-9 | the tables of this README | [Limitations](#limitations) |
| 1 (`layer1`) | image input (preprocessing on the CPU, ViT and aligner on the prefill node's NeuronCores; off unless switched on); `/v1/messages` and `/v1/responses` through the balancer; two image requests computed together in the first-token step; a NaN/inf check before first-token sampling; validation errors without server paths | `apply_patches.sh layer1` (it also runs `set_api.sh on`), optionally `set_vision.sh on` ([Layer 1](#layer-1-images-messages-and-responses), [patches/layer1](patches/layer1/README.md)) | AgentX c16 text traffic, images off or on: within 0.4 % of layer 0 with the same parser flags on throughput, TPOT and interactivity, TTFT within 3.1 %; image TTFT +0.10 to +0.20 s at concurrency 1; image throughput at concurrency 16 0.82-0.89 of text | image answers decode more slowly; slower tail in mixed traffic; less prefill memory headroom with images on; a one-token answer can be empty; strict validation in newer SDKs fails ([details](patches/layer1/README.md#known-limitations)) |

## Prerequisites

**Instances**

- Two **trn2.48xlarge** in the same Availability Zone (16 Trainium2 devices, 64 logical NeuronCores at LNC=2, 16 EFA
  interfaces, 2 TB host memory, 4 instance-store NVMe drives each), for example from one EC2 Capacity Block for ML.
- One node is the **prefill** node, the other the **decode** node. The decode node is also the **driver**: the plugin's
  start / stop scripts run there and reach both nodes over SSH as root, and the benchmark client runs there.
- Disk: the instance-store NVMe drives as RAID0 on `/mnt/nvme` (about 6.9 TB). Needed: prefill node about 1.5 TB
  (weights 510 GB, weight cache 810 GB, compile cache); decode node about 1.8 TB (weights, stores 1.1 TB, benchmark
  results about 8 GB a point).
- Root volume: 500 GB gp3, encrypted.

**Network**

- A security group whose rules allow **all traffic from and to the same security group**, inbound and outbound (EFA
  traffic is not IP traffic: a missing self-referencing outbound rule breaks the KV hand-off while ping and TCP still
  work), outbound to the internet for the downloads, and **no inbound rule from outside the group**.
- 16 EFA interfaces on each node (Step 0).
- Outbound internet access (Hugging Face, GitHub, PyPI, download.pytorch.org). An instance with several network cards
  gets no automatic public IP: if the subnet has no NAT gateway, attach an Elastic IP to each node's primary network
  interface (Step 0); it is used for outbound traffic only.
- Shell access to both nodes, for example AWS Systems Manager Session Manager (an instance profile with
  `AmazonSSMManagedInstanceCore`), which needs no inbound rule.

**AMI and software**: the Neuron multi-framework DLAMI with **Neuron SDK 2.34.0** on Ubuntu 24.04, named
`Deep Learning AMI Neuron (Ubuntu 24.04) SDK 2.34.0 20261203`. Do not take the newest DLAMI: the plugin pins the
torch-neuronx functions it wraps by hash, and a newer SDK build can make it refuse to start.

> [!IMPORTANT]
> Validated only with these versions ([config/versions.env](config/versions.env); the scripts check them):
>
> | Component | Version |
> |---|---|
> | Neuron SDK | 2.34.0 (neuronx-cc 2.29.16866.0, NKI 0.8.0, torch-neuronx 2.14.3.1.4, runtime 2.36.8.0, driver 2.32.6.0) |
> | sglang-neuron | qingzwang/sglang-neuron `6b157ecca309b68fd8ff14f02eec9066b4a59a3d` (branch `dsv41-trn2-pd-decode-v2`) |
> | SGLang | `43881a719e42165ff987fb0273a6bf12eaeb7662` (the commit the plugin pins; other commits are refused) |
> | torch / triton (serving venv) | 2.14.0+cu130 / 3.8.0 |
> | deepseek-recipe | 0.2.0 |
> | Model | `deepseek-ai/DeepSeek-V4.1-Flash-1214` @ `1589ebaad349c28fa53ee02584ff0b48c1728522` |
> | Benchmark client | InferenceX `8daf7a255cb7480b5b8afd9ad8c46e169e18e167`, agentx-harness 1.0.14, pyarrow 26.0.1 |

All commands below run **as root** (`sudo -i`) on the node named in each step. Every file the scripts create goes
under `DSV41_ROOT` (default `/mnt/nvme/dsv41`; it must be the same path on both nodes and start with
`/mnt/nvme/dsv41`). Layout: [scripts/common.sh](scripts/common.sh).

## Step 0. Launch the two instances

From a machine with the AWS CLI and permissions for EC2. Replace every `<...>`.

```bash
REGION=<region>; SUBNET=<subnet in the Availability Zone of the capacity>; VPC=<its VPC>
CR=<capacity reservation id of the Capacity Block>; PROFILE=<instance profile name with AmazonSSMManagedInstanceCore>

# AMI: Neuron SDK 2.34.0, not the newest
AMI=$(aws ec2 describe-images --region $REGION --owners amazon \
  --filters "Name=name,Values=Deep Learning AMI Neuron (Ubuntu 24.04) SDK 2.34.0 20261203" \
  --query 'Images[0].ImageId' --output text); echo $AMI

# security group: all traffic within the group, in and out; nothing inbound from outside
SG=$(aws ec2 create-security-group --region $REGION --vpc-id $VPC --group-name dsv41-pd \
  --description "DeepSeek-V4.1 1P1D: traffic within the group only" --query GroupId --output text)
P="[{\"IpProtocol\":\"-1\",\"UserIdGroupPairs\":[{\"GroupId\":\"$SG\"}]}]"
aws ec2 authorize-security-group-ingress --region $REGION --group-id $SG --ip-permissions "$P"
aws ec2 authorize-security-group-egress --region $REGION --group-id $SG --ip-permissions "$P"

# 16 EFA interfaces: network card 0 is device index 0, the others device index 1
python3 -c "import json; print(json.dumps([{'NetworkCardIndex': i, 'DeviceIndex': 0 if i == 0 else 1,
  'InterfaceType': 'efa', 'SubnetId': '$SUBNET', 'Groups': ['$SG'], 'DeleteOnTermination': True} for i in range(16)]))" > nics.json

git clone https://github.com/terrificdm/deepseek-v4.1-flash-sglang-neuron.git
for NAME in dsv41-prefill dsv41-decode; do
  aws ec2 run-instances --region $REGION --image-id $AMI --instance-type trn2.48xlarge --count 1 \
    --instance-market-options '{"MarketType":"capacity-block"}' \
    --capacity-reservation-specification "{\"CapacityReservationTarget\":{\"CapacityReservationId\":\"$CR\"}}" \
    --network-interfaces file://nics.json --iam-instance-profile Name=$PROFILE \
    --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":500,"VolumeType":"gp3","Encrypted":true,"DeleteOnTermination":true}}]' \
    --user-data file://deepseek-v4.1-flash-sglang-neuron/config/user-data.sh \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME}]" --query 'Instances[0].InstanceId' --output text
done
```

- Without a Capacity Block, drop the two `capacity` options.
- [config/user-data.sh](config/user-data.sh) builds the RAID0 on `/mnt/nvme` and sets `vm.max_map_count=1048576`.
- Capacity Blocks do not support placement groups; their instances are already placed close together.
- If the subnet has no NAT gateway, give each node outbound internet access through an Elastic IP on its primary
  network interface (network card 0):

  ```bash
  for ID in <prefill instance id> <decode instance id>; do
    ENI=$(aws ec2 describe-instances --region $REGION --instance-ids $ID --query \
      'Reservations[0].Instances[0].NetworkInterfaces[?Attachment.NetworkCardIndex==`0`].NetworkInterfaceId' --output text)
    A=$(aws ec2 allocate-address --region $REGION --domain vpc --query AllocationId --output text)
    aws ec2 associate-address --region $REGION --allocation-id $A --network-interface-id $ENI
  done
  ```

- Open a shell on each node, for example `aws ssm start-session --region $REGION --target <instance id>`, then
  `sudo -i`.

## Step 1. Host setup and check

**Both nodes**:

```bash
sudo -i
git clone https://github.com/terrificdm/deepseek-v4.1-flash-sglang-neuron.git ~/deepseek-v4.1-flash-sglang-neuron
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_host.sh     # RAID0 on /mnt/nvme if user-data did not make it, vm.max_map_count, apt packages
bash scripts/check_host.sh     # read-only
```

- `setup_host.sh` ends with `SETUP_HOST_OK`.
- `check_host.sh` prints the node's private IP (write down both: Step 4 needs them) and checks the instance type,
  16 Neuron devices, 16 EFA devices, the SDK versions, memory, free space on `/mnt/nvme`, `vm.max_map_count` and that
  root's login shell does not set `DSV41_PD_ENV` (the plugin's scripts would read that file instead of Step 4's). It ends
  with `CHECK_HOST PASS`.
- To use another root than `/mnt/nvme/dsv41`, `export DSV41_ROOT=/mnt/nvme/dsv41<suffix>` in every shell on both
  nodes before running any script. The commands in this README are written with the default root: replace
  `/mnt/nvme/dsv41` in them by your root.

## Step 2. Download the weights

**Both nodes** (in the background; Step 3 can run at the same time):

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && mkdir -p /mnt/nvme/dsv41/logs
nohup bash scripts/download_model.sh > /mnt/nvme/dsv41/logs/download.log 2>&1 &
tail -f /mnt/nvme/dsv41/logs/download.log      # ends with MODEL_OK
```

85 files, 510,311,320,090 bytes, revision `1589ebaa`, into `/mnt/nvme/dsv41/models/DeepSeek-V4.1-Flash-1214`. The
model is not gated; no token is needed (if Hugging Face rate-limits you, `export HF_TOKEN=...` first). The script
installs `hf` (huggingface_hub 2.8.0) into a small venv of its own, downloads, and checks every file's size and the
hashes of the small files against [config/model.lock.json](config/model.lock.json). `bash scripts/download_model.sh
--sha256` also checks the sha256 of every weight file (reads all 510 GB). Re-running resumes.

## Step 3. Install the software

**Both nodes** (same paths on both):

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_node.sh       # 4-6 minutes; ends with SETUP_NODE_OK
```

What [scripts/setup_node.sh](scripts/setup_node.sh) does, following the "Prerequisites" of the plugin's
[tools/dsv41/README.md](https://github.com/qingzwang/sglang-neuron/blob/6b157ecca309b68fd8ff14f02eec9066b4a59a3d/tools/dsv41/README.md):

| Item | Path (under `DSV41_ROOT`) | Check |
|---|---|---|
| qingzwang/sglang-neuron at `6b157ec` (full clone) | `src/sglang-neuron` (= `DSV41_REPO`) | HEAD is the commit, on branch `dsv41-trn2-pd-decode-v2`, no modified file |
| SGLang at `43881a7` | `src/sglang` | HEAD is the commit |
| serving venv: the plugin's `scripts/setup_sglang_main_env.sh` over the DLAMI's SDK venv `/opt/aws_neuronx_venv_torch_neuronx_2_14_3_1` | `venv` | torch-neuronx is still the SDK's |
| `torch==2.14.0+cu130` (with its `nvidia-*` / `cuda-*` wheels from download.pytorch.org), `triton==3.8.0`, `py-spy==0.4.4` | `venv` | versions; `torch.version.cuda` is 13.0 |
| environment script `NEURON_ENV`: the venv and the SDK venv's `bin` on `PATH`, `SGLANG_PLATFORM=neuron` | `env.sh` | `neuronx-cc` found on `PATH` |
| nki-library at the plugin's pinned commit + its patch (`third_party/fetch_nkilib.sh`) | `src/nki-library` | `NKILIB_OK ... 7c9c5314... patched` |
| NIXL overlay (`tools/build_nixl.sh`: NIXL 075b2397 + 9 patches, without etcd) | `nixl_overlay` | the script's own checks |
| `deepseek-recipe==0.2.0` into both role directories | `prefill/env/recipe_pkg`, `decode/env/recipe_pkg` | version |
| code check (`tools/dsv41/verify/install_clean.sh` with `LC_ALL=C`) | scratch directory, removed | `INSTALL_OK`, package hashes `dsv41cp 9f683e0e dsv41pf 121597c9 dsv41gk a2599ecc dsv41serve bff131ff` |

Why the venv gets the CUDA build of torch and triton: SGLang's PD hand-off code selects the NIXL hook from
`torch.version.cuda`; with the SDK's `+cpu` torch it is `None` and the prefill server fails at start, so the CUDA
build of torch 2.14.0 is installed. SGLang imports triton when it loads. Neither package computes anything on trn2:
the model runs on the NeuronCores through torch-neuronx. nki-library is the Neuron kernel library; both roles import
it from `NKILIB_SRC` (written into `pd.env` in Step 4), as the plugin's README describes.

The plugin's setup script is written for a container whose python has torch-neuronx installed; on the DLAMI the SDK is
itself a venv. `setup_node.sh` therefore runs a temporary copy of it with one extra line, a `.pth` file that adds the
SDK venv's site-packages to the new venv. [requirements/serve-venv-freeze.txt](requirements/serve-venv-freeze.txt) is
the resulting package list of our nodes, for reference.

## Step 4. SSH between the nodes and pd.env

The driver (decode node) runs commands on both nodes as `root@<private IP>` over SSH; the traffic stays inside the
security group.

**Decode node**: create the key and print the public key line:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/setup_ssh.sh key
```

**Both nodes**: authorize it (paste the line printed above), then write the plugin's site settings with the two
private IPs from Step 1:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_ssh.sh authorize 'ssh-ed25519 AAAA... dsv41-driver'
bash scripts/write_pd_env.sh <prefill private IP> <decode private IP>     # ends with PD_ENV_OK
```

**Decode node**: check:

```bash
bash scripts/setup_ssh.sh check      # SSH_OK
```

[scripts/write_pd_env.sh](scripts/write_pd_env.sh) writes `src/sglang-neuron/tools/dsv41/pd/pd.env` (git-ignored in
the plugin), the file every plugin script reads: the two IPs, `PD_REMOTE=ssh` with `root@<IP>`, the paths of Step 3,
the model and node-local data paths, and

```bash
EXTRA="--tool-call-parser deepseekv41 --reasoning-parser deepseek-v41"
```

which the plugin's `pd/serve_pd.sh` appends to the prefill and the decode server command lines. With these two flags
the response carries the model's tool calls in `message.tool_calls` and its reasoning in `message.reasoning_content`;
without them both stay as raw text in `content`. Run the script with the same two addresses on both nodes: it prints
an md5, which must be the same on both.

## Step 5. Build the node-local data

Weight-derived data is built on each node and never leaves it.

**Prefill node** (about 1 minute):

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/prepare_node.sh prefill      # PREPARE_OK prefill
```

**Decode node** (19-25 minutes, about 1.1 TB):

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
nohup bash scripts/prepare_node.sh decode > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/prepare_decode.log      # PREPARE_OK decode
```

- Both: the checkpoint's `chat_template.jinja` into `prefill/hf/` and `decode/hf/`.
- Prefill: the Engram token map (the plugin's `pd/build_token_map.sh`); md5 `51370884e5bfe007b7dec7d7d3709256`.
- Decode: the weight stores `attn`, `attn_fp8`, `moe`, `dspark` and `moe_ts` (the plugin's `pd/build_stores.sh`; the
  FP4 to E4M3 expert conversion raises an error if it is not exact), the same token map into the store directory (the
  decode reads it from there), then the page cache is dropped.

## Step 6. Start the pair

**Decode node**:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/start_serve.log
```

[scripts/start_pd.sh](scripts/start_pd.sh) runs the plugin's `pd/fresh_pd.sh`: stop whatever runs, wait 80 s, start
the prefill server (prefill node `:30000`), the decode server (decode node `:30001`) and the balancer (decode node
`:8000`), then three warm-up requests. Expected at the end:

```
FRESH_PD_READY serve
  decode: ... decode launches queued at depth 1 (FALLBACK: ... the acceptance is not synthetic ...)
  http://<prefill IP>:30000: tool_call_parser=deepseekv41 reasoning_parser=deepseek-v41
  http://<decode IP>:30001: tool_call_parser=deepseekv41 reasoning_parser=deepseek-v41
[...] START_OK serve: http://<decode IP>:8000/v1/chat/completions, model deepseek-ai/DeepSeek-V4.1-Flash
```

- First start, empty compile caches: **27-30 minutes** (the prefill builds its 810 GB weight cache and compiles its
  programs; the decode compiles its kernels). Later starts: 10.5-12.5 minutes.
- Depth 1 is expected with real acceptance; depth 2 appears only in the benchmark mode (Step 9).
- Server logs: prefill node `/mnt/nvme/dsv41/prefill/logs/pf_serve.log`, decode node
  `/mnt/nvme/dsv41/decode/logs/dec_serve.log` and `bal_serve.log`.
- The server registers the model name **`deepseek-ai/DeepSeek-V4.1-Flash`** (the plugin's default), also with the
  1214 weights. Requests and the benchmark use this name.
- What the plugin sets by default (no switch is passed): 1,048,064-token context, page 512, HiCache ratio 8,
  shortest-prefill-first scheduling, deep CPU idle states off (this needs root), and the release engine switches
  listed in the plugin's README ("Release switches", "Decode v2").

## Step 7. Send requests

From the decode node, or any machine in the security group. From your own computer, forward the port through Session
Manager and use `http://127.0.0.1:8000`:

```bash
aws ssm start-session --region <region> --target <decode instance id> \
  --document-name AWS-StartPortForwardingSession --parameters portNumber=8000,localPortNumber=8000
```

On the decode node:

```bash
U=http://$(grep ^DECODE_IP= /mnt/nvme/dsv41/src/sglang-neuron/tools/dsv41/pd/pd.env | cut -d= -f2):8000
M=deepseek-ai/DeepSeek-V4.1-Flash
```

**Chat** (thinking is off by default; add `"stream": true` to stream):

```bash
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 512,
  "messages": [{"role": "user", "content": "Introduce the Great Wall in three sentences."}]}'
```

**Thinking**: `chat_template_kwargs.thinking` turns it on; the reasoning comes back in `reasoning_content`:

```bash
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 2048,
  "temperature": 0, "chat_template_kwargs": {"thinking": true},
  "messages": [{"role": "user", "content": "A train leaves at 9:40 and arrives at 13:15. How long is the trip in minutes? Answer briefly."}]}'
# measured: "reasoning_content": "We need answer. Compute 9:40 to 13:15 = 3h35 = 215 min. Brief.", "content": "215 minutes."
```

`chat_template_kwargs.enable_thinking` has no effect on this model; use `thinking`. Streamed, the reasoning arrives
as `reasoning_content` deltas before the `content` deltas.

**Reasoning effort** (renders `Reasoning Effort: N` into the system prompt; thinking on with no effort gives 75):

| Request field | Effect |
|---|---|
| `"reasoning_effort": 0.2` (a float, 0 to 0.99) | turns thinking on, effort 20 |
| `"reasoning_effort": "low"` ... `"max"` (`none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `ultra`, `max`) | a tier; `low` is 50, `max` is 100 |
| `"chat_template_kwargs": {"thinking": true, "reasoning_effort": 90}` | an integer 1-100; only together with `thinking: true` |
| `"reasoning_effort": 30` (a top-level integer) | HTTP 400 (validation error) |

On a hard AIME problem the mean output length was 4,916 tokens at 0.2 and 8,786 at 0.9.

**Tool calls** (OpenAI format; several calls in one turn are returned as several `tool_calls`):

```bash
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 2048, "temperature": 0,
  "messages": [{"role": "user", "content": "What is the weather in Beijing and in Shanghai right now, and what time is it in Tokyo? Use the tools; call them all at once."}],
  "tools": [
    {"type": "function", "function": {"name": "get_weather", "description": "Get the current weather of a city.",
      "parameters": {"type": "object", "properties": {"city": {"type": "string"}, "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}}, "required": ["city"]}}},
    {"type": "function", "function": {"name": "get_local_time", "description": "Get the current local time of a city.",
      "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}]}'
```

Measured response (ids shortened):

```json
"message": {"role": "assistant", "content": "", "reasoning_content": null, "tool_calls": [
  {"id": "call_16d3...", "index": 0, "type": "function", "function": {"name": "get_weather", "arguments": "{\"city\": \"Beijing\", \"unit\": \"celsius\"}"}},
  {"id": "call_1021...", "index": 1, "type": "function", "function": {"name": "get_weather", "arguments": "{\"city\": \"Shanghai\", \"unit\": \"celsius\"}"}},
  {"id": "call_cd38...", "index": 2, "type": "function", "function": {"name": "get_local_time", "arguments": "{\"city\": \"Tokyo\"}"}}]},
"finish_reason": "tool_calls"
```

Send the results back as `role: "tool"` messages with the matching `tool_call_id` (the assistant message keeps its
`tool_calls`, arguments as JSON strings), and the next turn answers from them. Tool calls also work with thinking on
and streamed (`tool_calls` deltas, one index per call).

**Python** (the `openai` package; on the node, Ubuntu 24.04's system Python needs a venv for it:
`python3 -m venv ~/openai-venv && ~/openai-venv/bin/pip install openai`, then run the code with `~/openai-venv/bin/python`):

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8000/v1", api_key="EMPTY")   # the servers check no key
r = client.chat.completions.create(
    model="deepseek-ai/DeepSeek-V4.1-Flash", max_tokens=2048, temperature=0,
    extra_body={"chat_template_kwargs": {"thinking": True}},
    messages=[{"role": "user", "content": "How many prime numbers are there below 30?"}])
print(r.choices[0].message.reasoning_content)   # thinking (SGLang's extra field)
print(r.choices[0].message.content)             # answer
```

### Structured output (client side)

The servers do not constrain the output: `response_format` with a JSON schema, `tool_choice: "required"` and a named
function return 400 ([Limitations](#limitations)). The client can get the same result with a check and a retry:

- **JSON that matches a schema**: put the JSON schema of a pydantic model into the system prompt, ask for the JSON
  only, validate the reply (without a code fence if the model added one) and, when it fails, send the reply and the
  validation error back and ask again (at most 3 tries).
- **A tool call that must happen**: send `tool_choice: "auto"` with a system prompt that says one of the tools must
  be called; when the reply has no `tool_calls`, add a user message that asks for the tool call and send again (at
  most 3 tries).

The two functions below need only the `openai` package (pydantic comes with it):

```python
import json
import re

from openai import OpenAI
from pydantic import BaseModel, ValidationError

MAX_ATTEMPTS = 3
FENCE = re.compile(r"^\s*`{3}[a-zA-Z]*\s*\n(.*?)\n\s*`{3}\s*$", re.DOTALL)  # a reply wrapped in a code fence


def ask_json(client: OpenAI, model: str, schema: type[BaseModel], prompt: str):
    """Returns (an instance of schema, or None after MAX_ATTEMPTS failed tries; the number of tries used)."""
    messages = [
        {"role": "system", "content": "Reply with one JSON object that matches this JSON schema and nothing else "
                                      "(no explanation):\n" + json.dumps(schema.model_json_schema())},
        {"role": "user", "content": prompt},
    ]
    for attempt in range(1, MAX_ATTEMPTS + 1):
        r = client.chat.completions.create(model=model, messages=messages, max_tokens=1024)
        text = r.choices[0].message.content or ""
        fenced = FENCE.match(text)
        try:
            return schema.model_validate_json(fenced.group(1) if fenced else text), attempt
        except ValidationError as e:
            messages += [{"role": "assistant", "content": text},
                         {"role": "user", "content": f"That reply does not match the schema:\n{e}\n"
                                                      "Reply again with only the corrected JSON object."}]
    return None, MAX_ATTEMPTS


def ask_tool_call(client: OpenAI, model: str, tools: list, prompt: str):
    """Returns (the tool calls of the reply, or None after MAX_ATTEMPTS tries without one; the number of tries)."""
    messages = [
        {"role": "system", "content": "You must call one of the tools below. Do not answer directly."},
        {"role": "user", "content": prompt},
    ]
    for attempt in range(1, MAX_ATTEMPTS + 1):
        r = client.chat.completions.create(model=model, messages=messages, tools=tools, tool_choice="auto",
                                           max_tokens=1024)
        message = r.choices[0].message
        if message.tool_calls:
            return message.tool_calls, attempt
        messages += [{"role": "assistant", "content": message.content or ""},
                     {"role": "user", "content": "Please call one of the tools."}]
    return None, MAX_ATTEMPTS
```

Used like this (the first case of each part of the script):

```python
class Person(BaseModel):
    name: str
    age: int
    city: str


client = OpenAI(base_url="http://127.0.0.1:8000/v1", api_key="EMPTY")   # the servers check no key
person, tries = ask_json(client, "deepseek-ai/DeepSeek-V4.1-Flash", Person,
                         "Extract the person: Maria Lopez is a 34-year-old architect who lives in Madrid.")
calls, tries = ask_tool_call(client, "deepseek-ai/DeepSeek-V4.1-Flash", TOOLS, "What is the weather like in Paris today?")
```

`TOOLS` is the list of the three tools of the script (`get_weather`, `get_local_time`, `convert_currency`), in the
format of the tool-call example above.

[scripts/structured_output_example.py](scripts/structured_output_example.py) contains these functions and 10 built-in
cases for each technique. With `U` from above, in the venv of the Python example:

```bash
~/openai-venv/bin/python scripts/structured_output_example.py --url $U --out /mnt/nvme/dsv41/results/structured.json
```

It prints one line per case and ends with `STRUCTURED_OK` when every case succeeded within 3 tries. Measured once
through the balancer (layer 1, images on, `/v1/chat/completions`): JSON 10/10 and tool call 10/10, every case on the
first try. The same technique works over `/v1/messages` and `/v1/responses` (layer 1); we ran it only over chat.

## Step 8. Smoke test

**Decode node**, with the pair from Step 6 (real acceptance) and `U` from Step 7:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
python3 scripts/smoke.py --url $U --model-dir /mnt/nvme/dsv41/models/DeepSeek-V4.1-Flash-1214 --out /mnt/nvme/dsv41/results/smoke.json
```

14 checks, under a minute: `/v1/models`; the first 5 GSM8K test questions (answers 18, 3, 70000, 540, 20); a
~100K-token prompt and its next turn (the second turn is served from the prefix cache); a conversation with a tool call
and its result; the AgentX tool-call shape; three parallel tool calls, non-streamed and streamed; thinking with
`reasoning_content`; `reasoning_effort`. The last line is `SMOKE_OK`.

## Step 9. Benchmark (AgentX)

The benchmark is AgentX (InferenceX's agentic replay of the `semianalysis_cc_traces_weka_062126` traces: 393
multi-turn coding-agent conversations with up to 1M-token contexts), as used for the published numbers.

**Decode node**, once:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_agentx.sh     # InferenceX @ 8daf7a2, the client venv, the dataset (1.8 GB); SETUP_AGENTX_OK
```

The client's requirements are resolved as of 2026-12-18 (`uv pip install --exclude-newer`): pyarrow 27.0.0, released
later, fails to read this dataset (one line is 148 MB). The script checks agentx-harness 1.0.14, datasets 5.2.0 and
pyarrow 26.0.1.

**One point** (concurrency 16, 3600 s, about 1 h 35 min):

```bash
nohup bash scripts/run_agentx_point.sh 16 > /mnt/nvme/dsv41/logs/agentx_c16.log 2>&1 &
tail -f /mnt/nvme/dsv41/logs/agentx_c16.log       # ends with POINT_DONE c16 VALID
cat /mnt/nvme/dsv41/results/agentx/c16/summary.txt
```

[scripts/run_agentx_point.sh](scripts/run_agentx_point.sh), the procedure of the published and of our numbers:

1. A fresh pair in the **benchmark mode**: `AL=3.51 scripts/start_pd.sh c16`. The decode accepts draft tokens with a
   synthetic golden acceptance length of 3.51 (AgentX's), which lets it queue its launches two deep (the decode log
   shows `decode launches queued at depth 2`). **The generated text is not the model's output**: this mode is for
   performance measurement only. The AgentX traces carry token counts, not text, so their requests have no
   meaningful answer either.
2. `agentx profile --concurrency 16 --benchmark-duration 3600` against the balancer, scraping both servers' `/metrics`.
3. InferenceX's aggregation into `agg_c16.json` (`request_metrics`, `server_metrics`; per-accelerator numbers count
   32 accelerators).
4. A watcher marks the point `VOID` if the prefill restarts or either server logs a Traceback.
5. [scripts/summarize_agentx.py](scripts/summarize_agentx.py) prints the metrics next to ours.

Expected (our DeepSeek-V4.1-Flash-1214 points; [results/README.md](results/README.md) has all columns):

| Concurrency | Output tok/s | TPOT p50 (ms) | Interactivity p50 | TTFT mean (s) | TTFT p90 (s) | Requests OK | Cache hit rate |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 8 | 312.50 | 9.24 | 108.13 | 0.667 | 0.976 | 1048 | 0.970 |
| 16 | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 | 2160 | 0.968 |
| 24 | 875.14 | 10.32 | 96.84 | 1.109 | 2.098 | 3210 | 0.972 |
| 32 | 1063.75 | 10.68 | 93.65 | 2.631 | 7.490 | 3831 | 0.972 |

A good run has 0 errors, `decode launches queued at depth 2`, 0 experts dropped, and throughput, TPOT p50 and
interactivity p50 within a few percent of these. TTFT mean and p90 move between hours of the same configuration (the
published re-test of a clean clone: c16 TTFT p90 1.435 s against 1.628 s of the measured hour), so compare TTFT with
±25 %. At concurrency 32 the decode's 16 slots are full and requests wait for a slot: that wait sets the TTFT there.
Our points were measured before the parser flags were added to the launch commands; the flags do not change the
prompt or the generated tokens (results/README.md, section 6). A clean-room run of this README from Step 1, with the
flags, measured c16 within 1.3 % of the row above on every metric of the table (results/README.md, section 2).

All four points, about 6.5 hours (each point starts its own fresh pair):

```bash
nohup bash -c 'for c in 16 32 8 24; do bash scripts/run_agentx_point.sh $c; done' > /mnt/nvme/dsv41/logs/agentx_all.log 2>&1 &
```

- While a point runs, run nothing heavy on either node (downloads, store builds, compiles, other benchmarks).
- `bash scripts/run_agentx_point.sh 16 300` runs a 5-minute trial point (the client then needs `--unsafe-override`,
  which the script adds for durations under 900 s).
- Each point writes about 8 GB (`aiperf_artifacts/server_metrics_export.json`) under
  `/mnt/nvme/dsv41/results/agentx/<tag>/`.
- **After benchmarking, restart the pair with real acceptance before serving**: `bash scripts/start_pd.sh serve`.

## Accuracy (optional)

GSM8K (1,319), MMLU-Pro (1,000, seed 0) and AIME 2025 (30, greedy, then ×8 sampled) through the balancer with the
plugin's `tools/dsv41/evals/evals_pd.sh`, on a pair with real acceptance (Step 6), about 22 minutes. **Decode node**:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
/mnt/nvme/dsv41/venv/bin/python scripts/build_evaldata.py /mnt/nvme/dsv41/evaldata && md5sum /mnt/nvme/dsv41/evaldata/*
cd /mnt/nvme/dsv41/src/sglang-neuron/tools/dsv41
PY=/mnt/nvme/dsv41/venv/bin/python bash evals/evals_pd.sh /mnt/nvme/dsv41/results/evals
```

Ours (1214): GSM8K 96.89, MMLU-Pro 84.40, AIME greedy 73.33, AIME ×8 72.08. Published for the original model on this
build: GSM8K 97.12, MMLU-Pro 85.40, AIME ×8 pooled 74.03. The MMLU-Pro questions need not be the same as the published
ones, and AIME varies between runs. Expected md5 of the data and details: [results/README.md, section 5](results/README.md#5-accuracy-1214).

## Layer 1: images, Messages and Responses

Layer 1 is six patches on the plugin commit ([patches/layer1](patches/layer1/README.md)). It adds:

- **Image input**, optional and off by default: OpenAI `image_url` parts, Anthropic `image` blocks, Responses
  `input_image` parts and `/generate` with `image_data`. The image preprocessing runs on the CPU in both nodes'
  tokenizers, the ViT and the aligner on the prefill node's NeuronCores. Two image requests are computed together in
  the prefill's first-token step, as two text requests already are.
- **Anthropic Messages and OpenAI Responses**: `/v1/messages` (and `/v1/messages/count_tokens`) and `/v1/responses`
  through the same balancer, on as soon as the patches are applied. The balancer passes each request to SGLang's own
  handler for the protocol on both nodes, adding the same disaggregation fields as for chat; SGLang turns the request
  into a chat prompt with the same encoder, so the prompt, the parsing of thinking and tool calls and the event
  formats are those of SGLang on GPUs. Clients that speak only one of these protocols (the `anthropic` and `openai`
  SDKs, coding agents that use the Anthropic protocol) can use the deployment directly.
- **Changes for every request**: the prefill checks the first-token logits before sampling, and a NaN or inf fails
  that request with HTTP 5xx while the server keeps serving; validation errors no longer carry server file paths or
  the routing fields the balancer adds; with images on, image URLs other than data URLs are refused in front of the
  chat renderer with one message.

With images off, text requests compute the same tokens as on layer 0 and the start compiles the same device programs
(prefill 69, decode 18 on empty caches); the two APIs add no device program.

### Apply the patches

After [Step 3](#step-3-install-the-software) and [Step 4](#step-4-ssh-between-the-nodes-and-pdenv), or on a running
layer-0 deployment. **Decode node**: stop the pair if it runs (`bash scripts/stop_pd.sh`). **Both nodes**:

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && git pull
bash scripts/apply_patches.sh layer1     # API_ON ... (md5 ...), then APPLY_OK layer1 (tree 6b4bf48c...)
```

[scripts/apply_patches.sh](scripts/apply_patches.sh) checks that the checkout is on layer 0 and unmodified, creates
the local branch `tutorial/layer1`, applies the patches with `git am` and checks the resulting tree. Then it runs
[scripts/set_api.sh](scripts/set_api.sh) `on`, which the two APIs need:

- SGLang's Responses code imports names that are in `openai` 2.8.0 (the version SGLang pins), while the plugin's venv
  script installs 2.6.1; without 2.8.0 SGLang skips the API at start (log line `OpenAI Responses API (/v1/responses)
  disabled: ... ImportError ...`). `set_api.sh on` downloads the openai 2.8.0 wheel once, refuses it unless its
  sha256 is `OPENAI_WHEEL_SHA256` of [config/versions.env](config/versions.env) (the value PyPI publishes), installs
  it with `--no-deps --no-index --require-hashes` into a staging directory, checks every file against the wheel's file
  list and only then renames the directory to `/mnt/nvme/dsv41/openai_pkg`. The serving venv is not changed.
- It writes two lines into `pd.env`:

  ```bash
  DSV41_EXTRA_PYTHONPATH=/mnt/nvme/dsv41/openai_pkg   # the servers import openai 2.8.0 from here
  DSV41_API_RESPONSES_GUARD=1                         # a 16 MiB limit on reasoning.encrypted_content per request
  ```

  The plugin's `node_env.sh` adds `DSV41_EXTRA_PYTHONPATH` to the servers' import path, so only processes started
  through the plugin's scripts see the package. SGLang decompresses `reasoning.encrypted_content` of a Responses
  request without a size limit; with the second line the nodes stop at 16 MiB per request.
- The md5 of `pd.env` that it prints must be the same on both nodes.

**Decode node**: start the pair as in Step 6 (`nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &`), then check
the decode log (on the prefill node the same in `/mnt/nvme/dsv41/prefill/logs/pf_serve.log`):

```bash
grep -c 'API_RESPONSES_GUARD on' /mnt/nvme/dsv41/decode/logs/dec_serve.log                 # 1 or more
grep -c 'Responses API (/v1/responses) disabled' /mnt/nvme/dsv41/decode/logs/dec_serve.log  # 0
```

The prefill saves each request whose first-token logits are not finite under `DSV41_PF_NONFINITE_DIR` (default
`/mnt/nvme/dsv41/prefill/nonfinite`): the prompt token ids, the logits and the call's facts, no image pixels, at most
32 cases a process. The files can be deleted at any time; `DSV41_PF_NONFINITE_DIR=off` in `pd.env` keeps only the log
line `DSV41_NONFINITE_LOGITS`.

### Images on or off

Layer 1 serves text only until images are switched on:

- **Images off** (after `apply_patches.sh layer1`, or `set_vision.sh off`): no image module is loaded; a chat message
  with an `image_url` part returns 400; text requests as on layer 0, plus the two APIs.
- **Images on**: **both nodes**, pair stopped:

  ```bash
  bash scripts/set_vision.sh on      # VISION_ON ... (md5 ...): the same md5 on both nodes
  ```

  [scripts/set_vision.sh](scripts/set_vision.sh) writes `DSV41_VL=1`, `DSV41_BAL_FETCH_IMAGES=1` (the balancer
  downloads `http(s)` image URLs once and inlines them), the launch flags `--enable-multimodal
  --image-processor-backend pil --limit-mm-data-per-request {"image":64}` in `EXTRA`, and
  `SGLANG_WARMUP_TIMEOUT=3600`. Then start the pair as in Step 6. The first start on empty compile caches took 26.3
  minutes to `FRESH_PD_READY` (up to 36 minutes in other runs) and a restart 15.5 minutes; SGLang's default warm-up
  limit of 1800 s would stop the prefill, hence the last setting. The start log shows `VL_TOKCHECK prefill <digest>`
  and `VL_TOKCHECK decode <digest>` (equal), then `VL_STARTUP_TTFT large|medium|small <seconds>`.

A request with an image (`U`, `M` as in Step 7):

```bash
IMG=$(base64 -w0 /path/to/picture.jpg)
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 256,
  "messages": [{"role": "user", "content": [
    {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,'$IMG'"}},
    {"type": "text", "text": "What is in this picture? Answer in one sentence."}]}]}'
```

- An `https://` URL in `image_url.url` also works through the balancer, which downloads it. Other sources (`file://`,
  `ftp://`, a local path) are refused with 400 `only inline images are accepted in chat, messages and responses
  requests (...)`.
- Several images in one message, images in earlier turns, thinking and tool calls work together with images. Native
  `/generate`: `"image_data": ["<data URL or base64>"]` and one `<｜deepseek_image｜>` placeholder per image in the
  prompt text.
- Limits per image and per request: [patches/layer1/README.md, Request limits](patches/layer1/README.md#request-limits).

### Anthropic Messages (`/v1/messages`)

The examples use `U` and `M` from Step 7. The SDK examples run in a venv with both SDKs
(`~/openai-venv/bin/pip install anthropic openai`; tested with the anthropic SDK 2.25.0 and the openai SDK 3.76.1).

**A message** (`max_tokens` is required; add `"stream": true` to stream):

```bash
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 64, "temperature": 0,
  "messages": [{"role": "user", "content": "What is the capital of France? Answer in one word."}]}'
```

Measured: one `text` block `Paris`, `stop_reason` `end_turn`, `usage.input_tokens` 16 (the prompt length of the same
question over chat). The answer is in `content` as `text` blocks; `stop_reason` is `end_turn`, `max_tokens` or
`tool_use`. Streamed, the events are `message_start`, `content_block_start` / `content_block_delta` /
`content_block_stop`, `message_delta` and `message_stop`, as from Anthropic's API; there are no `ping` events.

**Thinking** (off by default, as for chat): `"thinking": {"type": "enabled", "budget_tokens": 2048}` (the API requires
`budget_tokens` ≥ 1024; it is not enforced) or `{"type": "adaptive"}`. The reasoning comes back as a `thinking`
block before the `text` block:

```bash
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 4096, "temperature": 0,
  "thinking": {"type": "enabled", "budget_tokens": 2048},
  "messages": [{"role": "user", "content": "What is 17 + 26? Answer with just the number."}]}'
```

Measured: a `thinking` block of 37 characters, then the `text` block `43`. The `thinking` blocks have no `signature`
(SGLang leaves it out); send them back unchanged in the history. `output_config.effort` alone does not turn thinking
on; with thinking on it sets the effort tier.

**Tools** (Anthropic format: `input_schema`; several calls in one turn are several `tool_use` blocks):

```bash
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 1024, "temperature": 0,
  "messages": [{"role": "user", "content": "What is the weather in Beijing and in Shanghai right now, and what time is it in Tokyo? Use the tools; call them all at once."}],
  "tools": [
    {"name": "get_weather", "description": "Get the current weather of a city.",
     "input_schema": {"type": "object", "properties": {"city": {"type": "string"}, "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}}, "required": ["city"]}},
    {"name": "get_local_time", "description": "Get the current local time of a city.",
     "input_schema": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}]}'
```

Measured: three `tool_use` blocks (`get_weather` twice, `get_local_time`), `stop_reason` `tool_use`. Send the next
turn with the assistant message holding all its content blocks unchanged (`thinking`, `tool_use`), then a user
message with one `tool_result` block per `tool_use` (`tool_use_id`, `content` as a string); measured, the next answer
used all three results. An agent loop with thinking on and two tool calls that each need the previous result ended
after three turns with a final answer, the earlier `thinking` blocks sent back each turn.

**Images** (images on): an `image` block with a `base64` source, or a `url` source that the balancer downloads:

```bash
IMG=$(base64 -w0 /path/to/picture.jpg)
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 256,
  "messages": [{"role": "user", "content": [
    {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "'$IMG'"}},
    {"type": "text", "text": "What is in this picture? Answer in one sentence."}]}]}'
```

Images inside a user message's `tool_result` work too. Images in places where SGLang would drop them (in `system`, in
a system message, in an assistant message's `tool_result`, nested deeper, a `file` source) are refused with 400
`image not deliverable: <where>`.

**Python** (`anthropic`; this SDK version has no `temperature` argument, so it goes into `extra_body`):

```python
import anthropic

client = anthropic.Anthropic(base_url="http://127.0.0.1:8000", api_key="EMPTY")   # the servers check no key
m = client.messages.create(
    model="deepseek-ai/DeepSeek-V4.1-Flash", max_tokens=4096, extra_body={"temperature": 0},
    thinking={"type": "enabled", "budget_tokens": 2048},
    messages=[{"role": "user", "content": "What is 17 + 26? Answer with just the number."}])
for block in m.content:
    print(block.type, block.thinking if block.type == "thinking" else block.text)

with client.messages.stream(model="deepseek-ai/DeepSeek-V4.1-Flash", max_tokens=64,
                            messages=[{"role": "user", "content": "Name three rivers in China."}]) as stream:
    for text in stream.text_stream:
        print(text, end="", flush=True)
```

`/v1/messages/count_tokens` returns `{"input_tokens": N}` for the same body without `max_tokens`; in the four cases
we checked, N was the chat prompt length of the same conversation.

### OpenAI Responses (`/v1/responses`)

**A response** (`input` is a string or a list of items; add `"stream": true` to stream):

```bash
curl -s $U/v1/responses -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_output_tokens": 66,
  "temperature": 0, "input": "What is the capital of France? Answer in one word."}'
```

Measured: `status` `completed`, one `message` item whose `output_text` is `Paris`, `usage.input_tokens` 16. The
answer is the `output_text` of the `message` item in `output`; `status` is `completed`, `incomplete` (output limit
reached) or `failed`. `max_output_tokens` counts two tokens more than chat's `max_tokens` (66 here allows 64
generated tokens). Streamed, `response.created` and `response.in_progress` come first, then the events of each
output item, then `response.completed`. The `model` field must be `deepseek-ai/DeepSeek-V4.1-Flash` or left out
(another name returns 404).

**Reasoning**: a `reasoning` object turns thinking on (`effort` defaults to `medium`, the server's 75; `"effort":
"none"` keeps it off). The reasoning comes back as a `reasoning` item before the `message` item, its text in
`content[].text` (type `reasoning_text`), also in `summary` when `"summary": "auto"` is asked:

```bash
curl -s $U/v1/responses -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_output_tokens": 4096,
  "temperature": 0, "reasoning": {"effort": "high"}, "input": "What is 17 + 26? Answer with just the number."}'
```

Measured: a `reasoning` item of 37 characters, then the `message` item `43`.

**Function tools** (Responses format: `name` and `parameters` at the top level of each tool):

```bash
curl -s $U/v1/responses -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_output_tokens": 1026,
  "temperature": 0,
  "input": "What is the weather in Beijing and in Shanghai right now, and what time is it in Tokyo? Use the tools; call them all at once.",
  "tools": [
    {"type": "function", "name": "get_weather", "description": "Get the current weather of a city.",
     "parameters": {"type": "object", "properties": {"city": {"type": "string"}, "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}}, "required": ["city"]}},
    {"type": "function", "name": "get_local_time", "description": "Get the current local time of a city.",
     "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}]}'
```

Measured: three `function_call` items (`get_weather` twice, `get_local_time`) and no `message` item. With tools in
the request, SGLang holds back the answer text until a tool call appears or the response ends (streamed, the text
then arrives at once, not token by token).

**Multi-turn without server state**: the server stores nothing (`store` is accepted and ignored;
`previous_response_id` and `background` return 400, and so do `GET /v1/responses/{id}` and its `cancel`, with
`Response store is disabled. ...`). Send the whole conversation every turn: the earlier `input` items, the `output`
items of the last response as they came (`reasoning`, `function_call`, `message`), then one `{"type":
"function_call_output", "call_id": "<the call's call_id>", "output": "<result as a string>"}` per call. Measured: the
tool conversation above, replayed this way with the three results, ended `completed` with an answer from all three.

**Images** (images on): an `input_image` part with `image_url` as a data URL or an `http(s)` URL that the balancer
downloads:

```bash
curl -s $U/v1/responses -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_output_tokens": 258,
  "input": [{"type": "message", "role": "user", "content": [
    {"type": "input_image", "image_url": "data:image/jpeg;base64,'$IMG'"},
    {"type": "input_text", "text": "What is in this picture? Answer in one sentence."}]}]}'
```

An `input_image` with only a `file_id`, or an image in a `system` or `developer` message or in a tool output, is
refused with 400 `image not deliverable: <where>`.

**Python** (`openai`):

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8000/v1", api_key="EMPTY")   # the servers check no key
r = client.responses.create(
    model="deepseek-ai/DeepSeek-V4.1-Flash", max_output_tokens=4096, temperature=0,
    reasoning={"effort": "high"}, input="What is 17 + 26? Answer with just the number.")
print([item.type for item in r.output])   # ['reasoning', 'message']
print(r.output_text)

stream = client.responses.create(model="deepseek-ai/DeepSeek-V4.1-Flash", max_output_tokens=66, stream=True,
                                 input="Name three rivers in China.")
for event in stream:
    if event.type == "response.output_text.delta":
        print(event.delta, end="", flush=True)
```

### Behaviour compared with chat

The defaults are SGLang's, the same as on GPUs; this deployment changes none of them.

| | chat | messages | responses |
|---|---|---|---|
| thinking when nothing is set | off | off | off |
| turn thinking on | `chat_template_kwargs.thinking: true`, or any `reasoning_effort` other than `none` | `thinking.type: enabled` (`budget_tokens` ≥ 1024, not enforced) or `adaptive` | a `reasoning` object (`effort` default `medium` = 75) |
| effort without turning thinking on | top-level `reasoning_effort` turns thinking on | `output_config.effort` does **not** turn thinking on and is not rendered | `reasoning.effort` turns thinking on |
| output limit | `max_tokens` / `max_completion_tokens`, optional | `max_tokens`, required | `max_output_tokens` − 2, optional |
| temperature when not set | 1.0 (1214 has no `generation_config.json`) | 1.0 | 0.7 |
| model name | not checked | not checked; echoed | `deepseek-ai/DeepSeek-V4.1-Flash` or left out; otherwise 404 |
| API key | none on this deployment; with `--api-key` only `Authorization: Bearer` | the same; `x-api-key` is neither checked nor forwarded | the same |
| server-side state | none | none | none (`store` ignored; `previous_response_id`, `background` 400) |
| stop reason | `stop` / `length` / `tool_calls` | `end_turn` / `max_tokens` / `tool_use`; a matched `stop_sequences` entry reports `end_turn` | `completed` / `incomplete` / `failed` |
| last message from the assistant | rendered as a user turn (without `continue_final_message`) | the same: not Anthropic's prefill continuation | the same |
| streaming with tools | token by token | token by token | answer text held until a tool call or the end |

### Measured impact

AgentX c16, 3600 s, benchmark mode (as Step 9), text-only traffic:

| Configuration | Output tok/s | TPOT p50 (ms) | Interactivity p50 | TTFT mean (s) | TTFT p90 (s) | Client errors |
|---|---:|---:|---:|---:|---:|---:|
| Layer 0, no parser flags (the table of Step 9) | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 | 0 |
| Layer 0 with the parser flags | 569.27 | 9.82 | 101.81 | 0.883 | 1.566 | 1 |
| Layer 1, images off | 568.12 | 9.85 | 101.48 | 0.874 | 1.519 | 3 |
| Layer 1, images on | 567.87 | 9.82 | 101.84 | 0.887 | 1.578 | 0 |
| Layer 1, images on, without the openai 2.8.0 directory | 567.72 | 9.82 | 101.77 | 0.886 | 1.563 | 1 |

The client errors are warm-up requests with an empty one-token answer ([Limitations](#limitations)). Image requests
(one new image and a short question, through the balancer; the text requests have the same prompt length):

| | Large 1302×1302 (994 image tokens) | Medium 1024×768 (496) | Small 544×544 (184) |
|---|---:|---:|---:|
| TTFT p50 at concurrency 1, image / text (s) | 0.503 / 0.303 | 0.428 / 0.292 | 0.384 / 0.283 |
| Requests/s at concurrency 16, image / text (64 output tokens) | 3.80 / 4.64 (0.82) | 4.22 / 4.82 (0.88) | 4.54 / 5.09 (0.89) |
| TPOT p50 at concurrency 16, image / text (ms) | 15.1 / 12.4 | 15.1 / 12.2 | 15.6 / 12.3 |
| TTFT p90 at concurrency 16, image / text (s) | 3.27 / 2.80 | 2.95 / 2.71 | 2.65 / 2.53 |

- Accuracy with images on (200-question subsets, no thinking, greedy): DocVQA ANLS 0.964 (0.037 without the images),
  MMMU-Pro 0.585 (0.355 without the images; 0.77 with thinking); GSM8K 1279 of 1319.
- The two APIs at concurrency 1 against chat: TTFT median 0.295 s (messages) and 0.294 s (responses) against 0.294 s,
  decode speed median 64.5 and 64.3 tok/s against 64.2; GSM8K (1,319) 1274 over chat, 1276 over messages, 1277 over
  responses.
- All measurements: [results/README.md, section 9](results/README.md#9-layer-1).

### Switch off or go back

| Goal | Both nodes | Then |
|---|---|---|
| Text only, layer-1 code | `bash scripts/set_vision.sh off` | restart the pair |
| Layer-1 code without `/v1/responses` | `bash scripts/set_api.sh off` (removes the two lines; the directory moves to `openai_pkg.off`) | restart the pair |
| Back to layer 0 | `bash scripts/set_vision.sh off && bash scripts/apply_patches.sh --revert` (`--revert` runs `set_api.sh off` itself) | restart the pair (the programs compile again) |
| Check the layer | `bash scripts/apply_patches.sh --status` | |

What the patches change, the request limits, the verification, all measurements and the limitations:
[patches/layer1/README.md](patches/layer1/README.md).

## Stopping, restarting, recovery

| Situation | What to do (decode node unless noted) |
|---|---|
| Stop the pair | `bash scripts/stop_pd.sh` (retries until the prefill's 64 ranks have exited) |
| Restart the same configuration | `bash scripts/start_pd.sh <tag>`; 10.5-12.5 minutes from the compile caches |
| Switch between serving and benchmark mode | `bash scripts/start_pd.sh serve` (real acceptance) / `AL=3.51 bash scripts/start_pd.sh <tag>` (`run_agentx_point.sh` does this itself) |
| The prefill server exits (engine fault, device timeout) | the plugin's restart loop starts it again (8-12 minutes of warm-up); requests in flight fail. Check `PD_PREFILL_EXIT` in `pf_<tag>.log` |
| Instance rebooted | the RAID is not mounted: `bash scripts/setup_host.sh` on both nodes (re-assembles and mounts), then `bash scripts/start_pd.sh <tag>` |
| Instance stopped and started, or replaced (for example at the end of a Capacity Block) | instance storage is erased: repeat Steps 1-6 on the new node (the first start compiles again) |

Changing `DSV41_ROOT` or the checkout path makes every program compile again (the compile-cache keys include source
paths).

## Limitations

- **Image input needs layer 1 with images on** ([Layer 1](#layer-1-images-messages-and-responses)). On layer 0, and
  on layer 1 with images off, a chat message with an `image_url` part returns HTTP 400 ("Model only supports text
  input"), and the native `/generate` endpoint accepts `image_data` and returns 200 but **drops the image silently**
  (the output and the prompt token count are the same as without the image). With images on, both use the image.
- **Image input** ([details](patches/layer1/README.md#known-limitations)): at concurrency 16 with every request
  carrying an image, throughput is 0.82-0.89 of text requests of the same length and TPOT 22-27 % higher (image
  answers have a lower speculative acceptance length, 2.53 against 2.94-3.18 for text, a property of the model); with
  one image request every 5 s next to AgentX c16, TTFT p90 rose from 1.563 s to 1.746 s (1.563 s is the row "Layer 1,
  images on, without the openai 2.8.0 directory" in [Measured impact](#measured-impact), the configuration of that
  run); with images on the prefill
  uses 23.0-23.4 GiB of the 24 GiB of each logical core (less than the 1 GiB of headroom we aim for; no test ran out
  of memory); a start on empty compile caches takes 26-36 minutes (`set_vision.sh on` sets
  `SGLANG_WARMUP_TIMEOUT=3600`); inline images only at the nodes (`http(s)` URLs are fetched by the balancer, public
  addresses only); at most 64 images and 128,000,000 pixels a request. Video and audio are outside the model: the
  model itself takes only text and image input (the 1214 model card's task type is image-text-to-text; its
  configuration and chat template have only an image placeholder).
- **NaN/inf logits at first-token sampling** were seen twice in our tests, with no known cause; replays of the same
  traffic did not reproduce them. On layer 1 the prefill checks the logits before it samples: such a request fails
  with HTTP 5xx (two requests computed together both fail), the server keeps serving, and the case is saved under
  `DSV41_PF_NONFINITE_DIR` (default `/mnt/nvme/dsv41/prefill/nonfinite`; see [Layer 1](#layer-1-images-messages-and-responses)).
  Clients should retry on 5xx. Layer 0 has no such check: the same event stops the prefill's scheduler (about 3
  minutes until it served again in our tests, and 5,079 requests answered HTTP 502).
- With the parser flags of Step 4, an answer whose only generated token is `</think>`, the first part of a multi-byte
  character or `\n\n` comes back empty (no `content`, no `reasoning_content`, `finish_reason` `length`), with thinking
  on or off, streamed or not; SGLang on GPUs answers the same way. Benchmark clients such as aiperf count it as an
  error: 0-3 warm-up requests of each AgentX hour with the flags. A client that asks for very few tokens should treat
  an empty answer with `finish_reason: "length"` as cut off and ask again with a larger `max_tokens`.
- **Strict validation in newer SDKs fails** on some answers, as with SGLang on GPUs: the openai SDK 3.76.1's
  `ChatCompletion.model_validate` on a non-streamed chat answer (SGLang's `metadata.weight_versions` is a list; its
  `model_dump()` prints a serializer warning), and the anthropic SDK 2.25.0's `Message.model_validate` on a
  non-streamed Messages answer with thinking on (the `thinking` block has no `signature`). The usual SDK calls
  (`create`, streaming, reading the fields, `model_dump()`) work: 8 such uses raised no error and lost no field.
- **No structured output / JSON mode**: `response_format` with a JSON schema returns 400 ("constrained generation ...
  not applied by the Neuron device sampler"), and so do `tool_choice: "required"` and a named function in
  `tool_choice`. `tool_choice: "auto"` (the default) works. On layer 1 the same holds for `/v1/messages`
  (`output_config.format`, `tool_choice` `any` or `tool`) and `/v1/responses` (`text.format`, `tool_choice`
  `required` or a function). A client-side way: [Structured output (client side)](#structured-output-client-side).
- `parallel_tool_calls: false` is not enforced. An assistant message with an empty `"tool_calls": []` in the history
  returns 400: leave the field out instead.
- **Sampling parameters**: `temperature`, `top_p`, `top_k` up to 256, `min_p`, `seed` and `stop` work;
  `presence_penalty`, `frequency_penalty`, `repetition_penalty`, `logit_bias`, `n` > 1, `top_logprobs` and `top_k`
  above 256 return 400.
- `reasoning_effort` as a top-level integer returns 400 (use a float, a tier name, or the integer in
  `chat_template_kwargs` together with `thinking: true`). `chat_template_kwargs.enable_thinking` is ignored.
- **16 concurrent decoding requests** per decode node (16 slots); more requests wait for a free slot, which shows as
  TTFT.
- **1 prefill + 1 decode only**: other layouts (more nodes, one node) are not covered by this tutorial.
- Through the balancer: `/v1/chat/completions`, `/generate` and `/v1/models` were tested on both layers;
  `/v1/messages`, `/v1/messages/count_tokens` and `/v1/responses` need layer 1
  ([Layer 1](#layer-1-images-messages-and-responses)).
- **Messages and Responses** ([details](patches/layer1/README.md#known-limitations)):
  - Defaults and behaviour that differ from chat (all as in SGLang on GPUs): see
    [Behaviour compared with chat](#behaviour-compared-with-chat). Anthropic's `tool_result.is_error` is not passed
    to the model; `count_tokens` counts each image as one token.
  - Images that SGLang would drop silently (in `system`, in system or developer messages, in an assistant message's
    `tool_result`, in tool outputs, nested deeper, without a URL or data) are refused with 400 `image not deliverable:
    <where>`. SGLang on GPUs drops them without an error.
  - No server-side Responses state: `previous_response_id`, `background`, `GET /v1/responses/{id}` and `cancel`
    return 400 (SGLang keeps no response store in PD mode).
  - `reasoning.encrypted_content` is decompressed up to 16 MiB per request (`DSV41_API_RESPONSES_GUARD=1`; SGLang
    has no limit). This is a product limit, not a bound derived from the context length. Over it the request returns
    400 `reasoning.encrypted_content decodes to more than 16777216 bytes in one request`, a streamed request too
    (as JSON, before any event). An `encrypted_content` with SGLang's prefix that does not decompress fails the whole
    request with 400 `invalid reasoning.encrypted_content compression ...` (measured: `... Error -3 while
    decompressing data: incorrect data check`); SGLang on GPUs skips that item. Blobs that the server produced and
    the client sends back unchanged are not affected.
  - A streamed Responses request that ends with `response.failed` is not retried by the balancer. Measured: a
    streamed request that the nodes refuse (a `text.format` they do not support, an inline image that fails the
    image checks) answers HTTP 200 with `response.created`, `response.in_progress`, `response.failed`; one with an
    image URL that the balancer refuses answers HTTP 400 with a JSON body, not an event stream.
- With real acceptance the decode runs at depth 1; the queued launches of the benchmark mode (depth 2) need synthetic
  acceptance (plugin README, "Decode v2", "Known issues").
- A request's output depends on the other requests decoded in the same step (they take part in the expert selection),
  so greedy output repeats only for an identical batch (plugin README, "Known issues").
- The server registers the name `deepseek-ai/DeepSeek-V4.1-Flash` for the 1214 weights.
- The weights, stores, weight cache and compile caches live on instance storage; a replaced instance rebuilds them.

## Future work

- **Image answers decode more slowly** (TPOT 22-27 % above text at concurrency 16): their speculative acceptance
  length is lower. Reading the code, the draft layers get the same input at image positions as in the official
  reference and in SGLang on GPUs, so we count it as a property of the model; a numeric comparison against the
  reference would settle it.
- **The slower tail in mixed traffic**: with one image request every 5 s added to AgentX c16 text traffic, the time to
  first token of the slowest 10 % of text requests (TTFT p90) rose from 1.563 s to 1.746 s (1.563 s is the row "Layer 1,
  images on, without the openai 2.8.0 directory" in [Measured impact](#measured-impact)). Image requests take prefill
  time, so the text requests behind them wait longer; our diagnosis could not tell whether the image computation itself
  or the order in which the prefill takes requests matters more. The next step is to look at how the prefill orders
  image and text requests.
- **Prefill memory with images on** (23.0-23.4 GiB of 24 GiB per logical core): fewer buckets for the batched image
  programs, or a switch that computes image requests one at a time again; either needs the image throughput and the
  memory measured again.
- **The cause of the NaN/inf first-token logits**: the saved case does not record where the request's cached prefix
  came from (host tier or device, its length, the call's chunk plan); with that, the next case could be told apart
  from the replays that stayed finite.
- **Error cleanup on very large request bodies**: a malformed request gets an HTTP 400 whose text repeats part of the
  request, and the node removes internal addresses and similar details from that text before answering. The cleanup
  takes time in proportion to the text (about 0.2 s per MiB, measured), and it runs on the same thread that takes in
  the other requests, so those wait meanwhile; they do not fail. Valid requests never go through it, and requests over
  192 MiB are refused at the door. Moving the cleanup to its own thread keeps it from delaying other requests.
- Not planned: the empty one-token answers and the strict-validation errors of newer SDKs are SGLang's behaviour on
  GPUs too; changing them would make this deployment answer differently from SGLang.

Each change will be measured again on the changed code with the same acceptance rules.

## Before production

This tutorial stops at a working, benchmarked deployment. Before production traffic, add in your own environment:

- log rotation and retention for the server logs under `prefill/logs` and `decode/logs`;
- process supervision with automatic restart (the prefill has a restart loop; the decode and the balancer have none);
- authentication, access control and TLS in front of the balancer (the servers listen on `0.0.0.0` without an API
  key; only the security group limits access);
- health checks and alerting (`/health` on `:30000`, `:30001` and `:8000`);
- monitoring (both servers expose Prometheus metrics on `/metrics`).

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `install_clean.sh` hashes differ from `dsv41cp 9f683e0e ...` | the hashes are computed over a sorted file list and depend on the locale; run it with `LC_ALL=C` (`setup_node.sh` does) |
| First start fails on both nodes with `Compilation error ... posix_spawn failed: No such file or directory` | torch-neuronx cannot find `neuronx-cc`: the SDK venv's `bin` must be on `PATH` in `NEURON_ENV` (`env.sh` from `setup_node.sh` has it) |
| Decode fails at start with `FileNotFoundError: .../engram_token_map.npy` | the decode reads the token map from `$DSV41_STORE`; `prepare_node.sh decode` copies it there |
| Decode fails at start with `Failed to allocate HOST memory` | page cache left by the store build: `sync; echo 1 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory` |
| Prefill fails at start in the NIXL / PD hand-off setup | the venv has the `+cpu` torch: `torch.version.cuda` must be 13.0 (`setup_node.sh` checks it) |
| `stop_pd.sh` prints `force-killing 64` / `left: N` | the prefill's ranks were still exiting; `scripts/stop_pd.sh` retries, wait and run it again |
| AgentX fails with `CAPACITY: This parser can't support a document that big` | pyarrow 27 in the client venv; rebuild it with `scripts/setup_agentx.sh` after removing `agentx/runtime-*/venv` |
| `tool_calls` empty and `<｜DSML｜...` text in `content`, or `</think>` in `content` | the parser flags are missing: check `EXTRA` in `pd.env` and `tool_call_parser` in `curl <server>/server_info` |
| `check_host.sh`: `DSV41_PD_ENV (login shell)` is not `unset`, or a script reports paths outside `DSV41_ROOT` | `DSV41_PD_ENV` is set in root's environment or `~/.profile` (from an earlier plugin setup): the plugin's scripts then read that file, also in the remote commands of `pd_remote.sh` (login shells). Remove it on both nodes |
| `PD_ENV_FAILED ...` | `pd.env` is missing, does not source, or a value is missing: run `scripts/write_pd_env.sh` again |
| `BUSY <n>` when starting | a server already runs on the node: `bash scripts/stop_pd.sh` |
| `Host key verification failed` or `Permission denied` from `pd_remote.sh` | Step 4: authorize the key on both nodes, then `scripts/setup_ssh.sh check` |
| The KV hand-off fails (`Decode transfer failed`) while ping works | the security group lacks the self-referencing outbound rule (Prerequisites) |
| Every program compiles again on a restart | the checkout path changed (cache keys include source paths), or a different `DSV41_ROOT` |
| `deep C-states (C1E/C6+) disabled on 0 cpu states: POLL C1` in the logs | normal on this kernel: the instance exposes no deeper idle state |
| `/v1/responses` does not work, and the server logs have `OpenAI Responses API (/v1/responses) disabled` (and `API_RESPONSES_GUARD skipped (...)`) | the servers do not import openai 2.8.0: run `bash scripts/set_api.sh on` on both nodes, then restart the pair. Running `write_pd_env.sh` again removes the two lines it writes |
| With images on, the first start on empty caches stops during the prefill's warm-up | SGLang's warm-up limit (1800 s by default) is shorter than that start: `pd.env` needs `SGLANG_WARMUP_TIMEOUT=3600`, which `set_vision.sh on` writes |
| A request fails with HTTP 5xx and the prefill log has a `DSV41_NONFINITE_LOGITS` line | the first-token logits were NaN or inf; only that request failed (both, when two were computed together), and the case is saved under `DSV41_PF_NONFINITE_DIR`. Retry the request |

## Repository layout

| Path | Content |
|---|---|
| [README.md](README.md), [README.zh-CN.md](README.zh-CN.md) | this tutorial (English, Chinese) |
| [config/versions.env](config/versions.env) | every pinned version and commit, the expected hashes |
| [config/model.lock.json](config/model.lock.json) | the 85 files of the pinned checkpoint revision with sizes and hashes (from Hugging Face) |
| [config/user-data.sh](config/user-data.sh) | EC2 user-data: RAID0 on `/mnt/nvme`, `vm.max_map_count` |
| [scripts/common.sh](scripts/common.sh) | the directory layout under `DSV41_ROOT` |
| [scripts/setup_host.sh](scripts/setup_host.sh), [check_host.sh](scripts/check_host.sh) | host setup; read-only host check |
| [scripts/download_model.sh](scripts/download_model.sh), [verify_model.py](scripts/verify_model.py) | weights download and check |
| [scripts/setup_node.sh](scripts/setup_node.sh) | the serving software |
| [scripts/setup_ssh.sh](scripts/setup_ssh.sh), [write_pd_env.sh](scripts/write_pd_env.sh) | root SSH from the driver; the plugin's `pd.env` |
| [scripts/prepare_node.sh](scripts/prepare_node.sh) | token map, decode stores, chat template |
| [scripts/start_pd.sh](scripts/start_pd.sh), [stop_pd.sh](scripts/stop_pd.sh) | start / stop the pair (driver) |
| [scripts/smoke.py](scripts/smoke.py), [data/gsm8k_test_first5.json](data/gsm8k_test_first5.json) | smoke test |
| [scripts/setup_agentx.sh](scripts/setup_agentx.sh), [run_agentx_point.sh](scripts/run_agentx_point.sh), [summarize_agentx.py](scripts/summarize_agentx.py) | AgentX benchmark |
| [scripts/build_evaldata.py](scripts/build_evaldata.py) | accuracy data for the plugin's `evals_pd.sh` |
| [patches/layer1/](patches/layer1/README.md) | layer 1: 6 patches on `6b157ec`, `series`, `layer.env` (base and result trees), description |
| [scripts/apply_patches.sh](scripts/apply_patches.sh), [set_vision.sh](scripts/set_vision.sh), [set_api.sh](scripts/set_api.sh) | put the plugin checkout on a layer; switch image input, or the openai 2.8.0 directory and the Responses limit, on or off in `pd.env` |
| [scripts/structured_output_example.py](scripts/structured_output_example.py) | structured output on the client side (Step 7) |
| [CHANGELOG.md](CHANGELOG.md) | the layers and their changes |
| [requirements/](requirements/) | package lists of the serving venv and of the benchmark client as measured (reference) |
| [results/](results/) | our measurements: AgentX (1214 and the original model), accuracy, API checks, times, layer 1 |
| [deploy/eks/](deploy/eks/README.md) | deployment on Amazon EKS: guide, scripts, manifests, image build, validation checks |
| [NOTICE](NOTICE), [PROVENANCE.md](PROVENANCE.md), [LICENSE](LICENSE) | origin of the content, third-party sources, license |

## Related resources

- [qingzwang/sglang-neuron, tools/dsv41/README.md at 6b157ec](https://github.com/qingzwang/sglang-neuron/blob/6b157ecca309b68fd8ff14f02eec9066b4a59a3d/tools/dsv41/README.md):
  the source of this tutorial: design, release switches, tests, expected numbers, known issues
- [deepseek-ai/DeepSeek-V4.1-Flash-1214 on Hugging Face](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214)
- [sgl-project/sglang](https://github.com/sgl-project/sglang), [sgl-project/sglang-neuron](https://github.com/sgl-project/sglang-neuron)
- [SemiAnalysisAI/InferenceX](https://github.com/SemiAnalysisAI/InferenceX) (AgentX)
- [Amazon EC2 Capacity Blocks for ML](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html)

## License

Apache-2.0, see [LICENSE](LICENSE). The content is our reorganization of
[qingzwang/sglang-neuron](https://github.com/qingzwang/sglang-neuron) (Apache-2.0); third-party sources are listed in
[NOTICE](NOTICE). The model weights are MIT-licensed by DeepSeek and are not included.
