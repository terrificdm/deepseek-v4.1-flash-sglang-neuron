# 教程：在两台 AWS trn2 上部署 DeepSeek-V4.1-Flash-1214（SGLang-neuron，1 prefill + 1 decode）

[English](README.md)

> **内容出处。** 本仓库是我们对 [qingzwang/sglang-neuron](https://github.com/qingzwang/sglang-neuron)（分支
> `dsv41-trn2-pd-decode-v2`，commit
> [`6b157ec`](https://github.com/qingzwang/sglang-neuron/tree/6b157ecca309b68fd8ff14f02eec9066b4a59a3d/tools/dsv41)）
> 仓库内容的再整理。模型代码、部署脚本、发布配置和公开的参考数字都来自该仓库；我们把它们整理成针对
> `DeepSeek-V4.1-Flash-1214` 的一步步教程，把步骤包装成参数化脚本，并加上我们自己的实测结果。本仓库不包含
> qingzwang/sglang-neuron 或 SGLang 的任何文件：脚本按锁定的 commit 克隆这两个仓库。详见 [NOTICE](NOTICE)、
> [PROVENANCE.md](PROVENANCE.md)。可选的第 1 层（[patches/layer1](patches/layer1/README.zh-CN.md)：图片输入、Anthropic
> Messages 和 OpenAI Responses 接口，以及修复）是我们在该 commit 之上自己做的改动，以补丁形式提供。

本教程在两台 **trn2.48xlarge** 上用 SGLang 和 sglang-neuron 插件部署
[deepseek-ai/DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214)，prefill 和 decode
分离：一台 prefill 节点、一台 decode 节点，每台 64 个 rank，1M token 上下文，KV 经 NIXL / EFA 交接，DSPARK 推测解码，
提供 OpenAI 兼容接口，返回结构化的 tool calls 和推理内容。最后复现 AgentX 压测数字。

流程：开两台实例 → 主机准备 → 下载权重 → 安装软件 → 节点间 SSH 和站点配置 → 生成节点本地数据 → 启动 → 发请求 →
冒烟测试 → 压测。

**在 Amazon EKS 上部署：** [deploy/eks/](deploy/eks/README.zh-CN.md) 在 EKS 集群上部署同一套服务（托管节点组，trn2 用
Capacity Block，Neuron 和 EFA 设备经 DRA 分配，前面是 ALB），附脚本、manifest 和镜像构建。其中的
[验证情况](deploy/eks/README.zh-CN.md#验证情况)一节写明了我们跑过哪些部分（包括一次按手册命令的从零重建）、哪些检查没有通过。

## 目录

- [概览](#概览)
- [版本层次](#版本层次)
- [前提条件](#前提条件)
- [第 0 步：开两台实例](#第-0-步开两台实例)
- [第 1 步：主机准备和检查](#第-1-步主机准备和检查)
- [第 2 步：下载权重](#第-2-步下载权重)
- [第 3 步：安装软件](#第-3-步安装软件)
- [第 4 步：节点间 SSH 和 pd.env](#第-4-步节点间-ssh-和-pdenv)
- [第 5 步：生成节点本地数据](#第-5-步生成节点本地数据)
- [第 6 步：启动](#第-6-步启动)
- [第 7 步：发请求](#第-7-步发请求)
- [第 8 步：冒烟测试](#第-8-步冒烟测试)
- [第 9 步：压测（AgentX）](#第-9-步压测agentx)
- [精度（可选）](#精度可选)
- [第 1 层：图片、Messages 和 Responses 接口](#第-1-层图片messages-和-responses-接口)
- [停止、重启和恢复](#停止重启和恢复)
- [限制](#限制)
- [后续优化方向](#后续优化方向)
- [上生产前需要自己补的事项](#上生产前需要自己补的事项)
- [故障排查](#故障排查)
- [仓库布局](#仓库布局)
- [相关资源](#相关资源)
- [许可证](#许可证)

## 概览

```
客户端 ──> balancer（decode 节点 :8000）──┬──> prefill 服务（prefill 节点 :30000）：64 rank，TP4 x CP16，1M 上下文
                                          └──> decode 服务 （decode 节点  :30001）：64 rank，16 个 slot，DSPARK drafter
prefill ══ KV 记录经 NIXL LIBFABRIC / EFA（设备到设备）══> decode
```

- **模型**：DeepSeek-V4.1-Flash-1214，40 层，384 个 FP4 routed expert（top-6）加 1 个 shared expert，3 层 DSPARK
  draft。直接使用官方 checkpoint；decode 用的 FP8 expert store 在节点上由它转换生成。
- **服务能力**：`/v1/chat/completions`（流式和非流式）、结构化 `tool_calls`（含一轮多个并行调用）、thinking 及
  `reasoning_content`、`reasoning_effort`、1,048,064 token 上下文、带主机内存层（HiCache）的前缀缓存。
- **第 1 层**（[版本层次](#版本层次)）：图片输入（可选，默认关闭），以及经同一个 balancer 提供的 Anthropic
  `/v1/messages` 和 OpenAI `/v1/responses`。
- **暂不支持**（详见[限制](#限制)）：结构化输出 / JSON 模式（客户端做法见
  [结构化输出（客户端做法）](#结构化输出客户端做法)）、`tool_choice: "required"` 或指定函数、
  penalties / `logit_bias` / `n` > 1 / `logprobs`。

DeepSeek-V4.1-Flash-1214 实测（AgentX，每点 3600 s，压测模式；[results/README.md](results/README.md)）：

| 并发 | 输出吞吐 tok/s（两台合计） | TTFT 均值 / p90 (s) | TPOT p50 (ms) | 交互速度 p50 (tok/s/用户) | 错误数 |
|---:|---:|---|---:|---:|---:|
| 8 | 312.50 | 0.667 / 0.976 | 9.24 | 108.13 | 0 |
| 16 | 567.70 | 0.856 / 1.501 | 9.89 | 101.13 | 0 |
| 24 | 875.14 | 1.109 / 2.098 | 10.32 | 96.84 | 0 |
| 32 | 1063.75 | 2.631 / 7.490 | 10.68 | 93.65 | 0 |

同一套部署换成原版 DeepSeek-V4.1-Flash 时，复现了 qingzwang/sglang-neuron 公开的数字：四个并发点上吞吐、TPOT、
交互速度与公开值相差在 ±0.7% 以内，TTFT 均值和 p90 相差 -6.0% 到 +0.5%
（[results/README.md 第 3 节](results/README.md#3-agentx-reproduction-of-the-published-numbers-original-deepseek-v41-flash)）。
1214 在本部署上的精度：GSM8K 96.89，MMLU-Pro（1,000 题）84.40，AIME 2025 ×8 72.08。

从两台新实例到第一个请求的实测耗时：

| 步骤 | 耗时 |
|---|---|
| 第 2 步，每台下载 510 GB | 我们这次约 2 分钟（取决于到 Hugging Face 的带宽） |
| 第 3 步，软件 | 4–6 分钟 |
| 第 5 步，decode store | 19–25 分钟 |
| 第 6 步，首次启动（编译缓存为空） | 27–30 分钟；之后每次启动 10.5–12.5 分钟 |
| 第 9 步，一个 AgentX 测试点 | 约 1 小时 35 分钟 |

## 版本层次

本教程有两层。第 0 层是插件公开的 commit 原样；第 1 层是在它之上的一组补丁，用
[scripts/apply_patches.sh](scripts/apply_patches.sh) 应用。可以停在第 0 层。每层的改动见 [CHANGELOG.md](CHANGELOG.md)。

| 层 | 增加的内容 | 怎么得到 | 实测影响 | 已知限制 |
|---|---|---|---|---|
| 0（`layer0-text`） | 第 0–9 步的纯文本部署：qingzwang/sglang-neuron `6b157ec` 原样 | 第 0–9 步 | 本 README 里的各表 | [限制](#限制) |
| 1（`layer1`） | 图片输入（预处理在 CPU 上，ViT 和 aligner 在 prefill 节点的 NeuronCore 上；默认关闭，打开才生效）；经 balancer 提供 `/v1/messages` 和 `/v1/responses`；两个带图请求在首 token 步骤里一起算；首 token 采样前检查 NaN/inf；校验错误里不带服务器路径 | `apply_patches.sh layer1`（它同时运行 `set_api.sh on`），需要图片时再 `set_vision.sh on`（[第 1 层](#第-1-层图片messages-和-responses-接口)、[patches/layer1](patches/layer1/README.zh-CN.md)） | AgentX c16 文本负载，关掉或打开图片：吞吐、TPOT、交互与加同样 parser 参数的第 0 层相差 0.4% 以内，TTFT 相差 3.1% 以内；并发 1 时带图 TTFT 多 0.10–0.20 秒；并发 16 时带图处理量是文本的 0.82–0.89 | 带图回答解码较慢；混合负载下慢尾偏慢；打开图片时 prefill 显存余量小；1 个 token 的回答可能为空；新版 SDK 的严格校验会报错（[详情](patches/layer1/README.zh-CN.md#已知限制)） |

## 前提条件

**实例**

- 同一可用区的两台 **trn2.48xlarge**（每台 16 个 Trainium2 设备，LNC=2 下 64 个逻辑 NeuronCore，16 个 EFA 接口，
  2 TB 主机内存，4 块实例存储 NVMe），例如来自同一个 EC2 Capacity Block for ML。
- 一台做 **prefill** 节点，另一台做 **decode** 节点。decode 节点同时是 **driver**：插件的启停脚本在这里运行，以 root
  身份经 SSH 操作两台节点；压测客户端也在这里运行。
- 磁盘：实例存储 NVMe 做成 RAID0 挂到 `/mnt/nvme`（约 6.9 TB）。需要的空间：prefill 节点约 1.5 TB（权重 510 GB、
  weight cache 810 GB、编译缓存）；decode 节点约 1.8 TB（权重、store 1.1 TB、每个压测点约 8 GB 结果）。
- 根卷：500 GB gp3，加密。

**网络**

- 一个安全组：放行**同一安全组内的全部流量**，入站和出站都要（EFA 流量不是 IP 流量：缺少指向自身的出站规则时，
  ping 和 TCP 正常，但 KV 交接会失败）；出站可访问公网用于下载；**不开任何来自组外的入站规则**。
- 每台 16 个 EFA 接口（第 0 步）。
- 能出站访问公网（Hugging Face、GitHub、PyPI、download.pytorch.org）。有多张网卡的实例不会自动分配公网 IP：如果子网
  没有 NAT 网关，给每台节点的主网卡挂一个 Elastic IP（第 0 步），只用于出站。
- 能登录两台节点的 shell，例如 AWS Systems Manager Session Manager（instance profile 带
  `AmazonSSMManagedInstanceCore`），不需要任何入站规则。

**AMI 和软件**：Ubuntu 24.04 上带 **Neuron SDK 2.34.0** 的 Neuron 多框架 DLAMI，名称为
`Deep Learning AMI Neuron (Ubuntu 24.04) SDK 2.34.0 20261203`。不要取最新的 DLAMI：插件按哈希锁定了它包装的
torch-neuronx 函数，更新的 SDK 构建可能让插件拒绝启动。

> [!IMPORTANT]
> 只在以下版本上验证过（[config/versions.env](config/versions.env)；脚本会检查）：
>
> | 组件 | 版本 |
> |---|---|
> | Neuron SDK | 2.34.0（neuronx-cc 2.29.16866.0、NKI 0.8.0、torch-neuronx 2.14.3.1.4、runtime 2.36.8.0、driver 2.32.6.0） |
> | sglang-neuron | qingzwang/sglang-neuron `6b157ecca309b68fd8ff14f02eec9066b4a59a3d`（分支 `dsv41-trn2-pd-decode-v2`） |
> | SGLang | `43881a719e42165ff987fb0273a6bf12eaeb7662`（插件锁定的 commit，其他 commit 会被拒绝） |
> | torch / triton（服务 venv） | 2.14.0+cu130 / 3.8.0 |
> | deepseek-recipe | 0.2.0 |
> | 模型 | `deepseek-ai/DeepSeek-V4.1-Flash-1214` @ `1589ebaad349c28fa53ee02584ff0b48c1728522` |
> | 压测客户端 | InferenceX `8daf7a255cb7480b5b8afd9ad8c46e169e18e167`、agentx-harness 1.0.14、pyarrow 26.0.1 |

下面的命令都**以 root 运行**（`sudo -i`），在每一步注明的节点上执行。脚本生成的所有文件都放在 `DSV41_ROOT` 下
（默认 `/mnt/nvme/dsv41`；两台节点必须是同一路径，并且以 `/mnt/nvme/dsv41` 开头）。目录布局见
[scripts/common.sh](scripts/common.sh)。

## 第 0 步：开两台实例

在一台装有 AWS CLI、有 EC2 权限的机器上执行。把所有 `<...>` 换成你的值。

```bash
REGION=<区域>; SUBNET=<容量所在可用区的子网>; VPC=<子网所在 VPC>
CR=<Capacity Block 的 capacity reservation id>; PROFILE=<带 AmazonSSMManagedInstanceCore 的 instance profile 名>

# AMI：Neuron SDK 2.34.0，不取最新版
AMI=$(aws ec2 describe-images --region $REGION --owners amazon \
  --filters "Name=name,Values=Deep Learning AMI Neuron (Ubuntu 24.04) SDK 2.34.0 20261203" \
  --query 'Images[0].ImageId' --output text); echo $AMI

# 安全组：组内全部流量放行（入站和出站）；不开组外入站
SG=$(aws ec2 create-security-group --region $REGION --vpc-id $VPC --group-name dsv41-pd \
  --description "DeepSeek-V4.1 1P1D: traffic within the group only" --query GroupId --output text)
P="[{\"IpProtocol\":\"-1\",\"UserIdGroupPairs\":[{\"GroupId\":\"$SG\"}]}]"
aws ec2 authorize-security-group-ingress --region $REGION --group-id $SG --ip-permissions "$P"
aws ec2 authorize-security-group-egress --region $REGION --group-id $SG --ip-permissions "$P"

# 16 个 EFA 接口：第 0 张网卡 DeviceIndex 0，其余 DeviceIndex 1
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

- 不用 Capacity Block 时，去掉两个 `capacity` 参数。
- [config/user-data.sh](config/user-data.sh) 把 NVMe 做成 RAID0 挂到 `/mnt/nvme`，并设置 `vm.max_map_count=1048576`。
- Capacity Block 不支持 placement group；它的实例本身就放在相近的位置。
- 子网没有 NAT 网关时，给每台节点的主网卡（第 0 张网卡）挂 Elastic IP 用于出站：

  ```bash
  for ID in <prefill 实例 id> <decode 实例 id>; do
    ENI=$(aws ec2 describe-instances --region $REGION --instance-ids $ID --query \
      'Reservations[0].Instances[0].NetworkInterfaces[?Attachment.NetworkCardIndex==`0`].NetworkInterfaceId' --output text)
    A=$(aws ec2 allocate-address --region $REGION --domain vpc --query AllocationId --output text)
    aws ec2 associate-address --region $REGION --allocation-id $A --network-interface-id $ENI
  done
  ```

- 登录每台节点，例如 `aws ssm start-session --region $REGION --target <实例 id>`，然后 `sudo -i`。

## 第 1 步：主机准备和检查

**两台节点**：

```bash
sudo -i
git clone https://github.com/terrificdm/deepseek-v4.1-flash-sglang-neuron.git ~/deepseek-v4.1-flash-sglang-neuron
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_host.sh     # user-data 没做 RAID0 时在这里做；设置 vm.max_map_count；装 apt 包
bash scripts/check_host.sh     # 只读检查
```

- `setup_host.sh` 最后输出 `SETUP_HOST_OK`。
- `check_host.sh` 打印本机私网 IP（两台都记下来，第 4 步要用），并检查实例类型、16 个 Neuron 设备、16 个 EFA 设备、
  SDK 版本、内存、`/mnt/nvme` 剩余空间、`vm.max_map_count`，以及 root 的登录 shell 没有设置 `DSV41_PD_ENV`（设置了的话
  插件脚本会读那个文件，而不是第 4 步写的 pd.env），最后输出 `CHECK_HOST PASS`。
- 如果不用 `/mnt/nvme/dsv41` 作为根目录，在两台节点的每个 shell 里先 `export DSV41_ROOT=/mnt/nvme/dsv41<后缀>`，再运行
  任何脚本。本文的命令按默认根目录书写：把命令里的 `/mnt/nvme/dsv41` 换成你的根目录。

## 第 2 步：下载权重

**两台节点**（放到后台；第 3 步可以同时进行）：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && mkdir -p /mnt/nvme/dsv41/logs
nohup bash scripts/download_model.sh > /mnt/nvme/dsv41/logs/download.log 2>&1 &
tail -f /mnt/nvme/dsv41/logs/download.log      # 最后输出 MODEL_OK
```

85 个文件，510,311,320,090 字节，revision `1589ebaa`，下载到 `/mnt/nvme/dsv41/models/DeepSeek-V4.1-Flash-1214`。模型
不是 gated，不需要 token（如果被 Hugging Face 限流，先 `export HF_TOKEN=...`）。脚本把 `hf`（huggingface_hub 2.8.0）
装进一个单独的小 venv，下载后按 [config/model.lock.json](config/model.lock.json) 检查每个文件的大小和小文件的哈希。
`bash scripts/download_model.sh --sha256` 会再检查每个权重文件的 sha256（要读完 510 GB）。中断后重跑会接着下载。

## 第 3 步：安装软件

**两台节点**（两台路径相同）：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_node.sh       # 4–6 分钟；最后输出 SETUP_NODE_OK
```

[scripts/setup_node.sh](scripts/setup_node.sh) 按插件
[tools/dsv41/README.md](https://github.com/qingzwang/sglang-neuron/blob/6b157ecca309b68fd8ff14f02eec9066b4a59a3d/tools/dsv41/README.md)
的 "Prerequisites" 一节安装：

| 内容 | 路径（相对 `DSV41_ROOT`） | 检查 |
|---|---|---|
| qingzwang/sglang-neuron `6b157ec`（完整 clone） | `src/sglang-neuron`（即 `DSV41_REPO`） | HEAD 是该 commit，在分支 `dsv41-trn2-pd-decode-v2` 上，没有被修改的文件 |
| SGLang `43881a7` | `src/sglang` | HEAD 是该 commit |
| 服务 venv：插件的 `scripts/setup_sglang_main_env.sh`，建在 DLAMI 的 SDK venv `/opt/aws_neuronx_venv_torch_neuronx_2_14_3_1` 之上 | `venv` | torch-neuronx 仍是 SDK 自带的 |
| `torch==2.14.0+cu130`（连同它带的 `nvidia-*` / `cuda-*` 包，来自 download.pytorch.org）、`triton==3.8.0`、`py-spy==0.4.4` | `venv` | 版本；`torch.version.cuda` 为 13.0 |
| 环境脚本 `NEURON_ENV`：venv 和 SDK venv 的 `bin` 放进 `PATH`，`SGLANG_PLATFORM=neuron` | `env.sh` | `PATH` 上能找到 `neuronx-cc` |
| nki-library，插件锁定的 commit 加插件的补丁（`third_party/fetch_nkilib.sh`） | `src/nki-library` | `NKILIB_OK ... 7c9c5314... patched` |
| NIXL overlay（`tools/build_nixl.sh`：NIXL 075b2397 加 9 个补丁，不带 etcd） | `nixl_overlay` | 脚本自带的检查 |
| `deepseek-recipe==0.2.0` 装进两个角色目录 | `prefill/env/recipe_pkg`、`decode/env/recipe_pkg` | 版本 |
| 代码校验（`tools/dsv41/verify/install_clean.sh`，`LC_ALL=C`） | 临时目录，用完删除 | `INSTALL_OK`，包哈希 `dsv41cp 9f683e0e dsv41pf 121597c9 dsv41gk a2599ecc dsv41serve bff131ff` |

为什么 venv 里要装 CUDA 版 torch 和 triton：SGLang 的 PD 交接代码根据 `torch.version.cuda` 选择 NIXL 的 hook，SDK
自带的 `+cpu` 版 torch 里它是 `None`，prefill 服务会启动失败，所以装 CUDA 版的 torch 2.14.0；SGLang 在导入时需要
triton。这两个包在 trn2 上不参与计算，计算由 torch-neuronx 在 NeuronCore 上完成。nki-library 是 Neuron 的 kernel 库，
两个角色都按插件 README 的方式从 `NKILIB_SRC`（第 4 步写进 `pd.env`）引入。

插件的 venv 脚本是按"容器里的 python 自带 torch-neuronx"写的；在 DLAMI 上 SDK 本身是一个 venv。所以 `setup_node.sh`
运行它的一个临时副本，只多一行：写一个 `.pth` 文件，把 SDK venv 的 site-packages 加进新 venv。
[requirements/serve-venv-freeze.txt](requirements/serve-venv-freeze.txt) 是我们节点上装出来的包清单，供参考。

## 第 4 步：节点间 SSH 和 pd.env

driver（decode 节点）以 `root@<私网 IP>` 经 SSH 在两台节点上执行命令，流量只在安全组内。

**decode 节点**：生成 key 并打印公钥行：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/setup_ssh.sh key
```

**两台节点**：授权这个公钥（粘贴上面打印的那一行），再用第 1 步记下的两个私网 IP 写插件的站点配置：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_ssh.sh authorize 'ssh-ed25519 AAAA... dsv41-driver'
bash scripts/write_pd_env.sh <prefill 私网 IP> <decode 私网 IP>     # 最后输出 PD_ENV_OK
```

**decode 节点**：检查：

```bash
bash scripts/setup_ssh.sh check      # SSH_OK
```

[scripts/write_pd_env.sh](scripts/write_pd_env.sh) 写出 `src/sglang-neuron/tools/dsv41/pd/pd.env`（插件里被 git 忽略），
插件的所有脚本都读这个文件。内容：两个 IP、`PD_REMOTE=ssh` 和 `root@<IP>`、第 3 步的各个路径、模型和节点本地数据的
路径，以及

```bash
EXTRA="--tool-call-parser deepseekv41 --reasoning-parser deepseek-v41"
```

插件的 `pd/serve_pd.sh` 会把它追加到 prefill 和 decode 两个服务的启动命令上。加了这两个参数，模型的工具调用出现在
`message.tool_calls`，推理内容出现在 `message.reasoning_content`；不加时两者都以原始文本留在 `content` 里。两台节点用
同样的两个地址运行这个脚本：它会打印一个 md5，两台必须相同。

## 第 5 步：生成节点本地数据

由权重生成的数据都在各自节点上生成，不离开节点。

**prefill 节点**（约 1 分钟）：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/prepare_node.sh prefill      # PREPARE_OK prefill
```

**decode 节点**（19–25 分钟，约 1.1 TB）：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
nohup bash scripts/prepare_node.sh decode > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/prepare_decode.log      # PREPARE_OK decode
```

- 两台：把 checkpoint 自带的 `chat_template.jinja` 放进 `prefill/hf/` 和 `decode/hf/`。
- prefill：Engram token map（插件的 `pd/build_token_map.sh`），md5 `51370884e5bfe007b7dec7d7d3709256`。
- decode：weight store `attn`、`attn_fp8`、`moe`、`dspark`、`moe_ts`（插件的 `pd/build_stores.sh`；FP4 到 E4M3 的
  expert 转换如果不是无损的会直接报错），再把同一份 token map 放进 store 目录（decode 从那里读），最后清掉 page cache。

## 第 6 步：启动

**decode 节点**：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/start_serve.log
```

[scripts/start_pd.sh](scripts/start_pd.sh) 调用插件的 `pd/fresh_pd.sh`：停掉正在运行的服务，等 80 s，启动 prefill 服务
（prefill 节点 `:30000`）、decode 服务（decode 节点 `:30001`）和 balancer（decode 节点 `:8000`），再发 3 个预热请求。
正常结束时输出：

```
FRESH_PD_READY serve
  decode: ... decode launches queued at depth 1 (FALLBACK: ... the acceptance is not synthetic ...)
  http://<prefill IP>:30000: tool_call_parser=deepseekv41 reasoning_parser=deepseek-v41
  http://<decode IP>:30001: tool_call_parser=deepseekv41 reasoning_parser=deepseek-v41
[...] START_OK serve: http://<decode IP>:8000/v1/chat/completions, model deepseek-ai/DeepSeek-V4.1-Flash
```

- 首次启动（编译缓存为空）**27–30 分钟**：prefill 生成 810 GB 的 weight cache 并编译程序，decode 编译 kernel。之后
  每次启动 10.5–12.5 分钟。
- 真实接受模式下 depth 1 是正常的；depth 2 只在压测模式（第 9 步）出现。
- 服务日志：prefill 节点 `/mnt/nvme/dsv41/prefill/logs/pf_serve.log`，decode 节点
  `/mnt/nvme/dsv41/decode/logs/dec_serve.log` 和 `bal_serve.log`。
- 服务注册的模型名是 **`deepseek-ai/DeepSeek-V4.1-Flash`**（插件默认值），用 1214 权重时也是这个名字。请求和压测都用它。
- 插件的默认设置（不需要传任何开关）：上下文 1,048,064 token、page 512、HiCache ratio 8、shortest-prefill-first
  调度、关闭 CPU 深度空闲状态（需要 root），以及插件 README "Release switches"、"Decode v2" 两节列出的发布版引擎开关。

## 第 7 步：发请求

在 decode 节点上，或同一安全组内的任意机器上发请求。从自己的电脑访问时，用 Session Manager 转发端口，然后用
`http://127.0.0.1:8000`：

```bash
aws ssm start-session --region <区域> --target <decode 实例 id> \
  --document-name AWS-StartPortForwardingSession --parameters portNumber=8000,localPortNumber=8000
```

在 decode 节点上：

```bash
U=http://$(grep ^DECODE_IP= /mnt/nvme/dsv41/src/sglang-neuron/tools/dsv41/pd/pd.env | cut -d= -f2):8000
M=deepseek-ai/DeepSeek-V4.1-Flash
```

**对话**（默认不开 thinking；加 `"stream": true` 为流式）：

```bash
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 512,
  "messages": [{"role": "user", "content": "用三句话介绍长城。"}]}'
```

**Thinking**：用 `chat_template_kwargs.thinking` 打开，推理内容在 `reasoning_content` 里返回：

```bash
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 2048,
  "temperature": 0, "chat_template_kwargs": {"thinking": true},
  "messages": [{"role": "user", "content": "A train leaves at 9:40 and arrives at 13:15. How long is the trip in minutes? Answer briefly."}]}'
# 实测："reasoning_content": "We need answer. Compute 9:40 to 13:15 = 3h35 = 215 min. Brief.", "content": "215 minutes."
```

`chat_template_kwargs.enable_thinking` 对这个模型不起作用，请用 `thinking`。流式时推理内容先以 `reasoning_content`
增量发出，然后是 `content` 增量。

**推理强度**（在 system prompt 里渲染出 `Reasoning Effort: N`；只开 thinking、不指定强度时是 75）：

| 请求字段 | 效果 |
|---|---|
| `"reasoning_effort": 0.2`（浮点数，0 到 0.99） | 自动打开 thinking，强度 20 |
| `"reasoning_effort": "low"` … `"max"`（`none`、`minimal`、`low`、`medium`、`high`、`xhigh`、`ultra`、`max`） | 档位；`low` 为 50，`max` 为 100 |
| `"chat_template_kwargs": {"thinking": true, "reasoning_effort": 90}` | 1–100 的整数；必须同时设 `thinking: true` |
| `"reasoning_effort": 30`（顶层整数） | HTTP 400（参数校验错误） |

在一道难的 AIME 题上，输出长度均值在 0.2 时为 4,916 token，0.9 时为 8,786 token。

**工具调用**（OpenAI 格式；一轮里的多个调用以多个 `tool_calls` 返回）：

```bash
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 2048, "temperature": 0,
  "messages": [{"role": "user", "content": "What is the weather in Beijing and in Shanghai right now, and what time is it in Tokyo? Use the tools; call them all at once."}],
  "tools": [
    {"type": "function", "function": {"name": "get_weather", "description": "Get the current weather of a city.",
      "parameters": {"type": "object", "properties": {"city": {"type": "string"}, "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}}, "required": ["city"]}}},
    {"type": "function", "function": {"name": "get_local_time", "description": "Get the current local time of a city.",
      "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}]}'
```

实测响应（id 已缩短）：

```json
"message": {"role": "assistant", "content": "", "reasoning_content": null, "tool_calls": [
  {"id": "call_16d3...", "index": 0, "type": "function", "function": {"name": "get_weather", "arguments": "{\"city\": \"Beijing\", \"unit\": \"celsius\"}"}},
  {"id": "call_1021...", "index": 1, "type": "function", "function": {"name": "get_weather", "arguments": "{\"city\": \"Shanghai\", \"unit\": \"celsius\"}"}},
  {"id": "call_cd38...", "index": 2, "type": "function", "function": {"name": "get_local_time", "arguments": "{\"city\": \"Tokyo\"}"}}]},
"finish_reason": "tool_calls"
```

把工具结果以 `role: "tool"` 消息发回（带对应的 `tool_call_id`；assistant 消息保留它的 `tool_calls`，arguments 是 JSON
字符串），下一轮就会根据结果回答。开着 thinking 和流式时工具调用同样可用（流式为 `tool_calls` 增量，每个调用一个 index）。

**Python**（需要 `openai` 包；在节点上 Ubuntu 24.04 的系统 Python 要用 venv 安装：
`python3 -m venv ~/openai-venv && ~/openai-venv/bin/pip install openai`，然后用 `~/openai-venv/bin/python` 运行下面的代码）：

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8000/v1", api_key="EMPTY")   # 服务不校验 key
r = client.chat.completions.create(
    model="deepseek-ai/DeepSeek-V4.1-Flash", max_tokens=2048, temperature=0,
    extra_body={"chat_template_kwargs": {"thinking": True}},
    messages=[{"role": "user", "content": "30 以内有多少个质数？"}])
print(r.choices[0].message.reasoning_content)   # 推理内容（SGLang 的扩展字段）
print(r.choices[0].message.content)             # 回答
```

### 结构化输出（客户端做法）

服务端不约束输出：`response_format` 带 JSON schema、`tool_choice: "required"` 和指定函数都返回 400（[限制](#限制)）。
客户端可以用"校验 + 重试"得到同样的结果：

- **符合 schema 的 JSON**：把 pydantic 模型的 JSON schema 写进 system prompt，要求只输出 JSON；校验回答（模型加了代码块
  围栏时先去掉）；不合格时把回答和校验错误发回去，让模型重答（最多 3 次）。
- **必须调用工具**：发 `tool_choice: "auto"`，system prompt 写明必须调用其中一个工具；回答里没有 `tool_calls` 时，补一条
  user 消息要求调用工具，再发一次（最多 3 次）。

下面两个函数只需要 `openai` 包（pydantic 随它安装）：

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

用法如下（脚本里每部分的第一个用例）：

```python
class Person(BaseModel):
    name: str
    age: int
    city: str


client = OpenAI(base_url="http://127.0.0.1:8000/v1", api_key="EMPTY")   # 服务不校验 key
person, tries = ask_json(client, "deepseek-ai/DeepSeek-V4.1-Flash", Person,
                         "Extract the person: Maria Lopez is a 34-year-old architect who lives in Madrid.")
calls, tries = ask_tool_call(client, "deepseek-ai/DeepSeek-V4.1-Flash", TOOLS, "What is the weather like in Paris today?")
```

`TOOLS` 是脚本里三个工具（`get_weather`、`get_local_time`、`convert_currency`）的列表，格式同上面的工具调用示例。

[scripts/structured_output_example.py](scripts/structured_output_example.py) 包含这两个函数和每种做法各 10 个内置用例。
`U` 用上面的值，在 Python 示例的 venv 里运行：

```bash
~/openai-venv/bin/python scripts/structured_output_example.py --url $U --out /mnt/nvme/dsv41/results/structured.json
```

每个用例打印一行，全部用例都在 3 次之内成功时最后一行是 `STRUCTURED_OK`。经 balancer 实测一次（第 1 层、打开图片、
`/v1/chat/completions`）：JSON 10/10，工具调用 10/10，每个用例都是第一次就成功。同样的做法也适用于 `/v1/messages` 和
`/v1/responses`（第 1 层），我们只在 chat 上实测过。

## 第 8 步：冒烟测试

**decode 节点**，在第 6 步启动的服务上（真实接受模式），`U` 用第 7 步的值：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
python3 scripts/smoke.py --url $U --model-dir /mnt/nvme/dsv41/models/DeepSeek-V4.1-Flash-1214 --out /mnt/nvme/dsv41/results/smoke.json
```

共 14 项，不到 1 分钟：`/v1/models`；GSM8K test 前 5 题（答案 18、3、70000、540、20）；一个约 10 万 token 的 prompt 和
它的下一轮（第二轮命中前缀缓存）；带一次工具调用及其结果的对话；AgentX 的工具调用形状；三个并行工具调用（非流式和
流式）；thinking 的 `reasoning_content`；`reasoning_effort`。最后一行是 `SMOKE_OK`。

## 第 9 步：压测（AgentX）

压测用 AgentX（InferenceX 对 `semianalysis_cc_traces_weka_062126` 轨迹的 agentic 回放：393 条多轮编程 agent 会话，
上下文最长到 1M token），和公开数字用的是同一个压测。

**decode 节点**，只需一次：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
bash scripts/setup_agentx.sh     # InferenceX @ 8daf7a2、客户端 venv、数据集（1.8 GB）；SETUP_AGENTX_OK
```

客户端依赖按 2026-12-18 当时的版本解析（`uv pip install --exclude-newer`）：之后发布的 pyarrow 27.0.0 读不了这个数据集
（其中一行有 148 MB）。脚本会检查 agentx-harness 1.0.14、datasets 5.2.0、pyarrow 26.0.1。

**一个测试点**（并发 16，3600 s，约 1 小时 35 分钟）：

```bash
nohup bash scripts/run_agentx_point.sh 16 > /mnt/nvme/dsv41/logs/agentx_c16.log 2>&1 &
tail -f /mnt/nvme/dsv41/logs/agentx_c16.log       # 最后输出 POINT_DONE c16 VALID
cat /mnt/nvme/dsv41/results/agentx/c16/summary.txt
```

[scripts/run_agentx_point.sh](scripts/run_agentx_point.sh) 的流程和公开数字、我们的数字的测法相同：

1. 以**压测模式**全新启动：`AL=3.51 scripts/start_pd.sh c16`。decode 按 AgentX 的黄金接受长度 3.51 合成接受 draft
   token，这样 decode 可以两步排队发射（decode 日志里有 `decode launches queued at depth 2`）。**这时生成的文字不是模型
   的真实输出**，这个模式只用于测性能。AgentX 轨迹本身只有 token 数、没有文字，它的请求也没有有意义的答案。
2. 对 balancer 运行 `agentx profile --concurrency 16 --benchmark-duration 3600`，同时抓取两个服务的 `/metrics`。
3. 用 InferenceX 的汇总模块生成 `agg_c16.json`（`request_metrics`、`server_metrics`；每加速器指标按 32 个加速器计）。
4. 一个监视进程在 prefill 重启或任一服务打出 Traceback 时把这个点标为 `VOID`。
5. [scripts/summarize_agentx.py](scripts/summarize_agentx.py) 打印主要指标，并和我们的数字并列。

预期值（我们测的 DeepSeek-V4.1-Flash-1214；全部列见 [results/README.md](results/README.md)）：

| 并发 | 输出吞吐 tok/s | TPOT p50 (ms) | 交互速度 p50 | TTFT 均值 (s) | TTFT p90 (s) | 成功请求数 | 缓存命中率 |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 8 | 312.50 | 9.24 | 108.13 | 0.667 | 0.976 | 1048 | 0.970 |
| 16 | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 | 2160 | 0.968 |
| 24 | 875.14 | 10.32 | 96.84 | 1.109 | 2.098 | 3210 | 0.972 |
| 32 | 1063.75 | 10.68 | 93.65 | 2.631 | 7.490 | 3831 | 0.972 |

正常的结果：错误数 0，有 `decode launches queued at depth 2`，experts dropped 为 0，吞吐、TPOT p50、交互速度 p50 与上表
相差几个百分点以内。TTFT 均值和 p90 在同一配置的不同小时之间会变化（公开的干净 clone 复测：c16 TTFT p90 为 1.435 s，
原测那一小时为 1.628 s），所以 TTFT 按 ±25% 比较。并发 32 时 decode 的 16 个 slot 全满，请求要排队等 slot，TTFT 主要由
这个等待决定。我们的测试点是在启动命令加上两个解析器参数之前测的；这两个参数不改变 prompt 和生成的 token
（results/README.md 第 6 节）。按本 README 从第 1 步起在全新目录里重做一遍（带这两个参数），c16 的表中各项与上表 c16
一行相差都在 1.3% 以内（results/README.md 第 2 节）。

四个点全部跑完约 6.5 小时（每个点各自全新启动）：

```bash
nohup bash -c 'for c in 16 32 8 24; do bash scripts/run_agentx_point.sh $c; done' > /mnt/nvme/dsv41/logs/agentx_all.log 2>&1 &
```

- 测试点运行期间，两台节点上不要运行任何重负载（下载、建 store、编译、其他压测）。
- `bash scripts/run_agentx_point.sh 16 300` 跑一个 5 分钟的试测点（客户端此时需要 `--unsafe-override`，时长不足 900 s
  时脚本会自动加上）。
- 每个点会写约 8 GB（`aiperf_artifacts/server_metrics_export.json`）到 `/mnt/nvme/dsv41/results/agentx/<tag>/`。
- **压测结束后，对外服务前要用真实接受模式重新启动**：`bash scripts/start_pd.sh serve`。

## 精度（可选）

在真实接受模式的服务上（第 6 步），经 balancer 用插件的 `tools/dsv41/evals/evals_pd.sh` 测 GSM8K（1,319 题）、
MMLU-Pro（1,000 题，seed 0）和 AIME 2025（30 题，贪心，然后 ×8 采样），约 22 分钟。**decode 节点**：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron
/mnt/nvme/dsv41/venv/bin/python scripts/build_evaldata.py /mnt/nvme/dsv41/evaldata && md5sum /mnt/nvme/dsv41/evaldata/*
cd /mnt/nvme/dsv41/src/sglang-neuron/tools/dsv41
PY=/mnt/nvme/dsv41/venv/bin/python bash evals/evals_pd.sh /mnt/nvme/dsv41/results/evals
```

我们的结果（1214）：GSM8K 96.89、MMLU-Pro 84.40、AIME 贪心 73.33、AIME ×8 72.08。公开的原版模型在这个版本上的结果：
GSM8K 97.12、MMLU-Pro 85.40、AIME ×8 合并 74.03。MMLU-Pro 的题目不一定和公开结果相同，AIME 每次运行之间波动较大。
数据的预期 md5 和详细说明见 [results/README.md 第 5 节](results/README.md#5-accuracy-1214)。

## 第 1 层：图片、Messages 和 Responses 接口

第 1 层是插件 commit 之上的 6 个补丁（[patches/layer1](patches/layer1/README.zh-CN.md)），加了：

- **图片输入**，可选，默认关闭：OpenAI 的 `image_url`、Anthropic 的 `image` 块、Responses 的 `input_image`，以及
  `/generate` 的 `image_data`。图片预处理在两台节点的 tokenizer 里用 CPU 做，ViT 和 aligner 在 prefill 节点的
  NeuronCore 上算。两个带图请求在 prefill 的首 token 步骤里一起算，与两个文本请求一起算的做法相同。
- **Anthropic Messages 和 OpenAI Responses**：经同一个 balancer 提供 `/v1/messages`（及 `/v1/messages/count_tokens`）
  和 `/v1/responses`，打上补丁就生效。balancer 把请求转给两台节点上 SGLang 自带的对应处理函数，补上与 chat 相同的 PD
  字段；SGLang 用同一个编码器把请求转成 chat 的 prompt，所以 prompt、thinking 和工具调用的解析、事件格式都与 GPU 上的
  SGLang 相同。只会说其中一种协议的客户端（`anthropic`、`openai` SDK，按 Anthropic 协议接入的编码 agent）可以直接使用
  这套部署。
- **对所有请求生效的改动**：prefill 在采样首 token 之前检查 logits，出现 NaN 或 inf 时只让这个请求以 HTTP 5xx 失败，服务
  继续运行；请求校验错误里不再带服务器的文件路径，也不带 balancer 加的路由字段；打开图片时，data URL 以外的图片在 chat
  渲染之前统一用一条报错拒绝。

关掉图片时，文本请求算出的 token 与第 0 层相同，启动时编译的设备程序也与第 0 层相同（空缓存时 prefill 69 个、decode
18 个）；两个接口不增加任何设备程序。

### 打补丁

在[第 3 步](#第-3-步安装软件)和[第 4 步](#第-4-步节点间-ssh-和-pdenv)之后，或在已经运行的第 0 层部署上做。
**decode 节点**：服务在运行时先停掉（`bash scripts/stop_pd.sh`）。**两台节点**：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && git pull
bash scripts/apply_patches.sh layer1     # API_ON ... (md5 ...)，然后 APPLY_OK layer1 (tree 6b4bf48c...)
```

[scripts/apply_patches.sh](scripts/apply_patches.sh) 核对 checkout 在第 0 层且没有改动，在那里建本地分支
`tutorial/layer1`，用 `git am` 打补丁并核对结果 tree，然后运行 [scripts/set_api.sh](scripts/set_api.sh) `on`，两个接口
需要它：

- SGLang 的 Responses 代码导入的名字在 `openai` 2.8.0（SGLang 锁定的版本）里才有，而插件的 venv 脚本装的是 2.6.1；没有
  2.8.0 时 SGLang 启动时跳过这个接口（日志 `OpenAI Responses API (/v1/responses) disabled: ... ImportError ...`）。
  `set_api.sh on` 下载一次 openai 2.8.0 的 wheel，sha256 不等于 [config/versions.env](config/versions.env) 的
  `OPENAI_WHEEL_SHA256`（PyPI 公布的值）就拒绝；用 `--no-deps --no-index --require-hashes` 装进暂存目录，按 wheel 的文件
  清单逐个核对后，才把目录改名为 `/mnt/nvme/dsv41/openai_pkg`。不改服务 venv。
- 在 `pd.env` 里写两行：

  ```bash
  DSV41_EXTRA_PYTHONPATH=/mnt/nvme/dsv41/openai_pkg   # 服务从这里导入 openai 2.8.0
  DSV41_API_RESPONSES_GUARD=1                         # 每个请求的 reasoning.encrypted_content 最多解压 16 MiB
  ```

  插件的 `node_env.sh` 把 `DSV41_EXTRA_PYTHONPATH` 加到服务进程的导入路径上，所以只有经插件脚本启动的进程会用到这个
  包。SGLang 解压 Responses 请求里的 `reasoning.encrypted_content` 时没有大小上限；有第二行时节点每个请求最多解压 16 MiB。
- 它打印的 `pd.env` md5 在两台节点上必须相同。

**decode 节点**：按第 6 步启动（`nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &`），然后检查 decode 日志
（prefill 节点上同样检查 `/mnt/nvme/dsv41/prefill/logs/pf_serve.log`）：

```bash
grep -c 'API_RESPONSES_GUARD on' /mnt/nvme/dsv41/decode/logs/dec_serve.log                 # 1 或更多
grep -c 'Responses API (/v1/responses) disabled' /mnt/nvme/dsv41/decode/logs/dec_serve.log  # 0
```

首 token 的 logits 不是有限值的请求，prefill 会把现场存在 `DSV41_PF_NONFINITE_DIR` 下（缺省
`/mnt/nvme/dsv41/prefill/nonfinite`）：prompt 的 token id、logits 和这次调用的信息，不含图片像素，每个进程最多 32 份。
这些文件随时可以删；`pd.env` 里写 `DSV41_PF_NONFINITE_DIR=off` 时只打日志行 `DSV41_NONFINITE_LOGITS`，不存现场。

### 打开或关掉图片

在打开图片之前，第 1 层只处理文本：

- **关掉图片**（`apply_patches.sh layer1` 之后的状态，或 `set_vision.sh off`）：不加载任何图片模块；chat 消息里带
  `image_url` 返回 400；文本请求与第 0 层相同，另加两个接口。
- **打开图片**：**两台节点**，服务已停：

  ```bash
  bash scripts/set_vision.sh on      # VISION_ON ... (md5 ...)：两台节点的 md5 必须相同
  ```

  [scripts/set_vision.sh](scripts/set_vision.sh) 写入 `DSV41_VL=1`、`DSV41_BAL_FETCH_IMAGES=1`（balancer 把 `http(s)`
  图片 URL 下载一次后内联）、`EXTRA` 里的启动参数 `--enable-multimodal --image-processor-backend pil
  --limit-mm-data-per-request {"image":64}`，以及 `SGLANG_WARMUP_TIMEOUT=3600`。然后按第 6 步启动。空编译缓存时第一次
  启动到 `FRESH_PD_READY` 用了 26.3 分钟（其他几次最长 36 分钟），重启 15.5 分钟；SGLang 缺省的预热时限 1800 秒会把
  prefill 停掉，所以有最后一项设置。启动日志里先有 `VL_TOKCHECK prefill <digest>` 和 `VL_TOKCHECK decode <digest>`
  （两者相同），再有 `VL_STARTUP_TTFT large|medium|small <秒>`。

带图请求（`U`、`M` 同第 7 步）：

```bash
IMG=$(base64 -w0 /path/to/picture.jpg)
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 256,
  "messages": [{"role": "user", "content": [
    {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,'$IMG'"}},
    {"type": "text", "text": "图里是什么？用一句话回答。"}]}]}'
```

- 经 balancer 时 `image_url.url` 也可以是 `https://` URL，由 balancer 下载。其他来源（`file://`、`ftp://`、本地路径）
  返回 400 `only inline images are accepted in chat, messages and responses requests (...)`。
- 一条消息里多张图、前几轮里的图、thinking 和工具调用都可以与图片一起用。原生 `/generate`：
  `"image_data": ["<data URL 或 base64>"]`，prompt 文字里每张图放一个 `<｜deepseek_image｜>` 占位符。
- 每张图和每个请求的上限：[patches/layer1/README.zh-CN.md，请求限制](patches/layer1/README.zh-CN.md#请求限制)。

### Anthropic Messages（`/v1/messages`）

下面的示例里 `U`、`M` 同第 7 步。SDK 示例在装了两个 SDK 的 venv 里运行（`~/openai-venv/bin/pip install anthropic
openai`；测试用的是 anthropic SDK 2.25.0 和 openai SDK 3.76.1）。

**一条消息**（`max_tokens` 必填；加 `"stream": true` 为流式）：

```bash
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 64, "temperature": 0,
  "messages": [{"role": "user", "content": "What is the capital of France? Answer in one word."}]}'
```

实测：一个 `text` 块 `Paris`，`stop_reason` 为 `end_turn`，`usage.input_tokens` 为 16（与同一个问题经 chat 时的 prompt
长度相同）。回答在 `content` 的 `text` 块里；`stop_reason` 是 `end_turn`、`max_tokens` 或 `tool_use`。流式时事件依次是
`message_start`、`content_block_start` / `content_block_delta` / `content_block_stop`、`message_delta`、
`message_stop`，与 Anthropic 官方接口相同；没有 `ping` 事件。

**Thinking**（默认关闭，与 chat 相同）：`"thinking": {"type": "enabled", "budget_tokens": 2048}`（协议要求
`budget_tokens` ≥ 1024，但不执行）或 `{"type": "adaptive"}`。推理内容以 `thinking` 块在 `text` 块之前返回：

```bash
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 4096, "temperature": 0,
  "thinking": {"type": "enabled", "budget_tokens": 2048},
  "messages": [{"role": "user", "content": "What is 17 + 26? Answer with just the number."}]}'
```

实测：一个 37 个字符的 `thinking` 块，然后是 `text` 块 `43`。`thinking` 块没有 `signature`（SGLang 不填）；在历史里原样
发回即可。只给 `output_config.effort` 不会打开 thinking；打开 thinking 时它决定强度档位。

**工具**（Anthropic 格式：`input_schema`；一轮里的多个调用是多个 `tool_use` 块）：

```bash
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 1024, "temperature": 0,
  "messages": [{"role": "user", "content": "What is the weather in Beijing and in Shanghai right now, and what time is it in Tokyo? Use the tools; call them all at once."}],
  "tools": [
    {"name": "get_weather", "description": "Get the current weather of a city.",
     "input_schema": {"type": "object", "properties": {"city": {"type": "string"}, "unit": {"type": "string", "enum": ["celsius", "fahrenheit"]}}, "required": ["city"]}},
    {"name": "get_local_time", "description": "Get the current local time of a city.",
     "input_schema": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}]}'
```

实测：三个 `tool_use` 块（两个 `get_weather`、一个 `get_local_time`），`stop_reason` 为 `tool_use`。下一轮把 assistant
消息的全部内容块原样带上（`thinking`、`tool_use`），再发一条 user 消息，每个 `tool_use` 对应一个 `tool_result` 块
（`tool_use_id`，`content` 为字符串）；实测下一轮的回答用上了三个结果。开 thinking、两次工具调用各自依赖上一次结果的
agent 循环，三轮后给出最终回答，每轮都把之前的 `thinking` 块发回。

**图片**（打开图片时）：`image` 块的 `source` 用 `base64`，或用 `url`（由 balancer 下载）：

```bash
IMG=$(base64 -w0 /path/to/picture.jpg)
curl -s $U/v1/messages -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 256,
  "messages": [{"role": "user", "content": [
    {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "'$IMG'"}},
    {"type": "text", "text": "图里是什么？用一句话回答。"}]}]}'
```

user 消息 `tool_result` 里的图片同样可用。SGLang 会丢掉的位置上的图片（`system` 里、system 消息里、assistant 消息的
`tool_result` 里、更深的嵌套里、`file` 类型的来源）返回 400 `image not deliverable: <位置>`。

**Python**（`anthropic`；这个版本的 SDK 没有 `temperature` 参数，所以放进 `extra_body`）：

```python
import anthropic

client = anthropic.Anthropic(base_url="http://127.0.0.1:8000", api_key="EMPTY")   # 服务不校验 key
m = client.messages.create(
    model="deepseek-ai/DeepSeek-V4.1-Flash", max_tokens=4096, extra_body={"temperature": 0},
    thinking={"type": "enabled", "budget_tokens": 2048},
    messages=[{"role": "user", "content": "What is 17 + 26? Answer with just the number."}])
for block in m.content:
    print(block.type, block.thinking if block.type == "thinking" else block.text)

with client.messages.stream(model="deepseek-ai/DeepSeek-V4.1-Flash", max_tokens=64,
                            messages=[{"role": "user", "content": "说出中国的三条河。"}]) as stream:
    for text in stream.text_stream:
        print(text, end="", flush=True)
```

`/v1/messages/count_tokens` 对同样的请求体（不带 `max_tokens`）返回 `{"input_tokens": N}`；我们核对的 4 个用例里，N 都
等于同一段对话经 chat 时的 prompt 长度。

### OpenAI Responses（`/v1/responses`）

**一次响应**（`input` 是字符串或输入项列表；加 `"stream": true` 为流式）：

```bash
curl -s $U/v1/responses -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_output_tokens": 66,
  "temperature": 0, "input": "What is the capital of France? Answer in one word."}'
```

实测：`status` 为 `completed`，一个 `message` 项，它的 `output_text` 是 `Paris`，`usage.input_tokens` 为 16。回答是
`output` 里 `message` 项的 `output_text`；`status` 是 `completed`、`incomplete`（到达输出上限）或 `failed`。
`max_output_tokens` 比 chat 的 `max_tokens` 多算 2 个 token（这里的 66 最多生成 64 个 token）。流式时先是
`response.created`、`response.in_progress`，然后是每个输出项的事件，最后是 `response.completed`。`model` 字段必须是
`deepseek-ai/DeepSeek-V4.1-Flash` 或不填（其他名字返回 404）。

**推理**：带 `reasoning` 对象就打开 thinking（`effort` 缺省为 `medium`，即服务端的 75；`"effort": "none"` 保持关闭）。
推理内容以 `reasoning` 项在 `message` 项之前返回，文字在 `content[].text`（类型 `reasoning_text`），请求
`"summary": "auto"` 时也在 `summary` 里：

```bash
curl -s $U/v1/responses -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_output_tokens": 4096,
  "temperature": 0, "reasoning": {"effort": "high"}, "input": "What is 17 + 26? Answer with just the number."}'
```

实测：一个 37 个字符的 `reasoning` 项，然后是 `message` 项 `43`。

**函数工具**（Responses 格式：每个工具的 `name`、`parameters` 在顶层）：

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

实测：三个 `function_call` 项（两个 `get_weather`、一个 `get_local_time`），没有 `message` 项。请求里有工具时，SGLang
把回答文字攒到出现工具调用或结束时才发（流式时文字一次到达，不是逐 token 到达）。

**无服务端状态的多轮**：服务端什么都不存（`store` 接受但忽略；`previous_response_id` 和 `background` 返回 400，
`GET /v1/responses/{id}` 和它的 `cancel` 也返回 400，报错 `Response store is disabled. ...`）。每一轮都发完整的对话：
之前的 `input` 项，上一次响应的 `output` 项原样带上（`reasoning`、`function_call`、`message`），再给每个调用一个
`{"type": "function_call_output", "call_id": "<该调用的 call_id>", "output": "<结果字符串>"}`。实测：上面的工具对话按
这种方式带上三个结果重放，以 `completed` 结束，回答用上了三个结果。

**图片**（打开图片时）：`input_image` 的 `image_url` 用 data URL，或用 balancer 下载的 `http(s)` URL：

```bash
curl -s $U/v1/responses -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_output_tokens": 258,
  "input": [{"type": "message", "role": "user", "content": [
    {"type": "input_image", "image_url": "data:image/jpeg;base64,'$IMG'"},
    {"type": "input_text", "text": "图里是什么？用一句话回答。"}]}]}'
```

只有 `file_id` 的 `input_image`，以及 `system`、`developer` 消息里或工具输出里的图片，返回 400
`image not deliverable: <位置>`。

**Python**（`openai`）：

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8000/v1", api_key="EMPTY")   # 服务不校验 key
r = client.responses.create(
    model="deepseek-ai/DeepSeek-V4.1-Flash", max_output_tokens=4096, temperature=0,
    reasoning={"effort": "high"}, input="What is 17 + 26? Answer with just the number.")
print([item.type for item in r.output])   # ['reasoning', 'message']
print(r.output_text)

stream = client.responses.create(model="deepseek-ai/DeepSeek-V4.1-Flash", max_output_tokens=66, stream=True,
                                 input="说出中国的三条河。")
for event in stream:
    if event.type == "response.output_text.delta":
        print(event.delta, end="", flush=True)
```

### 与 chat 的行为对比

缺省值都是 SGLang 的，与 GPU 上相同；本部署一项都没改。

| | chat | messages | responses |
|---|---|---|---|
| 不传时是否思考 | 否 | 否 | 否 |
| 打开思考 | `chat_template_kwargs.thinking: true`，或任一非 `none` 的 `reasoning_effort` | `thinking.type: enabled`（`budget_tokens` ≥ 1024，不执行）或 `adaptive` | 带 `reasoning` 对象（`effort` 缺省 `medium`，即 75） |
| 只给强度、不开思考 | 顶层 `reasoning_effort` 会打开思考 | `output_config.effort` **不会**打开思考，也不渲染强度 | `reasoning.effort` 会打开思考 |
| 输出上限 | `max_tokens` / `max_completion_tokens`，可省 | `max_tokens`，必填 | `max_output_tokens` − 2，可省 |
| 不给 temperature | 1.0（1214 没有 `generation_config.json`） | 1.0 | 0.7 |
| model 名 | 不校验 | 不校验，响应回显请求的名字 | `deepseek-ai/DeepSeek-V4.1-Flash` 或不填，否则 404 |
| API key | 本部署没有；设了 `--api-key` 时只认 `Authorization: Bearer` | 同左；`x-api-key` 不检查也不转发 | 同左 |
| 服务端状态 | 无 | 无 | 无（`store` 忽略；`previous_response_id`、`background` 400） |
| 停止原因 | `stop` / `length` / `tool_calls` | `end_turn` / `max_tokens` / `tool_use`；命中 `stop_sequences` 报 `end_turn` | `completed` / `incomplete` / `failed` |
| 最后一条是 assistant 消息 | 按 user 渲染（不设 `continue_final_message` 时） | 同 chat，不是 Anthropic 的"预填续写" | 同 chat |
| 带工具时的流式 | 逐 token | 逐 token | 回答文字攒到出现工具调用或结束时才发 |

### 实测影响

AgentX c16，3600 秒，压测模式（同第 9 步），只有文本请求：

| 配置 | 输出 tok/s | TPOT p50（ms） | 交互 p50 | TTFT 均值（s） | TTFT p90（s） | 客户端错误 |
|---|---:|---:|---:|---:|---:|---:|
| 第 0 层，不加 parser 参数（第 9 步的表） | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 | 0 |
| 第 0 层，加 parser 参数 | 569.27 | 9.82 | 101.81 | 0.883 | 1.566 | 1 |
| 第 1 层，关掉图片 | 568.12 | 9.85 | 101.48 | 0.874 | 1.519 | 3 |
| 第 1 层，打开图片 | 567.87 | 9.82 | 101.84 | 0.887 | 1.578 | 0 |
| 第 1 层，打开图片，不带 openai 2.8.0 目录 | 567.72 | 9.82 | 101.77 | 0.886 | 1.563 | 1 |

客户端错误都是 1 个 token 回答为空的 warm-up 请求（[限制](#限制)）。带图请求（一张新图加一个短问题，经 balancer；对照的
文本请求 prompt 长度相同）：

| | 大 1302×1302（994 个图片 token） | 中 1024×768（496） | 小 544×544（184） |
|---|---:|---:|---:|
| 并发 1 的 TTFT p50，带图 / 文本（s） | 0.503 / 0.303 | 0.428 / 0.292 | 0.384 / 0.283 |
| 并发 16 的请求/秒，带图 / 文本（输出 64 个 token） | 3.80 / 4.64（0.82） | 4.22 / 4.82（0.88） | 4.54 / 5.09（0.89） |
| 并发 16 的 TPOT p50，带图 / 文本（ms） | 15.1 / 12.4 | 15.1 / 12.2 | 15.6 / 12.3 |
| 并发 16 的 TTFT p90，带图 / 文本（s） | 3.27 / 2.80 | 2.95 / 2.71 | 2.65 / 2.53 |

- 打开图片时的精度（各 200 题子集，不开思考，贪心）：DocVQA ANLS 0.964（去掉图片 0.037），MMMU-Pro 0.585（去掉图片
  0.355；开思考 0.77）；GSM8K 1319 题对 1279 题。
- 两个接口在并发 1 时与 chat 对比：TTFT 中位数 0.295 秒（messages）、0.294 秒（responses），chat 0.294 秒；解码速度中位数
  64.5、64.3 tok/s，chat 64.2；GSM8K（1,319 题）经 chat 对 1274 题，经 messages 1276 题，经 responses 1277 题。
- 全部实测数字：[results/README.md 第 9 节](results/README.md#9-layer-1)。

### 关掉或回退

| 目标 | 两台节点 | 之后 |
|---|---|---|
| 只用文本，保留第 1 层代码 | `bash scripts/set_vision.sh off` | 重启服务 |
| 保留第 1 层代码，不要 `/v1/responses` | `bash scripts/set_api.sh off`（去掉那两行；目录改名为 `openai_pkg.off`） | 重启服务 |
| 回到第 0 层 | `bash scripts/set_vision.sh off && bash scripts/apply_patches.sh --revert`（`--revert` 自己会先运行 `set_api.sh off`） | 重启服务（程序要重新编译） |
| 查看当前在哪一层 | `bash scripts/apply_patches.sh --status` | |

补丁改了什么、请求限制、验证结果、全部实测数字和限制：[patches/layer1/README.zh-CN.md](patches/layer1/README.zh-CN.md)。

## 停止、重启和恢复

| 情况 | 做法（未注明的都在 decode 节点上） |
|---|---|
| 停止服务 | `bash scripts/stop_pd.sh`（会重试，直到 prefill 的 64 个 rank 都退出） |
| 同一配置重启 | `bash scripts/start_pd.sh <tag>`；有编译缓存时 10.5–12.5 分钟 |
| 在服务模式和压测模式之间切换 | `bash scripts/start_pd.sh serve`（真实接受）/ `AL=3.51 bash scripts/start_pd.sh <tag>`（`run_agentx_point.sh` 会自己做） |
| prefill 服务退出（引擎故障、设备超时） | 插件的重启循环会把它重新拉起（预热 8–12 分钟），进行中的请求会失败。在 `pf_<tag>.log` 里查 `PD_PREFILL_EXIT` |
| 实例重启（reboot） | RAID 没有挂载：两台都运行 `bash scripts/setup_host.sh`（重新组装并挂载），然后 `bash scripts/start_pd.sh <tag>` |
| 实例 stop 后再 start，或换了实例（例如 Capacity Block 结束） | 实例存储已被清空：在新节点上重做第 1–6 步（首次启动会重新编译） |

改变 `DSV41_ROOT` 或代码路径后，所有程序都会重新编译（编译缓存的 key 包含源码路径）。

## 限制

- **图片输入需要第 1 层并打开图片**（[第 1 层](#第-1-层图片messages-和-responses-接口)）。在第 0 层，以及第 1 层
  关掉图片时，chat 消息里带 `image_url` 返回 HTTP 400（"Model only supports text input"）；原生 `/generate` 接口接受
  `image_data` 并返回 200，但**图片会被悄悄丢掉**（输出和 prompt token 数与不带图时相同）。打开图片后，两者都会使用图片。
- **图片输入的限制**（[详情](patches/layer1/README.zh-CN.md#已知限制)）：并发 16、每个请求都带图时，处理量是同长度文本
  请求的 0.82–0.89，TPOT 高 22%–27%（带图回答的投机接受长度更低，2.53，文本 2.94–3.18，这是模型本身的特性）；AgentX
  c16 旁边每 5 秒 1 个带图请求时，TTFT p90 从 1.563 秒升到 1.746 秒（1.563 秒是[实测影响](#实测影响)表里“第 1 层，
  打开图片，不带 openai 2.8.0 目录”一行，即那次测试的配置）；打开图片时 prefill 每个逻辑核用掉 24 GiB 里的
  23.0–23.4 GiB（比我们要求的 1 GiB 余量少；所有测试都没有出现显存不足）；空编译缓存时启动要 26–36 分钟
  （`set_vision.sh on` 会设 `SGLANG_WARMUP_TIMEOUT=3600`）；节点只接受内联图片（`http(s)` URL 由 balancer 下载，只允许
  公网地址）；每个请求最多 64 张图、128,000,000 像素。视频和音频不在模型的能力范围内：模型本身只支持文本和图片输入
  （1214 模型卡的任务类型是 image-text-to-text；它的配置和对话模板里只有图片占位符）。
- **首 token 采样时 logits 含 NaN/inf**：测试中出现过两次，原因不明；按同样的流量回放都没有复现。第 1 层的 prefill 在
  采样前检查 logits：这样的请求以 HTTP 5xx 失败（两个请求一起算时两个都失败），服务继续运行，现场存在
  `DSV41_PF_NONFINITE_DIR` 下（缺省 `/mnt/nvme/dsv41/prefill/nonfinite`；见[第 1 层](#第-1-层图片messages-和-responses-接口)）。
  客户端遇到 5xx 应重试。第 0 层没有这项检查：同样的情况会让 prefill 的 scheduler 停掉（我们的测试里约 3 分钟后才恢复
  服务，5,079 个请求返回 HTTP 502）。
- 用第 4 步的 parser 参数时，如果回答只生成了 1 个 token，而这个 token 是 `</think>`、多字节字符的前半个或 `\n\n`，
  回答为空（没有 `content`，也没有 `reasoning_content`，`finish_reason` 为 `length`），开不开思考、流式与否都一样；GPU
  上的 SGLang 也是这样回答。aiperf 这类压测客户端会把它记为错误：加 parser 参数的每小时 AgentX 里有 0–3 个 warm-up 请求
  因此记为错误。只要很少几个 token 的客户端，遇到 `finish_reason: "length"` 的空回答时应按被截断处理，加大 `max_tokens`
  再请求。
- **新版 SDK 的严格校验会报错**（GPU 上的 SGLang 也一样）：openai SDK 3.76.1 的 `ChatCompletion.model_validate` 解析非流式
  chat 回答时报错（SGLang 的 `metadata.weight_versions` 是列表；`model_dump()` 会打印一条序列化警告），anthropic SDK 2.25.0
  的 `Message.model_validate` 解析开思考的非流式 Messages 回答时报错（`thinking` 块没有 `signature`）。常规的 SDK 用法
  （`create`、流式、读取字段、`model_dump()`）不受影响：这样的 8 种用法都没有报错，也没有丢字段。
- **不支持结构化输出 / JSON 模式**：`response_format` 带 JSON schema 返回 400（"constrained generation ... not applied
  by the Neuron device sampler"），`tool_choice: "required"` 和在 `tool_choice` 里指定函数也返回 400。`tool_choice: "auto"`
  （默认）可用。第 1 层的 `/v1/messages`（`output_config.format`、`tool_choice` 为 `any` 或 `tool`）和 `/v1/responses`
  （`text.format`、`tool_choice` 为 `required` 或指定函数）同样如此。客户端做法见
  [结构化输出（客户端做法）](#结构化输出客户端做法)。
- `parallel_tool_calls: false` 不会被执行。历史里的 assistant 消息带空的 `"tool_calls": []` 会返回 400：不要带这个字段。
- **采样参数**：`temperature`、`top_p`、不超过 256 的 `top_k`、`min_p`、`seed`、`stop` 可用；`presence_penalty`、
  `frequency_penalty`、`repetition_penalty`、`logit_bias`、`n` > 1、`top_logprobs`、超过 256 的 `top_k` 返回 400。
- `reasoning_effort` 用顶层整数会返回 400（用浮点数、档位名，或在 `chat_template_kwargs` 里给整数并同时设
  `thinking: true`）。`chat_template_kwargs.enable_thinking` 不起作用。
- 每台 decode **最多同时解码 16 个请求**（16 个 slot）；更多的请求要排队等 slot，表现为 TTFT 变长。
- **只支持 1 prefill + 1 decode**：其他布局（更多节点、单节点）不在本教程范围内。
- 经 balancer 测过的接口：两层都有 `/v1/chat/completions`、`/generate`、`/v1/models`；`/v1/messages`、
  `/v1/messages/count_tokens` 和 `/v1/responses` 需要第 1 层（[第 1 层](#第-1-层图片messages-和-responses-接口)）。
- **Messages 和 Responses 接口**（[详情](patches/layer1/README.zh-CN.md#已知限制)）：
  - 与 chat 不同的缺省值和行为（都与 GPU 上的 SGLang 相同）：见[与 chat 的行为对比](#与-chat-的行为对比)。Anthropic 的
    `tool_result.is_error` 不会传给模型；`count_tokens` 把每张图算作 1 个 token。
  - SGLang 会悄悄丢掉的图片（`system` 里、system 或 developer 消息里、assistant 消息的 `tool_result` 里、工具输出里、
    更深的嵌套里、没有 URL 或数据的）返回 400 `image not deliverable: <位置>`。GPU 上的 SGLang 不报错、直接丢掉。
  - 没有服务端的 Responses 状态：`previous_response_id`、`background`、`GET /v1/responses/{id}` 和 `cancel` 返回 400
    （SGLang 在 PD 模式下不保存响应）。
  - `reasoning.encrypted_content` 每个请求最多解压 16 MiB（`DSV41_API_RESPONSES_GUARD=1`；SGLang 本身没有上限）。这是产品
    上限，不是从上下文长度推出来的。超过时返回 400 `reasoning.encrypted_content decodes to more than 16777216 bytes in one
    request`，流式请求也一样（以 JSON 返回，在任何事件之前）。带 SGLang 前缀但解压不了的 `encrypted_content` 让整个请求
    返回 400 `invalid reasoning.encrypted_content compression ...`（实测：`... Error -3 while decompressing data:
    incorrect data check`）；GPU 上的 SGLang 跳过这一项。服务端生成、客户端原样发回的内容不受影响。
  - 以 `response.failed` 结束的流式 Responses 请求，balancer 不重试。实测：节点拒绝的流式请求（节点不支持的
    `text.format`、没通过图片检查的内联图片）返回 HTTP 200，事件依次是 `response.created`、`response.in_progress`、
    `response.failed`；图片 URL 被 balancer 拒绝的流式请求返回 HTTP 400 和 JSON 正文，不是事件流。
- 真实接受模式下 decode 以 depth 1 运行；压测模式的排队发射（depth 2）只在合成接受下可用（插件 README "Decode v2" →
  "Known issues"）。
- 一个请求的输出和同一步里一起解码的其他请求有关（它们一起参与 expert 选择），所以贪心输出只有在批次完全相同时才可
  重复（插件 README "Known issues"）。
- 服务用 `deepseek-ai/DeepSeek-V4.1-Flash` 这个名字注册 1214 权重。
- 权重、store、weight cache 和编译缓存都在实例存储上；换实例后要重新生成。

## 后续优化方向

- **带图回答解码较慢**（并发 16 时 TPOT 比文本高 22%–27%）：带图回答的投机接受长度更低。读代码核对的结果是：在图片位置
  上，draft 层得到的输入与官方参考实现、GPU 上的 SGLang 相同，所以我们把它算作模型本身的特性；与参考实现做一次数值对照
  可以确认。
- **混合负载下的慢尾**：AgentX c16 的文本流量里每 5 秒插入 1 个带图请求，最慢 10% 文本请求的首 token 时间（TTFT p90）
  从 1.563 秒升到 1.746 秒（1.563 秒是[实测影响](#实测影响)表里“第 1 层，打开图片，不带 openai 2.8.0 目录”一行）。
  带图请求占用 prefill 的时间，排在后面的文本请求要多等；诊断没能分清主要是图片本身算得慢，还是 prefill 安排请求先后的
  方式不好。下一步先看 prefill 怎么给带图和文本请求排先后。
- **打开图片时的 prefill 显存**（每个逻辑核 24 GiB 里用掉 23.0–23.4 GiB）：减少批量读图程序的桶，或者加一个开关让带图
  请求重新一个一个算；两种做法都要重新测带图处理量和显存。
- **首 token logits 含 NaN/inf 的原因**：保存的现场没有记下这个请求的缓存前缀从哪里来（主机内存层还是设备、长度、这次
  调用的分块方式）；记下以后，下一次出现时能和回放时都是有限值的情况区分开。
- **超大请求体上的错误清理**：格式不对的请求会收到 400 报错，报错里带回一部分请求内容，节点先把其中的内部地址等信息清理
  掉再返回。清理耗时随报错长度增长（实测约每 MiB 0.2 秒），而且和接收其他请求用的是同一个线程，清理期间同一节点的其他
  请求要等，但不会失败。正常请求不经过这一步，超过 192 MiB 的请求在入口就被拒绝。把清理放到单独的线程里做，就不会拖慢
  其他请求。
- 不打算改的：1 个 token 的空回答和新版 SDK 严格校验的报错，GPU 上的 SGLang 也是这样；改了会让这套部署的回答与 SGLang
  不同。

每项改动都会在改后的代码上按同样的验收规则重新测量。

## 上生产前需要自己补的事项

本教程做到一个能运行、测过性能的部署为止。上生产流量之前，请在你自己的环境里补上：

- `prefill/logs` 和 `decode/logs` 下服务日志的轮转和保留；
- 进程托管和自动重启（prefill 有重启循环；decode 和 balancer 没有）；
- balancer 前面的认证、访问控制和 TLS（服务监听 `0.0.0.0`，没有 API key，只靠安全组限制访问）；
- 健康检查和告警（`:30000`、`:30001`、`:8000` 都有 `/health`）；
- 监控（两个服务都在 `/metrics` 上提供 Prometheus 指标）。

## 故障排查

| 现象 | 原因和处理 |
|---|---|
| `install_clean.sh` 打印的哈希和 `dsv41cp 9f683e0e ...` 不同 | 哈希基于排序后的文件列表，排序受 locale 影响；用 `LC_ALL=C` 运行（`setup_node.sh` 已这样做） |
| 首次启动时两边都报 `Compilation error ... posix_spawn failed: No such file or directory` | torch-neuronx 找不到 `neuronx-cc`：`NEURON_ENV` 的 `PATH` 里要有 SDK venv 的 `bin`（`setup_node.sh` 生成的 `env.sh` 已包含） |
| decode 启动时报 `FileNotFoundError: .../engram_token_map.npy` | decode 从 `$DSV41_STORE` 读 token map；`prepare_node.sh decode` 会把它放进去 |
| decode 启动时报 `Failed to allocate HOST memory` | 建 store 后 page cache 占满内存：`sync; echo 1 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory` |
| prefill 在 NIXL / PD 交接初始化时启动失败 | venv 里是 `+cpu` 版 torch：`torch.version.cuda` 应为 13.0（`setup_node.sh` 会检查） |
| `stop_pd.sh` 打印 `force-killing 64` / `left: N` | prefill 的 rank 还在退出；`scripts/stop_pd.sh` 会重试，稍等后再运行一次 |
| AgentX 报 `CAPACITY: This parser can't support a document that big` | 客户端 venv 里是 pyarrow 27；删掉 `agentx/runtime-*/venv` 后重新运行 `scripts/setup_agentx.sh` |
| `tool_calls` 为空、`content` 里是 `<｜DSML｜...` 文本，或 `content` 里有 `</think>` | 缺少解析器参数：检查 `pd.env` 里的 `EXTRA`，以及 `curl <服务>/server_info` 里的 `tool_call_parser` |
| `check_host.sh` 报 `DSV41_PD_ENV (login shell)` 不是 `unset`，或脚本打印的路径不在 `DSV41_ROOT` 下 | root 的环境或 `~/.profile` 里设置了 `DSV41_PD_ENV`（以前装插件时留下的）：插件脚本会读那个文件，`pd_remote.sh` 的远程命令（登录 shell）也一样。在两台节点上去掉它 |
| `PD_ENV_FAILED ...` | `pd.env` 不存在、语法错误或缺值：重新运行 `scripts/write_pd_env.sh` |
| 启动时报 `BUSY <n>` | 节点上已有服务在运行：`bash scripts/stop_pd.sh` |
| `pd_remote.sh` 报 `Host key verification failed` 或 `Permission denied` | 第 4 步：在两台节点上授权公钥，然后 `scripts/setup_ssh.sh check` |
| ping 正常但 KV 交接失败（`Decode transfer failed`） | 安全组缺少指向自身的出站规则（前提条件） |
| 每次重启都重新编译全部程序 | 代码路径变了（缓存 key 包含源码路径），或换了 `DSV41_ROOT` |
| 日志里有 `deep C-states (C1E/C6+) disabled on 0 cpu states: POLL C1` | 正常：这个内核上的实例没有更深的空闲状态 |
| `/v1/responses` 不可用，服务日志里有 `OpenAI Responses API (/v1/responses) disabled`（以及 `API_RESPONSES_GUARD skipped (...)`） | 服务进程没有导入 openai 2.8.0：在两台节点上运行 `bash scripts/set_api.sh on`，再重启服务。重新运行 `write_pd_env.sh` 会去掉它写的两行 |
| 打开图片后，空缓存的第一次启动在 prefill 预热时停掉 | SGLang 的预热时限（缺省 1800 秒）比这次启动短：`pd.env` 里要有 `SGLANG_WARMUP_TIMEOUT=3600`，`set_vision.sh on` 会写入 |
| 请求返回 HTTP 5xx，prefill 日志里有 `DSV41_NONFINITE_LOGITS` 行 | 首 token 的 logits 含 NaN 或 inf；只有这个请求失败（两个请求一起算时两个都失败），现场存在 `DSV41_PF_NONFINITE_DIR` 下。重发请求即可 |

## 仓库布局

| 路径 | 内容 |
|---|---|
| [README.md](README.md)、[README.zh-CN.md](README.zh-CN.md) | 本教程（英文、中文） |
| [config/versions.env](config/versions.env) | 所有锁定的版本和 commit、预期的哈希 |
| [config/model.lock.json](config/model.lock.json) | 锁定 revision 的 85 个文件及其大小和哈希（来自 Hugging Face） |
| [config/user-data.sh](config/user-data.sh) | EC2 user-data：`/mnt/nvme` 上的 RAID0、`vm.max_map_count` |
| [scripts/common.sh](scripts/common.sh) | `DSV41_ROOT` 下的目录布局 |
| [scripts/setup_host.sh](scripts/setup_host.sh)、[check_host.sh](scripts/check_host.sh) | 主机准备；只读的主机检查 |
| [scripts/download_model.sh](scripts/download_model.sh)、[verify_model.py](scripts/verify_model.py) | 下载和校验权重 |
| [scripts/setup_node.sh](scripts/setup_node.sh) | 服务软件 |
| [scripts/setup_ssh.sh](scripts/setup_ssh.sh)、[write_pd_env.sh](scripts/write_pd_env.sh) | driver 的 root SSH；插件的 `pd.env` |
| [scripts/prepare_node.sh](scripts/prepare_node.sh) | token map、decode store、对话模板 |
| [scripts/start_pd.sh](scripts/start_pd.sh)、[stop_pd.sh](scripts/stop_pd.sh) | 启动 / 停止（driver） |
| [scripts/smoke.py](scripts/smoke.py)、[data/gsm8k_test_first5.json](data/gsm8k_test_first5.json) | 冒烟测试 |
| [scripts/setup_agentx.sh](scripts/setup_agentx.sh)、[run_agentx_point.sh](scripts/run_agentx_point.sh)、[summarize_agentx.py](scripts/summarize_agentx.py) | AgentX 压测 |
| [scripts/build_evaldata.py](scripts/build_evaldata.py) | 插件 `evals_pd.sh` 用的精度数据 |
| [patches/layer1/](patches/layer1/README.zh-CN.md) | 第 1 层：基于 `6b157ec` 的 6 个补丁、`series`、`layer.env`（基础和结果 tree）、说明 |
| [scripts/apply_patches.sh](scripts/apply_patches.sh)、[set_vision.sh](scripts/set_vision.sh)、[set_api.sh](scripts/set_api.sh) | 把插件 checkout 切到某一层；在 `pd.env` 里打开或关掉图片输入，或打开或关掉 openai 2.8.0 目录和 Responses 上限 |
| [scripts/structured_output_example.py](scripts/structured_output_example.py) | 客户端做的结构化输出（第 7 步） |
| [CHANGELOG.md](CHANGELOG.md) | 各层及其改动 |
| [requirements/](requirements/) | 实测时服务 venv 和压测客户端的包清单（参考） |
| [results/](results/) | 我们的实测：AgentX（1214 和原版模型）、精度、接口行为、耗时、第 1 层 |
| [deploy/eks/](deploy/eks/README.zh-CN.md) | 在 Amazon EKS 上部署：手册、脚本、manifest、镜像构建、验证检查 |
| [NOTICE](NOTICE)、[PROVENANCE.md](PROVENANCE.md)、[LICENSE](LICENSE) | 内容出处、第三方来源、许可证 |

## 相关资源

- [qingzwang/sglang-neuron，6b157ec 的 tools/dsv41/README.md](https://github.com/qingzwang/sglang-neuron/blob/6b157ecca309b68fd8ff14f02eec9066b4a59a3d/tools/dsv41/README.md)：
  本教程的来源：设计、发布开关、测试、预期数字、已知问题
- [Hugging Face 上的 deepseek-ai/DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214)
- [sgl-project/sglang](https://github.com/sgl-project/sglang)、[sgl-project/sglang-neuron](https://github.com/sgl-project/sglang-neuron)
- [SemiAnalysisAI/InferenceX](https://github.com/SemiAnalysisAI/InferenceX)（AgentX）
- [Amazon EC2 Capacity Blocks for ML](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html)

## 许可证

Apache-2.0，见 [LICENSE](LICENSE)。内容是我们对 [qingzwang/sglang-neuron](https://github.com/qingzwang/sglang-neuron)
（Apache-2.0）的再整理；第三方来源见 [NOTICE](NOTICE)。模型权重由 DeepSeek 以 MIT 许可证发布，不包含在本仓库中。
