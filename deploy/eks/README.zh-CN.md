# 在 Amazon EKS 上部署 DeepSeek-V4.1-Flash-1214 1P1D（trn2、DRA、ALB）

[English](README.md)

本手册把[主教程](../../README.zh-CN.md)的 1 prefill + 1 decode 服务部署到 Amazon EKS 上，从空集群开始，一直到经
Application Load Balancer（ALB）发请求。服务代码是主教程的第 1 层（[patches/layer1](../../patches/layer1/README.zh-CN.md)），
打包进容器镜像。集群用 EKS 托管节点组、Neuron 和 EFA 的动态资源分配（DRA）驱动，模型放在 Amazon S3。做法遵循
[Neuron EKS 文档](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/index.html)和
[Amazon EKS 用户指南](https://docs.aws.amazon.com/eks/latest/userguide/)。

服务程序、启动参数、模型和实测行为都与主教程相同。本手册只写在 Kubernetes 上变了的部分：基础设施、镜像、清单和
负载均衡器。请先读主教程的[限制](../../README.zh-CN.md#限制)。

> [!IMPORTANT]
> **哪些实际跑过，哪些只是文档。** 每一步都有一行状态：
>
> - **已实测验证**：我们用本目录的文件跑过这一步并检查了结果（[验证情况](#验证情况)）。
> - **仅文档**：按 AWS 和 Neuron 文档写成，我们没有运行。
>
> 2027-01-01 至 01-02 用 EKS 1.37 和 Capacity Block 上的 2 台 trn2.48xlarge 验证，包括一次按本手册命令的从零重建。
> 第 1～3 项通过；第 4 项在第一轮滚动重启的一个子项上判 FAIL；第 6 项在严格的“无手册外改动”检查上判 FAIL，原因在我们的测试环境，与本手册无关；
> 第 7 项判 FAIL，原因是 EKS 自己创建的一个 access entry 和镜像里的第三方文件（[验证情况](#验证情况)）。

## 目录

- [概览](#概览)
- [验证情况](#验证情况)
- [前提条件](#前提条件)
- [参数](#参数)
- [第 1 步：IAM 角色](#第-1-步iam-角色)
- [第 2 步：集群和 CPU 节点组](#第-2-步集群和-cpu-节点组)
- [第 3 步：trn2 启动模板](#第-3-步trn2-启动模板)
- [第 4 步：控制器和 DRA 驱动](#第-4-步控制器和-dra-驱动)
- [第 5 步：Capacity Block 上的 trn2 节点组](#第-5-步capacity-block-上的-trn2-节点组)
- [第 6 步：构建并推送镜像](#第-6-步构建并推送镜像)
- [第 7 步：把模型放到 S3](#第-7-步把模型放到-s3)
- [第 8 步：部署 prefill、decode 和 balancer](#第-8-步部署-prefilldecode-和-balancer)
- [第 9 步：ALB](#第-9-步alb)
- [第 10 步：发请求和验证](#第-10-步发请求和验证)
- [扩展到多套 PD 和多个可用区](#扩展到多套-pd-和多个可用区)
- [GPU 节点组（未测试）](#gpu-节点组未测试)
- [备选：用 device plugin 代替 DRA](#备选用-device-plugin-代替-dra)
- [把已有节点加入 EKS](#把已有节点加入-eks)
- [运维](#运维)
- [清理](#清理)
- [故障排查](#故障排查)
- [文件](#文件)
- [参考资料](#参考资料)

## 概览

```
客户端 ──> ALB（面向公网，HTTP :80，空闲超时 540 秒，按在途请求最少分发）
             │  目标类型 ip
             ▼
        balancer pod ×2（CPU 节点组，每个节点一个，:8000）
             ├──> Service dsv41-prefill :30000（bootstrap :8998）──> prefill pod（trn2 节点 A）
             └──> Service dsv41-decode  :30001                  ──> decode pod （trn2 节点 B）
        prefill ══ KV 经 NIXL LIBFABRIC / EFA（每台 16 个 efa-only 接口）══> decode
```

**一套 PD** 指一个 prefill pod、一个 decode pod，加上为它们服务的 balancer。一套 PD 放在一个可用区（AZ）里：EFA
流量不出 AZ，Capacity Block 也只在一个 AZ。

| 组成 | Kubernetes 对象 | 运行位置 |
|---|---|---|
| 系统组件：CoreDNS、AWS Load Balancer Controller | EKS 插件、Helm release | CPU 节点组：PD 所在 AZ 的 2 台 m7i.xlarge |
| Neuron DRA 驱动、EFA DRA 驱动 | DaemonSet（Helm） | 只在 trn2 节点上 |
| balancer | 2 副本的 Deployment，每台 CPU 节点一个；PodDisruptionBudget；ClusterIP Service | CPU 节点组 |
| prefill、decode | 各一个单 pod 的 Deployment，各一个 headless Service；经 DRA 各拿 16 个 Neuron 和 16 个 EFA 设备；模型和缓存放在节点的 NVMe RAID0 上 | trn2 节点组：Capacity Block 上的 2 台 trn2.48xlarge，打了只给这两个 pod 用的污点 |
| 入口 | `alb` 类的 Ingress，由 AWS Load Balancer Controller 创建 | 跨两个 AZ 的 ALB（ALB 至少要两个 AZ） |

为什么这样选：

- **托管节点组**：AMI、启动引导、滚动更新，以及 Capacity Block 到期前的排空，都由 EKS 处理
  （[ML 节点组](https://docs.aws.amazon.com/eks/latest/userguide/ml-node-groups.html)）。
- **DRA**：Kubernetes 1.34 及以上新部署推荐的方式，Neuron
  （[Neuron DRA](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/dra.html)）和 EFA
  （[管理 EFA 设备](https://docs.aws.amazon.com/eks/latest/userguide/device-management-efa.html)）都是。
- **其余组件都放 CPU 节点组**：trn2 节点打了污点，只跑 prefill 和 decode。CoreDNS 是 EKS 插件，但它的 pod 跑在工作节点上，
  不在控制平面里；它需要没有这个污点的节点，负载均衡器控制器和 balancer 也一样。
- **prefill 和 decode 用 pod 网络，不用 `hostNetwork`**：EFA DRA 驱动拒绝给 `hostNetwork` 的 pod 分配 EFA 设备。每个 pod
  从 VPC CNI 拿一个 VPC 地址。KV 记录走 claim 移进 pod 的 EFA 设备，NIXL 用 LIBFABRIC 后端，与裸机相同；只有 NIXL 的
  初始交换、bootstrap 端口和 HTTP 经 pod 地址走 TCP。Service 是 headless 的，名字直接解析到 pod 地址，pod 的每个端口都能访问。
- **balancer 前面用 ALB**：ALB 按请求分发，把每个新请求交给在途请求最少的 balancer，balancer 要被替换时停止给它发新请求。
  多套 PD 共用一个地址时这几点很重要（[扩展](#扩展到多套-pd-和多个可用区)）。

## 验证情况

我们在 us-east-2 按本手册验证：EKS 1.37，AL2023 Neuron AMI release 1.37.4-20261225，Capacity Block 上 2 台
trn2.48xlarge，2 台 m7i.xlarge CPU 节点，chart 版本见[前提条件](#前提条件)，VPC 只有公有子网（[前提条件](#前提条件)里的
验证做法），`VISION=on`。验收标准在第一次测量前写定，之后没有为了把 FAIL 变成 PASS 改过。

一共两轮：

- **第一轮**（2027-01-01 至 01-02）：一边写手册一边建集群，线上做过多处修正。
- **从零重跑**（2027-01-02）：先用 `teardown.sh --yes` 删掉手册创建的全部资源（保留 ECR 仓库、S3 里的模型和 Elastic
  IP），再在新节点上按本手册的命令从第 1 步跑到第 10 步，包括构建并推送镜像（新 tag）、下载并上传模型。编译缓存和
  派生缓存都没有恢复。下面各步的时间都是这一轮的。第 1、3、6 项按这一轮判定；第 2、5 项没有重跑。

| 项目 | 结果 | 数字 |
|---|---|---|
| 1. 集群和节点：Capacity Block 上的托管节点组里 2 台 trn2 节点 Ready；每台由 DRA 发布 16 个 Neuron 和 16 个 EFA 设备；NVMe RAID0 已挂载；PD 所在 AZ 有 2 台 CPU 节点 Ready；CoreDNS 分布在两台 CPU 节点上 | **PASS**（两轮） | 每台 trn2 节点：DRA 发布 16 个 Neuron 和 16 个 EFA 设备，与主机上的设备数相同；4 块 NVMe 组成 RAID0；没有 device plugin；每台 CPU 节点一个 CoreDNS 副本 |
| 2. 镜像：两台普通 trn2 主机上的容器 PD 对能回答文本请求、图片请求，16 条门禁提示词的首 token 与参考一致 | **PASS**（第一轮） | 门禁 16/16；文本和图片请求正常；容器不是特权容器，除 `IPC_LOCK` 外去掉了所有 capability。用的是第一轮的镜像；从零重跑用同样的脚本构建并推送了新镜像，没有重做裸机测试 |
| 3. 经 ALB：主 README 的每个请求示例，16 条门禁提示词的首 token 与参考一致 | **PASS**（两轮） | 从零重跑：门禁 16/16，在两个 PD pod 都 Ready 后 5 秒发出，balancer 的请求 trace 证明在它之前没有模型请求；README 示例 26/26；结构化输出 JSON 10/10、工具调用 10/10；冒烟测试通过 |
| 4. ALB：沉默超过 60 秒的非流式请求能完成；流式请求中途客户端断开后 decode 释放该请求；balancer 滚动重启和排空一台 CPU 节点时没有请求失败 | **FAIL**（第一轮的子项 4.c） | 从零重跑全部通过：配置与第 9 步一致；沉默请求 254.5 秒没有任何字节，之后返回 30000 个 token；在 597 个 token 时断开，decode 立刻释放请求；滚动重启：4/4 条长流、245/245 个短请求成功；排空 CPU 节点：4/4 条长流、588/588 个短请求成功。第一轮：除 4.c 外同样通过，见下文 |
| 5. AgentX c16，15 分钟（只记录，不设门槛） | 已记录（第一轮） | 输出 494.9 tok/s，TPOT p50 13.28 毫秒，TTFT 均值 0.867 秒、p90 1.390 秒，成功 472 个请求，0 个错误，缓存命中率 0.961。在 decode 节点上以 Job 运行，打集群内的 balancer Service，**没有经过 ALB**，数字不能和主教程的基准表直接比较 |
| 6. 从零开始：只用本手册的文件和命令，节点是新的，不恢复任何缓存 | **FAIL**（子项 6.a） | 没有恢复派生缓存和编译缓存，由服务自己生成（prefill weight cache 869 GB，decode weight store 1176 GB）：PASS。6.a，严格的“无手册外改动”检查：未满足，见下文 |
| 7. 发布前的安全检查（仓库内容、IAM、ECR、S3、endpoint、pod 权限、镜像） | **FAIL**（7.e、7.h） | `validate/security_scan.sh`、`aws_security_checks.sh`、`image_scan.sh`，针对从零重跑的环境：仓库内容、IAM、ECR、S3、endpoint、pod 权限、IMDSv2 和安全组通过；三个子项不通过，见下文 |
| 仅文档：私有子网加 NAT（以及与之配套的 `ALB_SUBNET_IDS`）、HTTPS、GPU 节点组、多套 PD 和多个 AZ、device plugin 备选、已有节点加入；`build_push.sh check` | 仅文档 | 没有运行 |

**第 4 项为什么是 FAIL。** 第一轮的滚动重启检查写的是：至少一条长流要在旧 balancer pod 的 `deletionTimestamp` 之后
结束。Kubernetes 把这个字段设为删除请求时刻加宽限期（这里是 900 秒），到点就强制杀掉 pod，所以经旧 pod 的流不可能在
它之后结束。按这条原文，4.c 判 FAIL。独立复核维持 FAIL，我们没有在测量后放宽规则。4.c 的其余条件都满足：4/4 条长流、
260/260 个短请求成功。之后的运行用的是测量前写定的更严格判据：每条流对应到它的 balancer pod，要在该 pod 收到停止信号、
它的 ALB 目标开始 draining 之后才结束。按这个判据，第一轮的第二次滚动重启、第一轮的排空，以及从零重跑的滚动重启和
排空都通过。这些只作记录，不改变 4.c 的判定。

**第 6 项为什么是 FAIL。** 从零重建只用了本手册的文件和命令，节点是新的，没有恢复缓存。严格的“线上状态不能来自手册
之外”检查没有满足，原因在我们的测试环境，与本手册无关。

**第 7 项为什么是 FAIL。** 三个子项按原文不通过。它们都不是本部署的凭证，我们也没有在测量后放宽规则：

- **access entry（7.e）**：检查要求恰好是管理员角色和两个节点角色。EKS 会在每个集群里再建一个 entry，给它的服务关联
  角色 `AWSServiceRoleForAmazonEKS`（Kubernetes 组 `eks:managed`，供 Cluster Insights、Pod Identity 和 EKS 事件使用）。
  只有 EKS 能扮演这个角色。我们没有删除它。
- **镜像里没有权重（7.h）**：镜像里有一个 `*.safetensors` 文件，是 Python 包 `compressed-tensors`（SGLang 的依赖）自带的
  1.4 MB Hadamard 矩阵表，不是模型权重。
- **DLC 之上新增的层里没有密钥（7.h）**：密钥模式命中 87 处，全部在第三方包和 SGLang 源码里。其中 85 处是公开的测试
  数据和名字：PyCryptodome 自测用的私钥、SGLang 一个测试里的 PEM 标记串、一个编译库里的 `hf_hub` 符号名、
  代码里的 AWS 密钥参数名、`token:` 类型注解。另外 2 处是 `transformers` 在 `testing_utils.py` 及其 `.pyc` 里自带的
  同一个 Hugging Face 测试令牌，上游说明它只能在其沙箱 CI 上用。我们没有核实它是否仍然有效。它只在私有镜像里，
  不在本仓库里；以后构建镜像时应把它去掉。

从零重跑中做的修正。每一项都已改进本目录，受影响的步骤用修正后的文件重跑过：

| 步骤 | 问题 | 修正 |
|---|---|---|
| 第 5 步 | 第一次主机检查返回空时 `check-trn2-node.sh` 没有输出结果就退出，节点组步骤报 2 台中 1 台通过 | 检查会重试主机检查，并报告空结果 |
| 第 6 步 | 构建机没有 trn2 设备，`build_push.sh all` 停在 `check`；`scan` 在 ECR 建好扫描之前就查询 | 手册改为不带 `check` 逐个运行 `build repo push scan`；`scan` 等推送时的扫描出现 |
| 第 7 步 | debug 容器里没有 `ensurepip`，下载工具的 venv 建不起来 | 先装 `python3-venv` |
| 清理 | trn2 实例还在终止时，CLI 的等待在 20 分钟后放弃 | 最多等 60 分钟，并能接着等已经开始的删除 |
| 第 10 步 | API server 会断开长时间的 `kubectl logs -f`，检查可能漏掉日志行 | `trace_follow.sh` 和 `alb_checks.py` 从断开前的最后一行接着跟，并记录每次重连；门禁检查在 PD 重启后重做，trace 从 Ready 之前开始跟 |

另有两处偏差，都记在运行记录里：第 7 步是在 teardown 之前、在第一轮集群的一台 trn2 节点上跑的（控制机的磁盘对 510 GB
太慢）；一次滚动重启运行因操作命令误停了它的日志跟踪而作废，之后重跑。

**从零重跑之后的改动。** 最终评审给下面这些文件加了防护检查。检查只会在参数错误、或遇到不是本手册创建的同名资源时，在做任何
改动之前让脚本停下；通过检查的运行和以前做的事完全一样。完整重建用的不是这些版本。每个文件都在从零重跑的环境上以安全
方式运行过。需要错误或外来资源的情况，用一个测试替身挡在 AWS CLI、kubectl、eksctl、helm 和 docker 前面：它返回改过的
回答，并拦下所有会改动资源的调用：

| 文件 | 防护检查 | 怎么检查的 |
|---|---|---|
| `scripts/01-create-cluster.sh` | 除非 `ADMIN_CIDR` 是本机公网 IPv4 地址的 `/32`，否则停止（以前只给警告） | 乱填的值、一个 `/24`、`0.0.0.0/0`、一段大于 255 的地址、另一台机器的 `/32` 都在改动前停止；相符的 `/32` 在现有集群上重跑检查到 `CREATE_CLUSTER OK`。这次重跑发现 `aws-node` 检查只数了 CPU 节点，现在改为数所有节点 |
| `iam/create-iam.sh`、`scripts/02-trn2-launch-template.sh` | 同名的角色、策略、安全组或启动模板，如果没有脚本创建时打的标签，或带有脚本不会加的策略或规则，就拒绝；`--check` 只跑这项检查 | 用 `--check` 对现有环境（`create-iam.sh` 拒绝了两个节点角色，它们带有脚本不会授予的策略；`02` 通过）和一个不存在的集群名（两者都通过）各跑一次；`02` 另外完整跑了一次（没有产生新的启动模板版本） |
| `scripts/teardown.sh` | 启动模板、EFA 安全组、IAM 角色和控制器策略只有带这些标签才删除；其他的报告 `NOT OWNED` 并保留不动 | 用 `--plan` 对现有环境和一个不存在的集群名各跑一次 |
| `scripts/05-deploy-workloads.sh` | ALB 的子网来自新参数 `ALB_SUBNET_IDS`（节点用私有子网时必填）：至少两个子网，每个 AZ 一个，每个都有路由到互联网网关。设置了 `ALB_INBOUND_CIDRS` 时必须等于 `ADMIN_CIDR`，且 `ADMIN_CIDR` 必须是集群 endpoint 放行的地址 | 当前版本：在现有集群上用默认值、设置 `ALB_INBOUND_CIDRS=ADMIN_CIDR` 分别重新应用 `ingress`（Ingress 没有变化，两个目标都健康）。上一个版本（只接受正好两个子网）：在现有集群上不设和设置 `ALB_SUBNET_IDS`（两个公有子网）分别重新应用 `ingress`。用测试替身（当前版本）：三个 AZ 的三个子网通过检查；一个子网、重复或不存在的子网、没有互联网网关路由的子网、`ALB_INBOUND_CIDRS=0.0.0.0/0` 或另一个 `/32`、与 endpoint 不一致的 `ADMIN_CIDR` 都在改动前停止。节点用私有子网的情况仅文档 |
| `scripts/lib.sh`、`scripts/01-create-cluster.sh`、`scripts/03-create-trn2-nodegroup.sh`、`scripts/teardown.sh` | 同名的集群或节点组，只有带着这些脚本创建时的标签和设置才会被沿用或删除：集群要有标签 `project=dsv41-eks`、由 eksctl 创建、`VPC_ID`、`K8S_VERSION` 一致；节点组要有标签，节点角色、容量类型、子网 `PD_SUBNET_ID`、标签一致，trn2 的还要启动模板一致。集群里如果还有其他节点组，`teardown.sh` 也会拒绝，因为删集群会把它一起删掉。只有“不存在”的回答才算不存在：`describe-cluster`、`list-nodegroups` 或 `describe-nodegroup` 的其他任何错误都会让脚本在改动前停止。`teardown.sh` 的这些查询（包括 trn2 节点组的状态）都在第一次删除之前；之后只有 `delete-nodegroup` 后的等待，它只在“不存在”时结束，其他错误最多重试 60 分钟。`03 --check` 只跑这项检查 | 现有环境：`01` 重跑到 `CREATE_CLUSTER OK`，`03 --check` 通过检查；当前版本的 `teardown.sh --plan` 通过检查，列出的计划和以前相同。用测试替身：每种不一致和读不懂的回答都让 `01`、`03 2` 和 `teardown.sh` 停止；被拒绝的 `describe-cluster` 让 `01` 停止；被限流的 `describe-nodegroup` 让 `03 2` 停止；被拒绝或被限流的 `describe-cluster` 或 `list-nodegroups`、被限流的 `describe-nodegroup` 都让 `teardown.sh --plan` 和 `--yes` 停止，全部在改动前。当前的 `teardown.sh`：两个节点组的归属查询都有回答、随后的状态查询被拒绝或被限流时，`--plan` 和 `--yes` 都在改动前停止；CPU 节点组的归属查询有回答、trn2 的被限流时，`--yes` 也在改动前停止。上一版在删除 Ingress 和命名空间之后才做这次状态查询。资源都属于本手册时，`--plan` 以 `TEARDOWN PLAN OK` 结束，`--yes` 走到第一个删除操作 |
| `scripts/04-install-controllers.sh` | 已有的 Pod Identity 关联必须指向预期的角色、没有目标角色、带标签 `project=dsv41-eks`（否则 `INSTALL_CONTROLLERS REFUSED`）；`--check` 只跑这项检查 | 现有环境跑 `--check`：两个关联都通过。用测试替身：换了角色、缺标签、带目标角色，都让完整运行在改动前停止 |
| `image/build_push.sh` | 已有的仓库如果属于别的账号、没有不可变 tag、没有推送时扫描或 KMS 加密，或者仓库策略允许所有人、别的账号，或允许一个 AWS 服务却没有 `aws:SourceAccount` 或 `aws:SourceArn` 条件，`repo` 和 `push` 都拒绝（`REPO REFUSED`，不推送）。只有 `RepositoryNotFoundException` 才算没有仓库；其他任何错误都会打印出来并让脚本停止。`push` 先做这项检查，所以运行它的机器需要 `ecr:DescribeRepositories`、`ecr:GetRepositoryPolicy` 和 `sts:GetCallerIdentity`（或设置 `AWS_ACCOUNT_ID`），用 `SKIP_LOGIN=1` 时也一样 | 对验证用的仓库实际跑 `repo`：`REPO_OK`；实际跑 `SKIP_LOGIN=1` 的 `push`：通过检查，停在本地没有该镜像这一步，什么都没推送。用测试替身：上面每种情况都让 `repo` 和 `push` 在调用 docker 之前停止；`SKIP_LOGIN=1` 时，被拒绝的 `DescribeRepositories`、`GetRepositoryPolicy` 或 `GetCallerIdentity` 都让 `push` 停止并打印 AWS 的错误，属于本账号的仓库则走到 docker；被拒绝的查询让 `repo` 停止，不创建仓库；只允许本账号，或允许带上述条件的 AWS 服务的策略通过 |
| `validate/aws_security_checks.py` | endpoint 检查还会把 `ADMIN_CIDR` 和运行检查的机器的公网 IP 对比 | 第 7 项用它重新跑过 |

## 前提条件

**AWS**

- 一个有 trn2.48xlarge 容量的账号和区域。本手册用一个含 2 台实例的
  **[Capacity Block for ML](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html)**。它只在一个
  AZ；PD 和 CPU 节点都放在这个 AZ。
- **网络（推荐做法）**：一个 VPC，在 Capacity Block 所在 AZ 有一个给节点用的**私有子网**，另有**两个 AZ 的公有子网**给
  ALB 用。节点经 **NAT 网关**和/或 **VPC 终端节点**访问 AWS：ECR（`ecr.api`、`ecr.dkr`）、S3（网关终端节点）、STS 和
  EKS Auth（`eks-auth`，Pod Identity 用）。有些镜像来自其他镜像仓库（Neuron chart 和控制器来自 Amazon ECR Public，DRANET 来自 EKS 的 chart
  镜像仓库），需要 NAT 网关（或者先复制到你自己的 ECR）。
  设 `PUBLIC_SUBNETS=false`，并把 `ALB_SUBNET_IDS` 设为那两个公有子网。这种做法仅文档。
- **我们这次验证实际用的做法**：测试 VPC 只有公有子网、没有 NAT 网关（`PUBLIC_SUBNETS=true`）。用多个网络接口启动的
  实例，EC2 不给它分配公网 IPv4 地址，所以每台 trn2 节点的主接口都关联了一个 Elastic IP
  （[scripts/attach-trn2-eip.sh](scripts/attach-trn2-eip.sh)，*仅用于验证*的步骤）。CPU 节点从子网拿公网地址。生产环境
  不要照搬。
- IAM 权限：创建 IAM 角色和策略、EKS 集群和节点组、启动模板、安全组和 ECR 仓库，能写入放模型的桶；新建桶时还要能建桶并设置它（第 7 步）。
- 服务配额：2 台按需 m7i.xlarge 和一个 ALB（trn2 实例由 Capacity Block 覆盖）。

**控制机**（执行命令的机器，Linux x86_64）

- AWS CLI v2（配好该账号的凭证）、`jq`、`git`、`curl`、`envsubst`（gettext）、`python3`。
- `eksctl`、`kubectl`、`helm`：[scripts/install-tools.sh](scripts/install-tools.sh) 把锁定版本的官方发布二进制装到
  `~/.local/bin`，逐个按发布的校验值核对（最后输出 `INSTALL_TOOLS OK`）。

**镜像构建机**：Linux x86_64，装有 Docker（buildx），Docker 根目录下约 80 GB 空闲，能访问 GitHub、PyPI 和
download.pytorch.org。构建不需要 Neuron 设备；trn2 节点也可以。镜像检查和裸机冒烟测试（第 6 步）需要 trn2 主机。

**版本**

| 组件 | 版本 |
|---|---|
| Amazon EKS | Kubernetes 1.37；插件 VPC CNI、CoreDNS、kube-proxy、Pod Identity Agent 的版本锁定在 [scripts/01-create-cluster.sh](scripts/01-create-cluster.sh) |
| trn2 节点 AMI | 1.37 的 EKS 优化 AL2023 Neuron AMI（`AL2023_x86_64_NEURON`）；创建时从 SSM 读取 release（我们用的是 1.37.4-20261225） |
| Neuron DRA 驱动 | `oci://public.ecr.aws/neuron/neuron-helm-chart` 1.12.1（驱动 1.5.1） |
| EFA DRA 驱动（DRANET） | `eks/aws-dranet` 1.0.4（驱动 v1.2.0-eksbuild.50） |
| AWS Load Balancer Controller | `eks/aws-load-balancer-controller` 3.8.0 |
| eksctl / kubectl / helm | v0.234.0 / v1.37.4 / v3.22.2 |
| 镜像基础 | Neuron SDK 2.34.0 的 torch-neuronx DLC，按 digest 锁定（[image/README.md](image/README.md)） |
| 服务代码 | qingzwang/sglang-neuron `6b157ec` + 第 1 层，与主教程相同（[config/versions.env](../../config/versions.env)） |

Neuron SDK 2.34.1 已发布，也有对应的 DLC。本手册仍用 2.34.0：插件按哈希锁定了它包装的 torch-neuronx 函数（主教程
[前提条件](../../README.zh-CN.md#前提条件)）。换到 2.34.1 之前要先测试。

## 参数

所有与站点相关的值都是一个文件里的参数。把 [scripts/env.example](scripts/env.example) 复制到**仓库之外**，填好，并在
每个 shell 里用 `EKS_ENV` 指向它：

```bash
git clone https://github.com/terrificdm/deepseek-v4.1-flash-sglang-neuron.git && cd deepseek-v4.1-flash-sglang-neuron
cp deploy/eks/scripts/env.example ~/dsv41-eks.env && vi ~/dsv41-eks.env
export EKS_ENV=~/dsv41-eks.env
set -a; source $EKS_ENV; set +a                   # 让下文的变量（$AWS_REGION、$NAMESPACE 等）在当前 shell 可用
bash deploy/eks/scripts/install-tools.sh          # INSTALL_TOOLS OK
```

| 变量 | 含义 |
|---|---|
| `AWS_REGION`、`CLUSTER_NAME`、`K8S_VERSION` | 区域、集群名、Kubernetes 版本（1.37） |
| `VPC_ID`、`PD_AZ`、`PD_SUBNET_ID` | VPC；Capacity Block 所在 AZ 和该 AZ 的子网（CPU 和 trn2 节点都放这里） |
| `ALT_AZ`、`ALT_SUBNET_ID` | 第二个 AZ 和子网（集群和 ALB 都需要两个 AZ） |
| `PUBLIC_SUBNETS` | 私有子网加 NAT 填 `false`（推荐）；公有子网做法填 `true` |
| `ALB_SUBNET_IDS` | ALB 用的公有子网，至少两个，每个 AZ 一个，逗号分隔；`PUBLIC_SUBNETS=false` 时必填；留空 = `ALT_SUBNET_ID,PD_SUBNET_ID` |
| `ADMIN_CIDR` | 唯一能访问集群 API endpoint 和 ALB 的地址：运行这些脚本的机器的公网 IPv4 地址，写成 `/32`（不是的话 `01-create-cluster.sh` 会停止） |
| `CPU_INSTANCE_TYPE`、`CPU_NODES` | CPU 节点组（m7i.xlarge × 2） |
| `TRN2_INSTANCE_TYPE`、`TRN2_NODES`、`TRN2_CAPACITY_RESERVATION_ID` | trn2 节点组和 Capacity Block ID |
| `TRN2_SSH_KEY_NAME` | 可选的应急 SSH 密钥；设了之后 22 端口只对 `ADMIN_CIDR` 开放 |
| `TRN2_EIP_ALLOCATION_IDS` | 只用于公有子网做法：给 trn2 节点的 Elastic IP |
| `MODEL_S3_URI` | 模型文件及其 `SHA256SUMS` 所在的 S3 前缀（以 `/` 结尾） |
| `IMAGE_URI` | 你 ECR 仓库里的服务镜像，按 digest 锁定（`...@sha256:...`） |
| `VISION` | 图片输入 `on` 或 `off` |
| `NAMESPACE` | 服务所在的 Kubernetes 命名空间（`dsv41`） |
| `LBC_CHART_VERSION`、`NEURON_HELM_CHART_VERSION`、`DRANET_CHART_VERSION` | 锁定的 chart 版本 |

脚本从 `aws sts get-caller-identity` 读取账号 ID，不存在文件里。每个脚本最后输出一行 `<名字> OK`（或检查结果）；
没有输出就停下来排查。

## 第 1 步：IAM 角色

**状态：** 已实测验证（第 1、3 项；第 7 项的 IAM 检查在发布前运行）

```bash
bash deploy/eks/iam/create-iam.sh            # CREATE_IAM OK
```

[iam/create-iam.sh](iam/create-iam.sh) 按最小权限创建这些角色：

| 角色 | 使用者 | 权限 |
|---|---|---|
| `<cluster>-node-cpu`、`<cluster>-node-trn2` | EC2 节点 | `AmazonEKSWorkerNodePolicy`、`AmazonEC2ContainerRegistryPullOnly`（没有 CNI、SSM 或 S3 权限） |
| `<cluster>-vpc-cni` | VPC CNI（`kube-system/aws-node`），经 Pod Identity | `AmazonEKS_CNI_Policy` |
| `<cluster>-aws-lbc` | AWS Load Balancer Controller，经 Pod Identity | 控制器发布的 v3.8.0 策略（[iam/](iam/)，按 sha256 核对） |
| `<cluster>-model-reader` | prefill 和 decode 的 pod（`<namespace>/dsv41-pd`），经 Pod Identity | 对模型前缀的 `s3:GetObject`，以及只限该前缀的 `s3:ListBucket` |

每个 Pod Identity 信任策略只接受本账号、本集群的 EKS Pod Identity 服务，并且只接受那一个命名空间和 service account。
集群服务角色由 eksctl 创建。

在做任何改动之前，脚本会拒绝已经存在、但没有它的标签（`project=dsv41-eks`、`eks-cluster=<cluster>`）或带有它不授予的
策略的同名角色或策略（`CREATE_IAM REFUSED`）。`create-iam.sh --check` 只跑这项检查。

## 第 2 步：集群和 CPU 节点组

**状态：** 已实测验证（第 1 项）

```bash
bash deploy/eks/scripts/01-create-cluster.sh    # CREATE_CLUSTER OK
aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER_NAME   # eksctl 没写 kubeconfig 时
```

[cluster/cluster.yaml.tpl](cluster/cluster.yaml.tpl)（eksctl）创建：

- 你 VPC 里的 EKS 1.37 控制平面，**公网 endpoint 只放行 `ADMIN_CIDR`**，同时开私有 endpoint（节点在 VPC 内访问 API）；
  除非 `ADMIN_CIDR` 是本机公网 IP 的 `/32`，脚本一开始就会停止；
- 只用 **EKS access entries** 认证（执行 eksctl 的身份成为集群管理员；其他主体用 access entry 添加）；用
  **EKS Pod Identity**，不用 IRSA（没有 OIDC provider）；
- 锁定版本的托管插件：Pod Identity Agent、**VPC CNI**（`efa-only` 接口需要 1.18.5 或更高；用自己的 Pod Identity 角色）、
  kube-proxy、**CoreDNS**（2 个副本放在 CPU 节点上，每个节点一个）；
- **CPU 托管节点组**：2 × m7i.xlarge，标签 `dsv41.io/pool=cpu`，只在 `PD_AZ`，200 GiB 加密 gp3 根卷（balancer 用服务镜像
  运行），IMDSv2 且跳数限制为 1，pod 读不到节点角色。

两台 CPU 节点都和 PD 在同一个 AZ，balancer 到服务程序的流量不出这个 AZ。用两台，是因为只有一台时，一次节点更新或
故障会让 balancer 和 CoreDNS 同时停掉。

脚本会检查集群、endpoint、access entry、插件、CPU 节点和 CoreDNS 的分布。已有的同名集群或 CPU 节点组必须带着脚本
创建时的标签和设置（集群：标签 `project=dsv41-eks`、由 eksctl 创建、`VPC_ID`、`K8S_VERSION`；节点组：同样的标签、节点角色、
容量类型、子网、标签），否则脚本在改动前停止（`CREATE_CLUSTER REFUSED`）。模板里关闭了控制平面日志（CloudWatch）；
生产环境请打开（模板里写了怎么开）。

实测（从零重跑）：15 分钟到 `CREATE_CLUSTER OK`。控制平面刚建好时 CoreDNS 显示 `DEGRADED`，要等 CPU 节点加入，
脚本会等它。

## 第 3 步：trn2 启动模板

**状态：** 已实测验证（第 1 项；从零重跑用的就是本步带 `vm.max_map_count` 开机服务的启动模板）

```bash
bash deploy/eks/scripts/02-trn2-launch-template.sh   # TRN2_LAUNCH_TEMPLATE OK
```

它创建 EFA 安全组 `<cluster>-trn2-efa`（放行与自身之间的全部流量；EFA 两个方向都需要）和启动模板 `<cluster>-trn2`
（[nodegroup/launch-template-data.json.tpl](nodegroup/launch-template-data.json.tpl)）。在做任何改动之前，它会拒绝没有
标签 `project=dsv41-eks` 的同名安全组或启动模板，以及带有它不会加的规则的安全组（`TRN2_LAUNCH_TEMPLATE REFUSED`）；
`--check` 只跑这项检查。启动模板的设置：

| 设置 | 值 | 原因 |
|---|---|---|
| `InstanceMarketOptions.MarketType` | `capacity-block` | 使用 Capacity Block 必须设置 |
| `CapacityReservationTarget` | `TRN2_CAPACITY_RESERVATION_ID` | 要启动到的预留 |
| `InstanceType` | `trn2.48xlarge` | 必须与预留一致 |
| 网络接口 | 第 0 张网卡 device 0：`interface`（主接口，走 IP 流量）；第 0 张网卡 device 1 和第 1～15 张网卡 device 0：`efa-only`；每个接口都带集群安全组和 EFA 安全组 | 与主教程节点一样 16 个 EFA 设备，只有一个接口占 IP 地址。eksctl 的 `efaEnabled` 建不出 `efa-only` 接口 |
| 元数据 | 必须用 IMDSv2，跳数限制 1 | pod 读不到节点角色 |
| 根卷 | 100 GiB gp3，加密 | 数据放在 NVMe RAID0 上 |
| user data，nodeadm `NodeConfig`（[nodegroup/user-data.mime](nodegroup/user-data.mime)） | `localStorage.strategy: RAID0` | 实例存储 NVMe 组成一个 RAID0，挂在 `/mnt/k8s-disks/0`（约 6.9 TB）；pod 把模型和缓存放在 `/mnt/k8s-disks/0/dsv41` |
| user data，shell 部分 | 开机服务 `dsv41-node-tuning`：每次开机设 `vm.max_map_count=1048576`、关闭 CPU 深度空闲状态，RAID0 挂好后创建数据目录 | 主教程在主机上做的设置；无特权容器两者都设不了（关闭深度空闲状态：插件实测 decode 每步 84.0 → 56.8 毫秒） |

模板里不写 AMI：节点组的 AMI 类型会选 EKS AL2023 Neuron AMI，上面已有 Neuron 驱动和 EFA 软件。

在这个 AMI 上发现的两点：

- `vm.max_map_count` 必须**每次开机**都设。AMI 的 `/etc/sysctl.conf` 设的是 524288，开机时 `systemd-sysctl` 在
  `/etc/sysctl.d` 之后应用它，所以 user data 只设一次的值在第一次重启后就丢了。因此 user data 装了上面的开机服务；
  `check-trn2-node.sh`（第 5 步）会检查这个值。
- 这个 AMI 开机参数里已有 `intel_idle.max_cstate=1 processor.max_cstate=1`，没有可关的深度空闲状态；开机服务找不到
  要关的状态，检查确认没有可用的深度空闲状态。

我们第一轮的节点来自更早的启动模板，那时还没有“每次开机都设置”的修正。这两台节点用
[scripts/apply-trn2-host-tuning.sh](scripts/apply-trn2-host-tuning.sh) 得到了同样的设置：它把当前 user data 里的开机服务
装到正在运行的节点上。新的启动模板版本只能通过滚动更新用到 Capacity Block 节点组上，而滚动更新需要块里有一台空闲
实例；两台节点都在运行时没有。从零重跑用的是本步的启动模板，已包含这个修正，`check-trn2-node.sh` 在两台新节点上都读到
`vm.max_map_count=1048576`。只有从旧版本启动模板起来的节点才需要 `apply-trn2-host-tuning.sh`。

## 第 4 步：控制器和 DRA 驱动

**状态：** 已实测验证（第 1 项）

```bash
bash deploy/eks/scripts/04-install-controllers.sh    # INSTALL_CONTROLLERS OK
```

[scripts/04-install-controllers.sh](scripts/04-install-controllers.sh) 按锁定版本安装：

- 负载均衡器控制器和 PD pod 的 service account `dsv41-pd` 的 Pod Identity 关联（命名空间和 service account 在这里创建）。
  这两个 service account 已有的关联必须指向预期的角色、没有目标角色、带标签 `project=dsv41-eks`，否则脚本在改动前停止
  （`INSTALL_CONTROLLERS REFUSED`）。`--check` 只跑这项检查；
- **AWS Load Balancer Controller**（2 个副本放在 CPU 节点上，用 Pod Identity，不用 IRSA 注解）；
- **Neuron DRA 驱动**，按 Neuron 文档的装法：
  `helm upgrade --install neuron-helm-chart oci://public.ecr.aws/neuron/neuron-helm-chart --set "draDriver.enabled=true"`。
  开了 DRA 后，chart 不再部署 Neuron device plugin。这个 chart 还会装 Neuron node problem detector（按上游要求是特权容器，
  自动恢复关闭）；
- **EFA DRA 驱动**（DRANET），按 EKS 文档的装法（`helm install aws-dranet eks/aws-dranet -n kube-system`），再加上对 trn2
  污点的容忍：`--set 'tolerations[0].key=aws.amazon.com/neuron' --set 'tolerations[0].operator=Exists'
  --set 'tolerations[0].effect=NoSchedule'`。这个 chart 默认不容忍自定义污点，不加的话它的 DaemonSet 上不了带污点的 trn2
  节点，节点就发布不出 EFA 设备。它会创建 DeviceClass `efa.networking.k8s.aws`（驱动 `dra.net`）。

这些节点上不要再装 Neuron device plugin 或 EFA device plugin：一个节点要么用 device plugin，要么用 DRA，不能两者都用。

**特权容器。** 这个集群里以特权模式运行的只有这些上游容器：VPC CNI add-on 的 `aws-node` DaemonSet（init 容器
`aws-vpc-cni-init` 和网络策略代理 `aws-eks-nodeagent`）、kube-proxy add-on、EKS Pod Identity Agent add-on（init 容器
`eks-pod-identity-agent-init`），以及 Neuron chart 的 `node-problem-detector`。Neuron DRA 驱动、DRANET、AWS Load Balancer
Controller、CoreDNS 和 prefill、decode、balancer 的 pod 都不是特权容器。

PD pod 用一个 `ResourceClaimTemplate` 申请设备
（[manifests/10-resourceclaimtemplate.yaml.tpl](manifests/10-resourceclaimtemplate.yaml.tpl)）：16 个 `neuron.aws.com` 类设备，
`NeuronConfig` 设 `logicalNeuronCore: 2`（服务程序用的 64 个逻辑核），以及 16 个 `efa.networking.k8s.aws` 类设备。每个
pod 还申请 `hugepages-2Mi`（EFA 需要大页；AMI 上的 EFA 安装程序开机时预留），部署时按节点报告的量取值。

## 第 5 步：Capacity Block 上的 trn2 节点组

**状态：** 已实测验证（第 1 项）

Capacity Block 必须已经开始，并且实例空闲。

```bash
bash deploy/eks/scripts/03-create-trn2-nodegroup.sh 2    # TRN2_NODEGROUP OK 2/2
```

[scripts/03-create-trn2-nodegroup.sh](scripts/03-create-trn2-nodegroup.sh) 按
[nodegroup/trn2-nodegroup.json.tpl](nodegroup/trn2-nodegroup.json.tpl) 创建托管节点组：容量类型 `CAPACITY_BLOCK`，AMI 类型
`AL2023_x86_64_NEURON`（release 从 SSM 读取），只用 `PD_AZ` 的子网，最小 0、最大 2，用第 3 步的启动模板，标签
`dsv41.io/pool=trn2`，污点 `aws.amazon.com/neuron=true:NoSchedule`。
集群，以及已存在的同名节点组，必须带着第 2 步和这个脚本创建时的标签和设置，否则脚本在改动前停止
（`TRN2_NODEGROUP REFUSED`）。`--check` 只跑这项检查。
节点自动修复是关闭的：修复后的节点是一台新实例，NVMe 是空的（冷启动约 95 分钟，见第 8 步）；而且两台实例都在运行时，
Capacity Block 里没有可用来替换的实例。需要换节点时手动做（见[运维](#运维)）。
`PUBLIC_SUBNETS=true` 时它会运行 [scripts/attach-trn2-eip.sh](scripts/attach-trn2-eip.sh)（**仅用于验证**；用私有子网时
跳过）。它会等到新的期望数量里每台实例都关联上 Elastic IP；没有公网地址就开机的节点加入不了集群（见[故障排查](#故障排查)）。然后等节点就绪，对每台运行 [scripts/check-trn2-node.sh](scripts/check-trn2-node.sh)：Ready、标签、污点、AZ、
容量类型、`hugepages-2Mi`、DRA `ResourceSlice` 里的 16 个 Neuron 和 16 个 EFA 设备、挂在 `/mnt/k8s-disks/0` 的 RAID0、
数据目录、`vm.max_map_count`、空闲状态（`CHECK_TRN2_NODE PASS <node>`）。节点 Ready 之后约一分钟 Neuron DRA 驱动才发布
设备，检查最多等 5 分钟。

再指定每台节点服务哪个角色。prefill 和 decode 的 Deployment 按这个标签选节点，所以每个角色的节点本地数据在重启后仍在
同一台节点上：

```bash
kubectl get nodes -l dsv41.io/pool=trn2
bash deploy/eks/scripts/label-pd-node.sh <节点 A> prefill
bash deploy/eks/scripts/label-pd-node.sh <节点 B> decode
```

**Capacity Block 到期**：EKS 会在节点组的 Auto Scaling 组里加一个定时动作，**在预留结束前 40 分钟**把节点组缩到 0；
EC2 在结束前 30 分钟开始终止实例。不要修改或删除这个定时动作。新节点是冷启动（第 8 步），安排启动时要算上这段时间。

实测（从零重跑）：节点组创建后约 4 分钟两台节点都 Ready，约 5 分钟通过检查（包括修好 `check-trn2-node.sh` 后的一次重跑）。
Capacity Block 里一台实例终止后，要过 21～22 分钟才空出位置。

## 第 6 步：构建并推送镜像

**状态：** 已实测验证：`build`、`repo`、`push`、`scan` 在从零重跑中于一台没有 Neuron 设备的 x86 主机上运行；`check` 和
裸机冒烟测试在第一轮于 trn2 主机上运行，用的是第一轮的镜像（第 2 项）

这一步不需要集群，第 8 步之前任何时候都可以做。在构建机上、本仓库的 checkout 里：

```bash
export AWS_REGION=<region> IMAGE_TAG=6b157ec-layer1-sdk2.34.0-$(date -u +%Y%m%dT%H%MZ)
bash deploy/eks/image/build_push.sh all     # BUILD_OK ...、IMAGE_CHECK_OK、PUSH_OK <仓库 URI>:<tag> <digest>
```

镜像的说明见 [image/](image/README.md)。简单说：

- 基础：Neuron SDK 2.34.0 的 torch-neuronx DLC，按 digest 锁定，Neuron 包版本与主教程的 DLAMI 相同；
- 主教程[第 3 步](../../README.zh-CN.md#第-3-步安装软件)和[第 1 层](../../README.zh-CN.md#打补丁)的软件，由
  [image/setup_image.sh](image/setup_image.sh)（`scripts/setup_node.sh` 的容器版）按 `config/versions.env` 的版本安装，检查也相同；
- 不含模型权重和节点本地数据；构建过程不加入任何凭证。镜像里的第三方包自带测试材料，其中包括 `transformers` 里的一个
  Hugging Face CI 测试令牌（见[验证情况](#验证情况)第 7 项）；
- ECR 仓库：私有、tag 不可变、推送时扫描、KMS 加密；每次构建用新 tag。已有的仓库如果没有这些设置、属于别的账号，或
  策略允许所有人、别的账号，或允许一个 AWS 服务却没有 `aws:SourceAccount` 或 `aws:SourceArn` 条件，`repo` 和
  `push` 会停止（`REPO REFUSED`）。

把 `PUSH_OK` 打印的 `<仓库 URI>@sha256:<digest>` 写进 `EKS_ENV` 文件的 `IMAGE_URI`。`check` 要在装有 docker 的 trn2 主机上
运行。构建机没有 Neuron 设备时，`all` 会停在 `check`；用同一个 `IMAGE_TAG` 逐步运行其余几步（见 [image/README.md](image/README.md)）：

```bash
for s in build repo push scan; do bash deploy/eks/image/build_push.sh $s || break; done   # BUILD_OK、REPO_OK、PUSH_OK、SCAN_OK
```

没有装 docker 的 trn2 主机时就跳过 `check`：第 8 步的 PD pod 是第一个在有设备的环境里导入 `torch_neuronx` 的，镜像有问题
时它们在启动时就会失败。

**裸机冒烟测试**（可选，在集群用镜像之前）：[image/smoke_baremetal.sh](image/smoke_baremetal.sh) 在两台普通 trn2 主机上把
镜像作为真实的 PD 对运行：主机网络，传入 16 个 Neuron 和 16 个 EFA 设备，只加 `IPC_LOCK`，NIXL 走 LIBFABRIC，用插件的
`serve_pd.sh` 启动，与 DLAMI 上完全一样。我们在主教程的两台节点被替换前跑过，配合
[validate/baremetal_checks.py](validate/baremetal_checks.py) 和 `run_api_checks.sh`（第 10 步）。
我们实际运行的顺序（`IMAGE` 设为按 digest 的镜像，`VISION=on`）：

```bash
S=deploy/eks/image/smoke_baremetal.sh
# prefill 主机                                  # decode 主机
bash $S prepare prefill                         bash $S prepare decode       # PREPARE_OK（decode 约 30 分钟）
bash $S serve prefill <PF IP> <DEC IP>          bash $S serve decode <PF IP> <DEC IP>
                                                bash $S balancer <PF IP> <DEC IP>
                                                bash $S ready <PF IP>        # READY <时间>
# 之后在 decode 主机上对 http://127.0.0.1:8000 运行 gate_first.py 和 readme_examples.py --only chat,chat_image，
# 在每台主机上运行 validate/baremetal_checks.py node，再 combine；最后两台主机都运行 bash $S stop
```

缓存为空时，decode 在服务容器启动后 8 分钟就绪；prefill 用了 48 分钟（decode 建 store 的同时，它在编译并生成 weight cache）。

实测：在 x86 主机上构建 10 分钟，含拉取基础镜像（从零重跑；在 trn2 主机上、基础镜像已拉好时 8 分钟）；推送和扫描 4 分钟；
镜像解压后约 20 GB，在 ECR 里 6.3 GB；在 trn2 节点上拉取 54～58 秒。

## 第 7 步：把模型放到 S3

**状态：** 已实测验证（从零重跑，按下文在 EKS 集群一台 trn2 节点的 debug 容器里运行；上传到同一个已开版本控制的前缀，
新的 `SHA256SUMS` 与原来的逐个文件一致）

pod 把模型从 `MODEL_S3_URI` 复制到节点的 NVMe，并按该前缀下的 `SHA256SUMS` 逐个文件核对。先在控制机上准备桶：

```bash
bash deploy/eks/scripts/create-model-bucket.sh create   # 新桶；MODEL_BUCKET OK <bucket>
bash deploy/eks/scripts/create-model-bucket.sh check    # 已有的桶（只读）；MODEL_BUCKET OK <bucket>
```

[scripts/create-model-bucket.sh](scripts/create-model-bucket.sh) 的 `create` 在 `AWS_REGION` 建 `MODEL_S3_URI` 所在的桶，
打开 Block Public Access 的全部四项、版本控制、默认加密 SSE-S3，并设桶策略
[iam/model-bucket-policy.json.tpl](iam/model-bucket-policy.json.tpl)（拒绝所有不走 TLS 的请求）。桶已存在时它拒绝执行。
`check` 读回这些设置，桶策略里有允许所有主体的语句时也判失败。我们在一个新建的空桶上运行了 `create` 和 `check`（都是
`MODEL_BUCKET OK`；不走 TLS 的请求被 `AccessDenied` 拒绝），之后删掉了这个桶；也在存放模型的桶上运行了 `check`。

然后把模型放上去（只需一次），
在一台 `/mnt/nvme` 下有约 520 GB 空闲的 Linux 机器上（例如主教程的 trn2 节点），以 root 执行，并使用有该桶写权限的凭证。
耗时取决于磁盘和网络：约 510 GB 写一次、读三次（核对、生成校验清单、上传）。

在按本手册建的 EKS 集群的 trn2 节点上，改用服务镜像的调试容器（节点自带的 Python 太旧，装不了锁定版本的下载工具），
把下载放在节点的 RAID0 上：

```bash
kubectl debug node/<trn2 节点> --profile=sysadmin --image=$IMAGE_URI -- sleep 7200
P=$(kubectl get pods -o name | grep node-debugger)                # 调试 pod，在 default 命名空间
git archive HEAD | kubectl exec -i $P -- bash -c 'mkdir -p /root/repo && tar -x -C /root/repo'
kubectl exec -it $P -- bash                                       # 镜像里的 root；然后 cd /root/repo
apt-get update && apt-get install -y python3-venv                 # 下载工具的 venv 需要 ensurepip
export MODEL_DIR=/host/mnt/k8s-disks/0/model-upload/DeepSeek-V4.1-Flash-1214
# 节点角色不能写 S3：在这个 shell 里导出你自己的短期凭证
# （例如控制机上 `aws configure export-credentials --format env` 的输出）
```

然后两种情况都执行：

```bash
# 按锁定的 revision 下载并核对（主教程第 2 步），然后生成校验清单并上传
bash scripts/download_model.sh --sha256                       # MODEL_OK
cd ${MODEL_DIR:-/mnt/nvme/dsv41/models/DeepSeek-V4.1-Flash-1214}
find . -type f ! -path './.cache/*' ! -path '*/__pycache__/*' -printf '%P\n' | sort | xargs -d '\n' sha256sum > /tmp/SHA256SUMS
wc -l /tmp/SHA256SUMS                                          # 85
aws s3 sync . $MODEL_S3_URI --exclude '.cache/*' --exclude '*__pycache__*'
aws s3 cp /tmp/SHA256SUMS ${MODEL_S3_URI}SHA256SUMS
```

在 EKS 节点上做完后删掉下载和调试 pod：在调试 pod 里 `rm -rf /host/mnt/k8s-disks/0/model-upload`，再 `kubectl delete $P`。

- 85 个文件，510,311,320,090 字节，revision `1589ebaa`（[config/model.lock.json](../../config/model.lock.json)）。Hugging Face
  的下载缓存（`.cache/`）和 `__pycache__` 是工具文件，不是模型内容。
- pod 经 `<cluster>-model-reader` 角色（第 1 步）读这个前缀；其他对象都没有权限。

实测（从零重跑，在 trn2 节点上）：下载并校验 3 分钟，生成校验和清单 7 分钟，上传 11 分钟（约 735 MiB/s）。pod 从 S3 复制到
节点（第 8 步）54 分钟，两台节点同时进行；最后两个约 101 GB 的文件复制得慢一些。

## 第 8 步：部署 prefill、decode 和 balancer

**状态：** 已实测验证（第 3 项、6.b、6.c）

```bash
bash deploy/eks/scripts/05-deploy-workloads.sh all     # DEPLOY OK all
kubectl -n $NAMESPACE get pods -o wide -w
```

[scripts/05-deploy-workloads.sh](scripts/05-deploy-workloads.sh) 按下面的顺序渲染并 apply：

| 部分 | 对象（[manifests/](manifests/)） |
|---|---|
| `pd` | ConfigMap `dsv41-pd-config`（`VISION`）和 `dsv41-pd-scripts`（[pd-start.sh](manifests/pd-start.sh)、[fetch-model.sh](manifests/fetch-model.sh)）；`ResourceClaimTemplate`；prefill 和 decode 的 Deployment 及其 headless Service（[20-pd-server.yaml.tpl](manifests/20-pd-server.yaml.tpl)） |
| `ingress` | ALB 的 Ingress（[40-ingress.yaml.tpl](manifests/40-ingress.yaml.tpl)，第 9 步），放在 balancer 之前，这样 balancer pod 创建时就带上 ALB 的就绪门 |
| `balancer` | balancer 的 Deployment、PodDisruptionBudget 和 Service（[30-balancer.yaml.tpl](manifests/30-balancer.yaml.tpl)） |

每个 PD pod 依次运行三个容器：

1. `fetch-model`（AWS CLI 镜像，Pod Identity）：把模型 `aws s3 sync` 到 `/mnt/k8s-disks/0/dsv41/models`，再按 `SHA256SUMS`
   核对每个文件（`FETCH_MODEL OK`）。节点上已有核对过的副本时跳过。
2. `prepare`（服务镜像）：主教程[第 5 步](../../README.zh-CN.md#第-5-步生成节点本地数据)的节点本地数据：prefill 的
   token map；decode 的权重 store（约 25 分钟，1.1 TB）。已完整时跳过。
3. `server`：按 DLAMI 上 `write_pd_env.sh`、`set_api.sh on` 和 `set_vision.sh` 的写法生成 `pd.env`，然后启动插件的
   `serve_pd.sh <role>`。`startupProbe` 最多等 150 分钟；就绪检查用 `/health`，存活检查只看 TCP（1M token 的 prefill
   进行时 `/health` 可能很慢）。

调度和安全：PD pod 选 `dsv41.io/pool=trn2` 和自己的 `dsv41.io/pd-role`，容忍 Neuron 污点，两者不会在同一节点。它们
不用特权：丢掉所有 capability，只加 `IPC_LOCK`（EFA 和 Neuron DMA 要锁定内存），禁止提权，用 `RuntimeDefault` seccomp，
不挂 Kubernetes API token。设备来自 DRA claim。节点本地数据从 RAID0 按子目录逐个挂载（挂在镜像软件目录上会把软件盖住）。
balancer 没有任何 capability。

图片输入：`EKS_ENV` 文件里 `VISION=on`（我们的实测；同[打开或关掉图片](../../README.zh-CN.md#打开或关掉图片)）。要改，设好
`VISION`，运行 `05-deploy-workloads.sh pd`，再重启两个 PD Deployment。

新节点上的启动时间（从零重跑实测，NVMe 为空，编译缓存为空）：

| 阶段 | prefill | decode |
|---|---|---|
| `fetch-model`（S3 复制 + sha256） | 54 分钟 | 54 分钟 |
| `prepare` | 9 秒（token map） | 19 分钟（weight store，1.2 TB） |
| `server` 到 Ready（prefill：weight cache 869 GB + 编译） | 42 分钟 | 8 分钟 |
| **从 `05-deploy-workloads.sh all` 到 pod Ready** | **98 分钟** | **83 分钟** |

编译缓存是在新节点上从空开始编译的，没有从备份恢复；派生缓存也没有恢复，由服务自己生成。
同一批节点、数据仍在 NVMe 上时重启（对两个 PD Deployment 做 `kubectl rollout restart`）：服务容器启动后 prefill 16.3 分钟、
decode 6.4 分钟 Ready；从执行命令到两个都 Ready 共 17 分钟。

## 第 9 步：ALB

**状态：** HTTP 已实测验证（第 4 项：从零重跑中全部 ALB 检查通过；因第一轮滚动重启的子项，第 4 项仍为 FAIL，见
[验证情况](#验证情况)）；HTTPS 为仅文档

`05-deploy-workloads.sh ingress`（包含在 `all` 里）apply Ingress 并打印 ALB 的属性。AWS Load Balancer Controller 创建的
ALB 设置如下：

| 设置 | 值 | 原因 |
|---|---|---|
| `scheme` | `internet-facing` | VPC 外能访问 |
| `inbound-cidrs` | `ADMIN_CIDR` | 只有你的地址能访问（`ALB_INBOUND_CIDRS` 设成别的值，或 `ADMIN_CIDR` 不是集群 endpoint 放行的地址时，脚本停止） |
| `subnets` | `ALB_SUBNET_IDS`（公有子网时留空：`ALT_SUBNET_ID`、`PD_SUBNET_ID`） | ALB 需要至少两个 AZ 的公有子网，每个 AZ 一个（脚本逐个检查）；balancer 在 `PD_AZ` |
| `target-type` | `ip` | ALB 直接发给 balancer pod；pod 就绪门让新 pod 在 ALB 确认健康后才算就绪 |
| 监听器 | HTTP 80 | HTTPS 见下文 |
| 健康检查 | `/health`，每 10 秒 | balancer 回答时不调用服务程序 |
| `idle_timeout.timeout_seconds` | 540 | 小于 balancer 的 keep-alive 600 秒 |
| `load_balancing.algorithm.type` | `least_outstanding_requests` | 新请求交给在途请求最少的 balancer |
| `deregistration_delay.timeout_seconds` | 900 | 被替换的 balancer 还有这么长时间把流式请求发完 |
| `routing.http.drop_invalid_header_fields.enabled` | true | 丢弃格式不对的请求头 |

**空闲超时和长请求。** balancer（uvicorn）的空闲连接保持 600 秒，这个值写死在代码里。AWS 建议应用的空闲超时比 ALB
的长；否则 ALB 可能把请求发到 balancer 刚关掉的连接上，客户端收到 502。所以 ALB 的空闲超时是 540 秒。一条连接上
540 秒没有任何字节往来，ALB 就会关掉它：**非流式请求如果超过这个时间还没返回，会被断开**。长输出请用流式
（`"stream": true`），持续的事件会让连接保持活跃。

ALB 空闲超时是参数：在 `EKS_ENV` 文件里设 `ALB_IDLE_TIMEOUT_S`（ALB 允许 1～4000 秒），再运行 `05-deploy-workloads.sh ingress`。
它必须小于 balancer 的 keep-alive，这个值是 600 秒，写死在代码里（`sglang_neuron/disaggregation/balancer.py` 的
`timeout_keep_alive`）。要让沉默更久的非流式请求也能完成，先在 balancer 里调大这个值，再把 ALB 超时设成略小于它。

**滚动更新和排空。** pod 收到停止信号的同时 ALB 才得知它要下线。所以每个 balancer pod 先在 `preStop` 里等 30 秒，让 ALB
不再给它发新请求，然后有 900 秒（`terminationGracePeriodSeconds`，与注销延迟相同）把流式请求发完。Deployment 每次只替换
一个 pod（`maxUnavailable: 0`），排空节点时 PodDisruptionBudget 保证至少有一个 balancer 在运行。

```bash
kubectl -n $NAMESPACE get ingress dsv41     # ADDRESS：ALB 的 DNS 名，2～3 分钟后出现
ALB_URL=http://<ALB DNS 名>
curl -s $ALB_URL/health
```

**HTTPS**（仅文档，没有运行：我们没有域名和证书）。有域名和同区域的 ACM 证书时，在 Ingress 上加
`alb.ingress.kubernetes.io/certificate-arn: <证书 ARN>`、`alb.ingress.kubernetes.io/listen-ports: '[{"HTTP": 80}, {"HTTPS": 443}]'`、
`alb.ingress.kubernetes.io/ssl-redirect: "443"` 和 `alb.ingress.kubernetes.io/ssl-policy`，建一条指向 ALB 的 DNS 记录，用
`https://<你的域名>` 访问。

## 第 10 步：发请求和验证

**状态：** 已实测验证（第 3、4、5 项）

主教程的每个请求示例都能对着 ALB 用。把主教程[第 7 步](../../README.zh-CN.md#第-7-步发请求)里的 `U` 换成

```bash
U=$ALB_URL
M=deepseek-ai/DeepSeek-V4.1-Flash
```

包括 chat、思考模式、工具调用、客户端结构化输出、图片、`/v1/messages`、`/v1/responses`。

[validate/](validate/README.md) 里是我们跑的检查；每个最后输出 `<名字>_OK` 或 `<名字>_FAILED <检查项>`：

```bash
bash deploy/eks/validate/cluster_checks.sh <dir>                  # 第 1 项
bash deploy/eks/validate/trace_follow.sh start <trace dir>   # PD pod Ready 之前：跟随 balancer 的请求 trace
TRACE_DIR=<trace dir> PYTHON=<装有 openai 3.76.1 和 anthropic 2.25.0 的 venv>/bin/python \
  bash deploy/eks/validate/run_api_checks.sh $ALB_URL <dir> <ids dir> <carrots.jpeg> <model meta dir>   # 第 3 项
bash deploy/eks/validate/trace_follow.sh stop <trace dir>    # 第 3 项之后
python3 deploy/eks/validate/alb_checks.py cfg --out <dir>          # 第 4 项：ALB 配置
python3 deploy/eks/validate/alb_checks.py silent --url $ALB_URL --out <dir>
python3 deploy/eks/validate/alb_checks.py disconnect --url $ALB_URL --out <dir>
python3 deploy/eks/validate/alb_checks.py rollout --url $ALB_URL --out <dir>
bash deploy/eks/validate/respread.sh <dir>                        # 每次排空前：让 pod 回到两台 CPU 节点上
python3 deploy/eks/validate/alb_checks.py drain --url $ALB_URL --out <dir>
bash deploy/eks/validate/agentx_job.sh <dir>                      # 第 5 项：AgentX c16，900 秒，在 decode 节点上以 Job 运行
```

`alb_checks.py` 我们用的都是默认参数：Ingress `dsv41`，命名空间取 `NAMESPACE`，selector 为
`app.kubernetes.io/name=dsv41-decode` 和 `app.kubernetes.io/name=dsv41-balancer`，4 条 30000 token 的长流，`drain`
排空第一个 balancer pod 所在的节点。

- `run_api_checks.sh` 依次运行：16 条门禁提示词（`gate_first.py`：用提示词的 token id 调 `/generate`，temperature 0，生成
  1 个 token，与 [validate/gate_reference.json](validate/gate_reference.json) 比较）、README 的每个请求示例
  （`readme_examples.py`；测试图片是 checkpoint 里的 `inference/examples/images/carrots.jpeg`）、README 的结构化输出脚本和冒烟测试。
  门禁提示词的 token id 文件是插件测试工具的测试数据，不在本仓库里：`gate_first.py` 是给手里有这些文件的运维做回归检查用的。
- 门禁检查只有作为 PD pod Ready 之后的第一批模型请求才算数。单独重做它（我们的第一次 trace 跟踪被 API server 断开后
  就这样重做过）：`trace_follow.sh start <trace dir>`，重启两个 PD Deployment（[运维](#运维)），等两个都 Ready，再运行
  `gate_first.py --url $ALB_URL --ids-dir <ids dir> --out <dir>`、
  `gate_quiet.py --trace-dir <trace dir> --gate <dir>/gate_first.json --out <dir>` 和 `trace_follow.sh stop <trace dir>`。
- `<model meta dir>`：checkpoint 里除权重外的文件（`aws s3 sync $MODEL_S3_URI <dir> --exclude '*.safetensors'`），作客户端
  tokenizer 用。
- `alb_checks.py` 需要 `kubectl` 权限，包括 `kubectl exec` 进 balancer pod（pod 内的 TCP 探测记下它何时不再接受连接），
  以及 `aws elbv2 describe-target-health`（记下它的 ALB 目标何时开始 draining）。它在整个检查期间持续跟踪 decode 日志，
  并通过 `x-correlation-id` 请求头和 balancer 的请求 trace（balancer 日志里每个请求一行 JSON，不含提示词内容）把每条流
  对应到它的 balancer pod。
- 排空后被驱逐的 pod 会留在另一台 CPU 节点上；`respread.sh` 让 CoreDNS、负载均衡控制器和 balancer 回到两台节点上，
  使排空检查从正常的分布开始。
- AgentX 这类重负载客户端放在集群里跑（`agentx_job.sh`：在 decode 的 trn2 节点上跑一个 Job，不申请设备，打集群内的
  balancer Service），不要放在小的控制机上：AgentX 的数据集步骤占用超过 17 GB，把我们 30 GB 的控制机内存耗尽了。
  客户端机器内存够的话，`agentx_c16.sh` 可以经 ALB 跑同样的测试点。
- 我们第一次测第 4 项之后，balancer、Ingress 和 PD 的 manifest 改过（打开了 balancer 的请求 trace）：以后再改它们，
  四项 ALB 检查都要重做。

我们这一轮的结果见[验证情况](#验证情况)。

## 扩展到多套 PD 和多个可用区

**状态：** 仅文档

每套 PD 是同一个 AZ 里的一台 prefill 节点和一台 decode 节点。**一套 PD 不跨 AZ**：KV 交接走 EFA，EFA 只在一个 AZ 内。

要承接更多流量，就加 prefill 和 decode 服务器：

- **balancer 的限制是一个 AZ，不是一套。** balancer 的 `--prefill` 和 `--decode` 都可以给多个。每个请求，它挑在途
  prefill 最少的 prefill DP 副本，再另外挑在途请求最少的 decode 服务器，所以一个请求的 prefill 和 decode 可能来自不同的
  套。因此一个 balancer 只能列同一个 AZ 的服务器：一个 AZ 的 prefill 配上另一个 AZ 的 decode 会失败，因为走 EFA 的 KV
  交接跨不了 AZ。
- **同一 AZ 加服务器**：加 trn2 节点（扩大节点组或新建一个），用各自的名字和 Service 部署新增的 prefill、decode，再让这个
  AZ 的 balancer 启动时每个 prefill Service 给一个 `--prefill`、每个 decode Service 给一个 `--decode`。仓库里的
  `pd-start.sh` 只各传一个（`PREFILL_URL`、`DECODE_URL`），这种布局要改它的 balancer 启动命令。一个 balancer Deployment
  挂在所有服务器前面，按 prefill 和 decode 的实际负载分配，配比也不必是 1:1（例如 2 台 prefill 配 1 台 decode）。prefill
  把 KV 交给另一份部署里的 decode 这种情况我们没有测过：它要求这个 AZ 里所有 trn2 节点之间 EFA 都通（EFA 安全组允许组内
  全部流量），并且所有 prefill、所有 decode 的并行设置各自相同。
- **其他 AZ 的服务器**：在那个 AZ 建一个用该 AZ 容量的 trn2 节点组、一个 CPU 节点组，以及一个单独的 balancer
  Deployment：按 `topology.kubernetes.io/zone` 选这个 AZ，只列这个 AZ 的服务器。把该 AZ 的公有子网加进 `ALB_SUBNET_IDS`
  （每个 AZ 一个子网）。
- **所有 AZ 共用一个 ALB**：给每个 balancer pod 打一个共同的标签，Ingress 指向一个选中它们全部的 Service。这样所有 balancer
  都在同一个目标组里，`least_outstanding_requests` 会把每个新请求交给在途请求最少的 balancer。（一条规则后面挂多个目标组
  时，按固定权重分流，不看负载。）ALB 可以把请求发给另一个 AZ 的 balancer；只有 balancer 和它的 prefill、decode 服务器之间
  的流量必须留在一个 AZ。

balancer 副本之间没有共享状态（每个请求随机取一个 bootstrap room），所以一个 balancer Deployment 可以多开几个副本。每个副本
只统计自己的在途请求，所以“挑负载最低的”是每个副本各自判断。

## GPU 节点组（未测试）

**状态：** 仅文档。我们没有跑 GPU 节点。

在混部集群里，每种加速器用自己的托管节点组，打自己的标签和污点，每个 pod 只落到它要求的地方。
[nodegroup/gpu-nodegroup.example.json.tpl](nodegroup/gpu-nodegroup.example.json.tpl) 是一个未测试的示例：AMI 类型
`AL2023_x86_64_NVIDIA`，标签 `dsv41.io/pool=gpu`，污点 `nvidia.com/gpu`。

- 设备：GPU 用 NVIDIA DRA 驱动（或 NVIDIA device plugin）；EFA 用 EFA DRA 驱动，启动模板写法同第 3 步
  （[管理 NVIDIA GPU](https://docs.aws.amazon.com/eks/latest/userguide/device-management-nvidia.html)、
  [EFA 与 GPU 对齐](https://docs.aws.amazon.com/eks/latest/userguide/device-management-efa.html)）。
- 用 Capacity Block 时，照第 3 步的启动模板写法，容量类型用 `CAPACITY_BLOCK`。
- 本手册的镜像只能在 Neuron 上运行；GPU 负载需要自己的镜像。

## 备选：用 device plugin 代替 DRA

**状态：** 仅文档

只有用不了 DRA 时（Kubernetes 低于 1.34，或节点镜像不支持 DRA）才用 device plugin。一个节点要么用 device plugin，要么用
DRA 驱动，不能两者都用。

- Neuron：用 Neuron Helm chart 的 device plugin（分配相连的设备时再加 scheduler extension），见
  [Neuron Helm chart](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/helm-chart.html) 和
  [Kubernetes setup](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/setup.html)。trn2 默认 LNC 为 2。
- EFA：`helm install efa eks/aws-efa-k8s-device-plugin -n kube-system`。
- PD pod 里把 resource claim 换成 `aws.amazon.com/neuron: 16`、`vpc.amazonaws.com/efa: 16` 和 `hugepages-2Mi`，`requests`
  和 `limits` 都写。用 device plugin 时又可以用 `hostNetwork`。

## 把已有节点加入 EKS

**状态：** 仅文档

不想用托管节点组替换已有实例时，可以把它们作为**自管节点**加入集群。大致步骤：

1. 实例上要有为该集群配置好的 kubelet。最简单是用 EKS 优化 AMI：AL2023 上由 nodeadm 从 user data 读取 `NodeConfig`
   （集群名、API endpoint、证书颁发机构、service CIDR）
   （[创建自管 Amazon Linux 节点](https://docs.aws.amazon.com/eks/latest/userguide/launch-workers.html)）；Ubuntu 用 Canonical
   发布的 EKS 镜像（[创建自管 Ubuntu Linux 节点](https://docs.aws.amazon.com/eks/latest/userguide/launch-node-ubuntu.html)）。
   用其他镜像的实例（例如主教程的 DLAMI）要重装系统，或者自己安装节点组件。
2. 给实例一个节点 IAM 角色，并为这个角色创建类型为 `EC2_LINUX` 的 **access entry**
   （[创建 access entries](https://docs.aws.amazon.com/eks/latest/userguide/creating-access-entries.html)）。
3. 安全组：节点要能和集群安全组互通；保留 EFA 的自引用安全组。
4. 做第 3 步的主机设置（RAID0、`vm.max_map_count`、空闲状态），装 DRA 驱动（第 4 步），按第 5 步给节点打标签和污点，
   第 8 步照常部署。

这样节点的生命周期就归你管：AMI 和 kubelet 升级、排空，以及 Capacity Block 到期前的缩容（只有托管节点组由 EKS 代劳；
见 [ML 节点组](https://docs.aws.amazon.com/eks/latest/userguide/ml-node-groups.html)里自管节点的步骤和 AWS Node Termination
Handler）。AWS 之外的服务器见 [Amazon EKS Hybrid Nodes](https://docs.aws.amazon.com/eks/latest/userguide/hybrid-nodes-overview.html)。

## 运维

| 情况 | 怎么做 |
|---|---|
| 重启服务 | `kubectl -n $NAMESPACE rollout restart deployment/dsv41-prefill deployment/dsv41-decode`；在同一批节点上启动，复用 NVMe 上的模型和缓存（实测：执行命令后 17 分钟两个都 Ready） |
| 切换图片输入 | 设 `VISION`，运行 `05-deploy-workloads.sh pd`，重启两个 PD Deployment |
| 更新 balancer | `kubectl -n $NAMESPACE rollout restart deployment/dsv41-balancer`；正在进行的流式请求会完成 |
| trn2 节点被替换 | 新节点的 NVMe 是空的：给新节点打角色标签（`label-pd-node.sh`）；pod 重新复制模型并冷启动。公有子网做法还要再运行 `attach-trn2-eip.sh` |
| Capacity Block 到期 | EKS 在结束前 40 分钟把 trn2 节点组缩到 0；想自己选时间就提前运行 `03-create-trn2-nodegroup.sh 0` |
| 操作系统补丁 | 不要让 EKS 节点参加会重启机器的原地补丁（例如 Systems Manager 补丁基线加 `RebootIfNeeded`）：它不排空就重启节点，节点上的 PD 服务随之重启（数据还在 NVMe 上时 prefill 约 16 分钟）。改用新的 AMI release，通过节点组更新来更新节点（trn2 节点组要求 Capacity Block 里有一台空闲实例） |
| 基准测试和重负载客户端 | 放在集群里跑，例如 `validate/agentx_job.sh`，不要放在小的控制机上 |
| 日志 | `kubectl -n $NAMESPACE logs deploy/dsv41-prefill`（以及 `-c fetch-model`、`-c prepare`）；服务日志也在节点的 `/mnt/k8s-disks/0/dsv41/*/logs` 下 |

## 清理

**状态：** 已实测验证：从零重跑一开始就对第一轮的集群运行了 `teardown.sh --plan` 和 `--yes`（约 40 分钟，包括修好等待
之后的一次重跑）。从零重跑的环境保留运行

```bash
bash deploy/eks/scripts/teardown.sh --plan    # 只读：列出会删什么、保留什么；TEARDOWN PLAN OK
bash deploy/eks/scripts/teardown.sh --yes     # 执行删除；TEARDOWN OK
```

`kubectl` 必须指向 `EKS_ENV` 里的集群（脚本会核对 API endpoint，不一致就停止）。
[scripts/teardown.sh](scripts/teardown.sh) 按以下顺序删除：

1. Ingress（负载均衡控制器会删掉 ALB、目标组和它的安全组），然后是命名空间和其中的 PD、balancer pod；
2. trn2 节点组（实例终止，NVMe 上的节点本地数据随之消失）、启动模板和 EFA 安全组；
3. 集群，连同 CPU 节点组、插件和 Pod Identity 关联（`eksctl delete cluster`）；
4. 第 1 步的 IAM 角色和负载均衡控制器的策略。

启动模板、EFA 安全组、IAM 角色和策略只有带着脚本创建时打的标签才会删除；没有这些标签的同名资源报告 `NOT OWNED`，
保留不动。集群和它的节点组必须带着第 2 步和第 5 步创建时的标签和设置，集群里也不能有其他节点组（删集群会把它一起
删掉），否则脚本以 `TEARDOWN REFUSED` 停止，什么都不删。只有“不存在”的回答才算不存在：集群或节点组的查询因其他原因
失败（权限被拒、被限流）时，脚本同样在删除任何东西之前停止。这些查询都在第一次删除之前。`delete-nodegroup` 之后的
等待是唯一更晚的节点组查询：它只在“不存在”时结束，其他错误最多重试 60 分钟。

它保留以下资源，并在开始前和结束后检查它们仍然存在：

- **ECR 仓库和其中的镜像**（第 6 步）；
- **S3 桶和 `MODEL_S3_URI` 下的模型**及其 `SHA256SUMS`（第 7 步）；
- `TRN2_EIP_ALLOCATION_IDS` 里的 **Elastic IP 分配**（公有子网做法）：终止实例只会解除关联，地址仍然分配着、仍然计费，
  要释放请自己运行 `aws ec2 release-address`。

它不动 Capacity Block、VPC 和子网。它删掉的东西都不是重建所需的数据：从第 1 步重新按手册做即可，镜像和模型都还在，
第 6、7 步可以跳过。如果脚本报告负载均衡控制器留下了安全组，请手动删除。

## 故障排查

| 现象 | 原因和处理 |
|---|---|
| PD pod 一直 `Pending`，resource claim 没有分配 | 节点没有发布设备（`kubectl get resourceslices`）、缺 DeviceClass，或节点上在跑 device plugin |
| PD pod 报 `pod ... using host network can not claim host devices` | `hostNetwork` 的 pod 经 DRA 申请了 EFA 设备；PD pod 必须用 pod 网络 |
| 申请了 `hugepages-2Mi` 的 PD pod 一直 `Pending` | 节点没有 EFA 接口，或申请量超过节点可分配的 `hugepages-2Mi` |
| trn2 节点组报启动错误 | Capacity Block 还没开始或没有空闲实例，或者子网不在它的 AZ |
| trn2 节点加入了集群，但拉不了镜像、读不了 S3 | 没有出站路径：NAT 网关或 VPC 终端节点（公有子网做法下是还没关联 Elastic IP） |
| KV 交接失败（`Decode transfer failed`） | EFA 安全组缺少指向自身的入站或出站规则 |
| ALB 偶尔返回 502 | ALB 空闲超时没有小于 balancer 的 keep-alive 600 秒 |
| 长的非流式请求以 504 或连接关闭结束 | 沉默时间超过了 ALB 空闲超时（540 秒）：改用流式 |
| prefill 在第一次预热时停止 | `SGLANG_WARMUP_TIMEOUT` 必须是 3600（pod 里已设） |
| 没有 `/v1/responses` | `pd.env` 缺 `set_api.sh on` 写的两行；`pd-start.sh` 每次启动都会运行它 |

我们这一轮遇到的问题：

| 现象 | 原因和处理 |
|---|---|
| trn2 节点不发布 EFA 设备；`aws-dranet` DaemonSet 在它们上面是 0 个 pod | 这个 chart 默认不容忍自定义污点；`04-install-controllers.sh` 加了对 `aws.amazon.com/neuron` 的容忍 |
| 节点刚 Ready 时 `check-trn2-node.sh` 报 0 个 Neuron 设备 | Neuron DRA 驱动大约一分钟后才发布 `ResourceSlice`；检查最多等 5 分钟（`DRA_WAIT`） |
| 重启后 `vm.max_map_count` 变成 524288 | 开机时 AMI 的 `/etc/sysctl.conf` 覆盖了只设一次的值；启动模板的开机服务每次开机都会设置。从旧版本启动模板起来的节点：运行 `apply-trn2-host-tuning.sh <node>` |
| 公有子网做法：新的 trn2 节点一直加入不了集群；控制台日志里 nodeadm 约 10 分钟后在 EC2 `DescribeInstances` 上超时 | 实例开机时没有公网地址（有多个网络接口的实例不会分到公网地址）。运行 `attach-trn2-eip.sh`，再重启这台实例（重启不会失去 Capacity Block 里的位置） |
| 集群刚建好时 CoreDNS 是 `DEGRADED` | 还没有节点；CPU 节点加入后变为 `ACTIVE` |
| 读 decode 日志的检查漏掉了请求 | kubelet 在 10 MiB 时轮转容器日志；整个检查期间都要跟踪日志（`kubectl logs -f`），`alb_checks.py` 就是这样做的 |
| 跑 AgentX 时控制机内存耗尽 | 数据集步骤需要超过 17 GB；改用 `agentx_job.sh` 在集群里跑 |

服务程序本身的问题见主教程的[故障排查](../../README.zh-CN.md#故障排查)。

## 文件

| 路径 | 内容 |
|---|---|
| [scripts/env.example](scripts/env.example)、[scripts/lib.sh](scripts/lib.sh) | 参数；共用函数和派生的名字 |
| [scripts/install-tools.sh](scripts/install-tools.sh) | eksctl、kubectl、helm，带校验 |
| [iam/](iam/) | `create-iam.sh` 以及信任策略和权限策略；模型桶的桶策略 |
| [cluster/cluster.yaml.tpl](cluster/cluster.yaml.tpl) | eksctl：控制平面、插件、CPU 节点组 |
| [nodegroup/](nodegroup/) | trn2 启动模板数据、user data（NodeConfig + 主机设置）、节点组；GPU 示例（未测试） |
| [scripts/01-05](scripts/) | 各步骤：集群、启动模板、trn2 节点组、控制器、工作负载 |
| [scripts/check-trn2-node.sh](scripts/check-trn2-node.sh)、[apply-trn2-host-tuning.sh](scripts/apply-trn2-host-tuning.sh)、[label-pd-node.sh](scripts/label-pd-node.sh)、[attach-trn2-eip.sh](scripts/attach-trn2-eip.sh)、[create-model-bucket.sh](scripts/create-model-bucket.sh)、[teardown.sh](scripts/teardown.sh) | 节点检查、在运行中的节点上补主机设置、角色标签、Elastic IP（仅用于验证）、模型桶（`create`、`check`）、清理（`--plan` 只读，`--yes` 执行） |
| [image/](image/README.md) | Dockerfile、`setup_image.sh`、`build_push.sh`、`smoke_baremetal.sh` |
| [manifests/](manifests/) | ResourceClaimTemplate、PD 服务、balancer、Ingress、pod 用的脚本 |
| [validate/](validate/README.md) | 验证和安全检查 |

## 参考资料

- Neuron：[Amazon EKS](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/index.html)、
  [DRA](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/dra.html)、
  [Helm chart](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/helm-chart.html)、
  [EKS 前提条件](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/prerequisites.html)、
  [Deep Learning Containers](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/environments/dlc-images.html)
- Amazon EKS：[ML 节点组和 Capacity Blocks](https://docs.aws.amazon.com/eks/latest/userguide/ml-node-groups.html)、
  [管理 EFA 设备](https://docs.aws.amazon.com/eks/latest/userguide/device-management-efa.html)、
  [启动模板](https://docs.aws.amazon.com/eks/latest/userguide/launch-templates.html)、
  [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)、
  [Access entries](https://docs.aws.amazon.com/eks/latest/userguide/creating-access-entries.html)、
  [AWS Load Balancer Controller](https://docs.aws.amazon.com/eks/latest/userguide/lbc-helm.html)、
  [AI/ML 性能最佳实践](https://docs.aws.amazon.com/eks/latest/best-practices/aiml-performance.html)
- Elastic Load Balancing：[ALB 属性和空闲超时](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html)
