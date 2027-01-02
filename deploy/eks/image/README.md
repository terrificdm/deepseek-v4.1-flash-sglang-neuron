# Serving image

The container image for the prefill, decode and balancer pods. It holds the software of the tutorial's
[Step 3](../../../README.md#step-3-install-the-software) and [layer 1](../../../README.md#apply-the-patches) on top of
the Neuron SDK 2.34.0 torch-neuronx Deep Learning Container (DLC). It holds no model weights and no node-local data,
and the build adds no credentials. Third-party packages in it bring their own test material, including a Hugging Face
CI test token in `transformers` (item 7 in [What was validated](../README.md#what-was-validated)).

| File | What it does |
|---|---|
| [Dockerfile](Dockerfile) | `FROM` the DLC by digest, copies the tutorial and runs `setup_image.sh` in four layers |
| [setup_image.sh](setup_image.sh) | the container counterpart of [scripts/setup_node.sh](../../../scripts/setup_node.sh), then `scripts/apply_patches.sh layer1` |
| [build_push.sh](build_push.sh) | builds the image from the committed files, checks it on a trn2 host, creates the ECR repository, pushes, reports the scan |
| [smoke_baremetal.sh](smoke_baremetal.sh) | runs the image as a 1P1D pair on two plain trn2 hosts with docker (optional smoke test before EKS) |

## Contents

| Item | Value |
|---|---|
| Base | `public.ecr.aws/neuron/torch-neuronx:2.14.3.1-neuronx-py314-sdk2.34.0-ubuntu26.04` at `sha256:b348b5ff5df62eba946f671e7ffd298fd0fd5ae34862529208854aeb4b5a12a8` (Ubuntu 26.04, Python 3.14) |
| Neuron packages (the DLC's) | torch-neuronx 2.14.3.1.4+c2c6277, neuronx-cc 2.29.16866.0, nki 0.8.0, runtime 2.36.8.0, collectives 2.36.0.0, tools 2.34.29.0, EFA installer 1.52.0 (libfabric 2.7.0amzn4.0): the same versions as the DLAMI of the tutorial |
| Plugin | qingzwang/sglang-neuron `6b157ec` plus `patches/layer1` (branch `tutorial/layer1`, tree `6b4bf48c`) |
| SGLang | `43881a7` |
| Serving venv | the plugin's `setup_sglang_main_env.sh` over the DLC's python, then torch 2.14.0+cu130, triton 3.8.0, py-spy 0.4.4 |
| Also | nki-library `7c9c5314` + the plugin's patch, the NIXL overlay (NIXL `075b2397` + the plugin's 9 patches, LIBFABRIC, no etcd), deepseek-recipe 0.2.0, openai 2.8.0 in `openai_pkg` (layer 1) |
| Record | `/opt/dsv41-image/versions.txt` (versions, commits, the venv's `pip freeze`) and `/opt/dsv41-image/setup_image.log` |

Neuron 2.34.1 DLCs exist. The image stays on 2.34.0, the SDK this deployment was validated with.

How `setup_image.sh` differs from `setup_node.sh` (the reasons are in its header):

- The DLC has no SDK venv. Its system python holds torch-neuronx, so the plugin's setup script runs unmodified.
- The DLC sets `PIP_CONSTRAINT` to its own `torch==2.14.0+cpu`. The venv installs switch it off, because the venv needs
  `torch 2.14.0+cu130`.
- `docker build` has no Neuron device, and importing `torch_neuronx` needs one. The build therefore checks
  torch-neuronx from its package metadata only. `build_push.sh check` imports it in the finished image on a trn2 host.
- SGLang's dependency report lists one more unmet pin than on the DLAMI: `python-dateutil<3` (the DLC has 4.0.0). Only
  SGLang's diffusion code imports it, and the DSV4.1 servers do not run that code.

## Build and push

On a Linux x86_64 host with docker and about 80 GB free under docker's root (a trn2 node works), from a checkout of this
repository:

```bash
export AWS_REGION=<region> IMAGE_TAG=6b157ec-layer1-sdk2.34.0-$(date -u +%Y%m%dT%H%MZ)
bash deploy/eks/image/build_push.sh all        # build, check, repo, push, scan
```

- `build` takes about 10 minutes, and the push of about 6.3 GB compressed takes a few more. The unpacked image is
  about 21 GB.
- The ECR repository is private, with immutable tags, scan on push (basic scanning) and KMS encryption. Each build
  therefore needs a new `IMAGE_TAG`. `repo` and `push` stop (`REPO REFUSED`) on an existing repository without these
  settings, in another account, or with a policy that allows everyone, another account, or an AWS service without an
  `aws:SourceAccount` or `aws:SourceArn` condition.
- The steps can run on different hosts with the same `IMAGE_TAG`. For example, run `repo` and `scan` where the AWS CLI
  has ECR rights. On the docker host, run `build`, `check`, then `push` with `SKIP_LOGIN=1` after
  `aws ecr get-login-password ... | docker login --username AWS --password-stdin <registry>`, and run
  `docker logout <registry>` afterwards. `push` checks the repository first, so the AWS CLI on the docker host needs
  `ecr:DescribeRepositories` and `ecr:GetRepositoryPolicy` on the repository, and `sts:GetCallerIdentity` unless
  `AWS_ACCOUNT_ID` is set.
- Pin the pods to the digest that `push` prints (`<repository URI>@sha256:...`). The push writes an OCI image index,
  made of the image and buildx's provenance attestation. `scan` reports the findings of the image manifest inside it.

## Scan findings

Basic scanning reports CVEs in the OS packages. The image adds no OS package, so every finding comes from the DLC's
Ubuntu 26.04 packages. Most of them are in `linux-libc-dev` (kernel headers). A container runs on the host's kernel and
never uses those headers. To lower the count, rebuild on a newer DLC once it has been validated. Amazon Inspector
enhanced scanning also covers the Python packages, at extra cost.

## Paths and mounts

`DSV41_ROOT=/mnt/nvme/dsv41`, as on the DLAMI. The paths are part of the compile-cache keys, so they must match the
paths used when the caches were built. The image holds the software under this root:

```
/mnt/nvme/dsv41/src/{sglang-neuron,sglang,nki-library}   venv/   env.sh   nixl_overlay/   nixl_wheels/
/mnt/nvme/dsv41/openai_pkg/   wheels/   prefill/env/recipe_pkg/   decode/env/recipe_pkg/
/opt/dsv41-tutorial/   (this repository's config/, scripts/, patches/, ...)
```

The node-local data goes on the node's NVMe. Mount it into the pod one subdirectory at a time, for example `models/`,
`prefill/{wcache,engram,cache_clean,hf,logs,tmp}` and `decode/{store,cache,hf,logs,tmp}`. Never mount a hostPath at
`/mnt/nvme`, `/mnt/nvme/dsv41`, `/mnt/nvme/dsv41/prefill` or `/mnt/nvme/dsv41/decode`: it would hide the software.

`pd.env` is not in the image, because it holds the two nodes' addresses. At start, a pod writes it with the tutorial's
scripts, in this order:

```bash
cd /opt/dsv41-tutorial
bash scripts/write_pd_env.sh <prefill IP> <decode IP>
bash scripts/set_api.sh on          # package already in the image: only the two pd.env lines are added
bash scripts/set_vision.sh on|off
```

## Smoke test on two trn2 hosts (optional)

Before moving to EKS, you can run the image as a real 1P1D pair on two trn2 hosts that have docker, the model under
`MODEL_HOST_DIR`, and `vm.max_map_count=1048576`. The containers use host networking and get the 16 Neuron and 16 EFA
devices passed in. They are not privileged: all capabilities are dropped except `IPC_LOCK`, and locked memory is
unlimited, the same settings as the EKS pods. Inside, the servers start as on the DLAMI (`write_pd_env.sh`,
`set_api.sh on`, `set_vision.sh`, then the plugin's `serve_pd.sh`). Run as root, with
`IMAGE=<repository URI>@sha256:<digest>` pulled on both hosts:

```bash
S=deploy/eks/image/smoke_baremetal.sh   # DATA (default /mnt/nvme/dsv41-data), MODEL_HOST_DIR, VISION (default on)
bash $S prepare prefill && bash $S serve prefill <prefill IP> <decode IP>                          # prefill host
bash $S prepare decode && bash $S serve decode <prefill IP> <decode IP> && bash $S balancer <prefill IP> <decode IP>  # decode host
bash $S ready <prefill IP>              # decode host: health, then the warm-up; ends READY
python3 deploy/eks/validate/gate_first.py --url http://127.0.0.1:8000 --ids-dir <gate ids> --out <dir>
python3 deploy/eks/validate/readme_examples.py --url http://127.0.0.1:8000 --image <carrots.jpeg> --out <dir> --only chat,chat_image
bash $S stop                            # each host
```

Measured on empty caches (validated live): the decode weight stores took 31 minutes, built while the prefill
compiled. The pair was ready 48 minutes after the first container started. The 16 gate prompts gave the reference first
tokens (16/16), and the text and image requests worked.

