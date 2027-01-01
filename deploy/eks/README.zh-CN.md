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
> <!-- VALIDATION: pending。定稿步骤把这一行替换为日期、版本和一句话的证据摘要。 -->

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

<!-- VALIDATION: pending。定稿步骤按证据填写每一行（按登记的标准判 PASS/FAIL，附数字）；不能留下“待验证”。 -->

| 项目 | 状态 | 证据 |
|---|---|---|
| 1. 集群和节点：Capacity Block 上的托管节点组里 2 台 trn2 节点 Ready；每台由 DRA 发布 16 个 Neuron 和 16 个 EFA 设备；NVMe RAID0 已挂载；PD 所在 AZ 有 2 台 CPU 节点 Ready；CoreDNS 分布在两台 CPU 节点上 | <!-- VALIDATION: pending (item 1) --> 待验证 | |
| 2. 镜像：两台普通 trn2 主机上的容器 PD 对能回答文本请求、图片请求，16 条门禁提示词的首 token 与参考一致 | <!-- VALIDATION: pending (item 2) --> 待验证 | |
| 3. 经 ALB：主 README 的每个请求示例，16 条门禁提示词的首 token 与参考一致 | <!-- VALIDATION: pending (item 3) --> 待验证 | |
| 4. ALB：沉默超过 60 秒的非流式请求能完成；流式请求中途客户端断开后 decode 释放该请求；balancer 滚动重启和排空一台 CPU 节点时没有请求失败 | <!-- VALIDATION: pending (item 4) --> 待验证 | |
| 5. 经 ALB 跑 AgentX c16 15 分钟（只记录，不设门槛） | <!-- VALIDATION: pending (item 5) --> 待验证 | |
| 6. 验证用的是本手册的文件和命令，节点是新的，没有恢复任何派生缓存 | <!-- VALIDATION: pending (item 6) --> 待验证 | |
| 7. 发布前的安全检查（仓库内容、IAM、ECR、S3、endpoint、pod 权限） | <!-- VALIDATION: pending (item 7) --> 待验证 | |
| 仅文档：私有子网加 NAT、HTTPS、GPU 节点组、多套 PD 和多个 AZ、device plugin 备选、已有节点加入、清理 | 仅文档 | 没有运行 |

## 前提条件

**AWS**

- 一个有 trn2.48xlarge 容量的账号和区域。本手册用一个含 2 台实例的
  **[Capacity Block for ML](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html)**。它只在一个
  AZ；PD 和 CPU 节点都放在这个 AZ。
- **网络（推荐做法）**：一个 VPC，在 Capacity Block 所在 AZ 有一个给节点用的**私有子网**，另有**两个 AZ 的公有子网**给
  ALB 用。节点经 **NAT 网关**和/或 **VPC 终端节点**访问 AWS：ECR（`ecr.api`、`ecr.dkr`）、S3（网关终端节点）、STS 和
  EKS Auth（`eks-auth`，Pod Identity 用）。有些镜像来自其他镜像仓库（Neuron chart 和控制器来自 Amazon ECR Public，DRANET 来自 EKS 的 chart
  镜像仓库），需要 NAT 网关（或者先复制到你自己的 ECR）。
  设 `PUBLIC_SUBNETS=false`。
- **我们这次验证实际用的做法**：测试 VPC 只有公有子网、没有 NAT 网关（`PUBLIC_SUBNETS=true`）。用多个网络接口启动的
  实例，EC2 不给它分配公网 IPv4 地址，所以每台 trn2 节点的主接口都关联了一个 Elastic IP
  （[scripts/attach-trn2-eip.sh](scripts/attach-trn2-eip.sh)，*仅用于验证*的步骤）。CPU 节点从子网拿公网地址。生产环境
  不要照搬。
- IAM 权限：创建 IAM 角色和策略、EKS 集群和节点组、启动模板、安全组和 ECR 仓库，并能写入放模型的桶。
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
| trn2 节点 AMI | 1.37 的 EKS 优化 AL2023 Neuron AMI（`AL2023_x86_64_NEURON`）；创建时从 SSM 读取 release <!-- FILL: 实际用的 release --> |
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
| `ADMIN_CIDR` | 唯一能访问集群 API endpoint 和 ALB 的地址段 |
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

**状态：** <!-- VALIDATION: pending (items 1, 7) --> 待验证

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

测试账号里看到的账号特有副作用：节点启动后，账号的合规自动化（一个 SSM 接入 Lambda）给节点角色加挂了
`AmazonSSMManagedInstanceCore`。脚本本身不加这个策略。pod 用不到节点角色（IMDSv2 跳数限制为 1），所以保留未动；
请确认你的账号是否也会这样做。

每个 Pod Identity 信任策略只接受本账号、本集群的 EKS Pod Identity 服务，并且只接受那一个命名空间和 service account。
集群服务角色由 eksctl 创建。

## 第 2 步：集群和 CPU 节点组

**状态：** <!-- VALIDATION: pending (item 1) --> 待验证

```bash
bash deploy/eks/scripts/01-create-cluster.sh    # CREATE_CLUSTER OK
aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER_NAME   # eksctl 没写 kubeconfig 时
```

[cluster/cluster.yaml.tpl](cluster/cluster.yaml.tpl)（eksctl）创建：

- 你 VPC 里的 EKS 1.37 控制平面，**公网 endpoint 只放行 `ADMIN_CIDR`**，同时开私有 endpoint（节点在 VPC 内访问 API）；
- 只用 **EKS access entries** 认证（执行 eksctl 的身份成为集群管理员；其他主体用 access entry 添加）；用
  **EKS Pod Identity**，不用 IRSA（没有 OIDC provider）；
- 锁定版本的托管插件：Pod Identity Agent、**VPC CNI**（`efa-only` 接口需要 1.18.5 或更高；用自己的 Pod Identity 角色）、
  kube-proxy、**CoreDNS**（2 个副本放在 CPU 节点上，每个节点一个）；
- **CPU 托管节点组**：2 × m7i.xlarge，标签 `dsv41.io/pool=cpu`，只在 `PD_AZ`，200 GiB 加密 gp3 根卷（balancer 用服务镜像
  运行），IMDSv2 且跳数限制为 1，pod 读不到节点角色。

两台 CPU 节点都和 PD 在同一个 AZ，balancer 到服务程序的流量不出这个 AZ。用两台，是因为只有一台时，一次节点更新或
故障会让 balancer 和 CoreDNS 同时停掉。

脚本会检查集群、endpoint、access entry、插件、CPU 节点和 CoreDNS 的分布。模板里关闭了控制平面日志（CloudWatch）；
生产环境请打开（模板里写了怎么开）。

实测：<!-- FILL: 到 CREATE_CLUSTER OK 的分钟数 -->。

## 第 3 步：trn2 启动模板

**状态：** <!-- VALIDATION: pending (item 1) --> 待验证

```bash
bash deploy/eks/scripts/02-trn2-launch-template.sh   # TRN2_LAUNCH_TEMPLATE OK
```

它创建 EFA 安全组 `<cluster>-trn2-efa`（放行与自身之间的全部流量；EFA 两个方向都需要）和启动模板 `<cluster>-trn2`
（[nodegroup/launch-template-data.json.tpl](nodegroup/launch-template-data.json.tpl)）：

| 设置 | 值 | 原因 |
|---|---|---|
| `InstanceMarketOptions.MarketType` | `capacity-block` | 使用 Capacity Block 必须设置 |
| `CapacityReservationTarget` | `TRN2_CAPACITY_RESERVATION_ID` | 要启动到的预留 |
| `InstanceType` | `trn2.48xlarge` | 必须与预留一致 |
| 网络接口 | 第 0 张网卡 device 0：`interface`（主接口，走 IP 流量）；第 0 张网卡 device 1 和第 1～15 张网卡 device 0：`efa-only`；每个接口都带集群安全组和 EFA 安全组 | 与主教程节点一样 16 个 EFA 设备，只有一个接口占 IP 地址。eksctl 的 `efaEnabled` 建不出 `efa-only` 接口 |
| 元数据 | 必须用 IMDSv2，跳数限制 1 | pod 读不到节点角色 |
| 根卷 | 100 GiB gp3，加密 | 数据放在 NVMe RAID0 上 |
| user data，nodeadm `NodeConfig`（[nodegroup/user-data.mime](nodegroup/user-data.mime)） | `localStorage.strategy: RAID0` | 实例存储 NVMe 组成一个 RAID0，挂在 `/mnt/k8s-disks/0`（约 6.9 TB）；pod 把模型和缓存放在 `/mnt/k8s-disks/0/dsv41` |
| user data，shell 部分 | `vm.max_map_count=1048576`、关闭 CPU 深度空闲状态、RAID0 挂好后创建数据目录 | 主教程在主机上做的设置；无特权容器两者都设不了（关闭深度空闲状态：插件实测 decode 每步 84.0 → 56.8 毫秒） |

模板里不写 AMI：节点组的 AMI 类型会选 EKS AL2023 Neuron AMI，上面已有 Neuron 驱动和 EFA 软件。

## 第 4 步：控制器和 DRA 驱动

**状态：** <!-- VALIDATION: pending (item 1) --> 待验证

```bash
bash deploy/eks/scripts/04-install-controllers.sh    # INSTALL_CONTROLLERS OK
```

[scripts/04-install-controllers.sh](scripts/04-install-controllers.sh) 按锁定版本安装：

- 负载均衡器控制器和 PD pod 的 service account `dsv41-pd` 的 Pod Identity 关联（命名空间和 service account 在这里创建）；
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

PD pod 用一个 `ResourceClaimTemplate` 申请设备
（[manifests/10-resourceclaimtemplate.yaml.tpl](manifests/10-resourceclaimtemplate.yaml.tpl)）：16 个 `neuron.aws.com` 类设备，
`NeuronConfig` 设 `logicalNeuronCore: 2`（服务程序用的 64 个逻辑核），以及 16 个 `efa.networking.k8s.aws` 类设备。每个
pod 还申请 `hugepages-2Mi`（EFA 需要大页；AMI 上的 EFA 安装程序开机时预留），部署时按节点报告的量取值。

## 第 5 步：Capacity Block 上的 trn2 节点组

**状态：** <!-- VALIDATION: pending (item 1) --> 待验证

Capacity Block 必须已经开始，并且实例空闲。

```bash
bash deploy/eks/scripts/03-create-trn2-nodegroup.sh 2    # TRN2_NODEGROUP OK 2/2
```

[scripts/03-create-trn2-nodegroup.sh](scripts/03-create-trn2-nodegroup.sh) 按
[nodegroup/trn2-nodegroup.json.tpl](nodegroup/trn2-nodegroup.json.tpl) 创建托管节点组：容量类型 `CAPACITY_BLOCK`，AMI 类型
`AL2023_x86_64_NEURON`（release 从 SSM 读取），只用 `PD_AZ` 的子网，最小 0、最大 2，用第 3 步的启动模板，标签
`dsv41.io/pool=trn2`，污点 `aws.amazon.com/neuron=true:NoSchedule`。
<!-- FILL: trn2-nodegroup.json.tpl 为什么关闭 nodeRepairConfig；若无需说明则删掉此注释 -->
`PUBLIC_SUBNETS=true` 时它会运行 [scripts/attach-trn2-eip.sh](scripts/attach-trn2-eip.sh)（**仅用于验证**；用私有子网时
跳过）。然后等节点就绪，对每台运行 [scripts/check-trn2-node.sh](scripts/check-trn2-node.sh)：Ready、标签、污点、AZ、
容量类型、`hugepages-2Mi`、DRA `ResourceSlice` 里的 16 个 Neuron 和 16 个 EFA 设备、挂在 `/mnt/k8s-disks/0` 的 RAID0、
数据目录、`vm.max_map_count`、空闲状态（`CHECK_TRN2_NODE PASS <node>`）。

再指定每台节点服务哪个角色。prefill 和 decode 的 Deployment 按这个标签选节点，所以每个角色的节点本地数据在重启后仍在
同一台节点上：

```bash
kubectl get nodes -l dsv41.io/pool=trn2
bash deploy/eks/scripts/label-pd-node.sh <节点 A> prefill
bash deploy/eks/scripts/label-pd-node.sh <节点 B> decode
```

**Capacity Block 到期**：EKS 会在节点组的 Auto Scaling 组里加一个定时动作，**在预留结束前 40 分钟**把节点组缩到 0；
EC2 在结束前 30 分钟开始终止实例。不要修改或删除这个定时动作。新节点是冷启动（第 8 步），安排启动时要算上这段时间。

实测：<!-- FILL: 从创建到两台节点都通过 check-trn2-node.sh 的分钟数 -->。

## 第 6 步：构建并推送镜像

**状态：** <!-- VALIDATION: pending (item 2) --> 待验证

这一步不需要集群，第 8 步之前任何时候都可以做。在构建机上、本仓库的 checkout 里：

```bash
export AWS_REGION=<region> IMAGE_TAG=6b157ec-layer1-sdk2.34.0-$(date -u +%Y%m%dT%H%MZ)
bash deploy/eks/image/build_push.sh all     # BUILD_OK ...、IMAGE_CHECK_OK、PUSH_OK <仓库 URI>:<tag> <digest>
```

镜像的说明见 [image/](image/README.md)。简单说：

- 基础：Neuron SDK 2.34.0 的 torch-neuronx DLC，按 digest 锁定，Neuron 包版本与主教程的 DLAMI 相同；
- 主教程[第 3 步](../../README.zh-CN.md#第-3-步安装软件)和[第 1 层](../../README.zh-CN.md#打补丁)的软件，由
  [image/setup_image.sh](image/setup_image.sh)（`scripts/setup_node.sh` 的容器版）按 `config/versions.env` 的版本安装，检查也相同；
- 不含模型权重、节点本地数据和任何凭证；
- ECR 仓库：私有、tag 不可变、推送时扫描、KMS 加密；每次构建用新 tag。

把 `PUSH_OK` 打印的 `<仓库 URI>@sha256:<digest>` 写进 `EKS_ENV` 文件的 `IMAGE_URI`。`check` 要在 trn2 主机上运行；在别处
构建时，把几步分开运行（见 [image/README.md](image/README.md)）。

**裸机冒烟测试**（可选，在集群用镜像之前）：[image/smoke_baremetal.sh](image/smoke_baremetal.sh) 在两台普通 trn2 主机上把
镜像作为真实的 PD 对运行：主机网络，传入 16 个 Neuron 和 16 个 EFA 设备，只加 `IPC_LOCK`，NIXL 走 LIBFABRIC，用插件的
`serve_pd.sh` 启动，与 DLAMI 上完全一样。我们在主教程的两台节点被替换前跑过，配合
[validate/baremetal_checks.py](validate/baremetal_checks.py) 和 `run_api_checks.sh`（第 10 步）。
<!-- FILL: 实际用的命令顺序（prepare / serve / balancer / ready）和输出标记 -->

实测：构建 <!-- FILL --> 分钟，推送 <!-- FILL --> 分钟，在 trn2 节点上拉取 <!-- FILL --> 分钟。

## 第 7 步：把模型放到 S3

**状态：** pod 读取的 S3 前缀 <!-- VALIDATION: pending (item 3) --> 待验证；下载和建桶为仅文档 <!-- FILL: 确认 -->

pod 把模型从 `MODEL_S3_URI` 复制到节点的 NVMe，并按该前缀下的 `SHA256SUMS` 逐个文件核对。先把模型放上去（只需一次），
在一台 `/mnt/nvme` 下有约 520 GB 空闲的 Linux 机器上（例如主教程的 trn2 节点），以 root 执行：

```bash
# 桶（已有就跳过）：私有、加密、只允许 TLS
aws s3api create-bucket --bucket <bucket> --region $AWS_REGION --create-bucket-configuration LocationConstraint=$AWS_REGION
aws s3api put-public-access-block --bucket <bucket> --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
# 再加一条拒绝 aws:SecureTransport=false 的桶策略

# 按锁定的 revision 下载并核对（主教程第 2 步），然后生成校验清单并上传
bash scripts/download_model.sh --sha256                       # MODEL_OK
cd /mnt/nvme/dsv41/models/DeepSeek-V4.1-Flash-1214
find . -type f ! -path './.cache/*' ! -path '*/__pycache__/*' -printf '%P\n' | sort | xargs -d '\n' sha256sum > /tmp/SHA256SUMS
wc -l /tmp/SHA256SUMS                                          # 85
aws s3 sync . $MODEL_S3_URI --exclude '.cache/*' --exclude '*__pycache__*'
aws s3 cp /tmp/SHA256SUMS ${MODEL_S3_URI}SHA256SUMS
```

- 85 个文件，510,311,320,090 字节，revision `1589ebaa`（[config/model.lock.json](../../config/model.lock.json)）。Hugging Face
  的下载缓存（`.cache/`）和 `__pycache__` 是工具文件，不是模型内容。
- pod 经 `<cluster>-model-reader` 角色（第 1 步）读这个前缀；其他对象都没有权限。

实测：从 S3 复制到一台节点 50 分钟（下载 43.5 分钟，sha256 校验 6.5 分钟），两台节点同时进行。同时传多个文件时约
530 MB/s，最后只剩两个约 101 GB 的文件时每台节点约 200 MB/s。

## 第 8 步：部署 prefill、decode 和 balancer

**状态：** <!-- VALIDATION: pending (items 3, 6) --> 待验证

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

新节点上的启动时间（我们这次实测，NVMe 为空，编译缓存为空）：

| 阶段 | prefill | decode |
|---|---|---|
| `fetch-model`（S3 复制 + sha256） | 50 分钟 | 50 分钟 |
| `prepare` | 9 秒（token map） | 19 分钟（weight store，1.1 TB） |
| `server` 到 Ready（prefill：weight cache 810 GB + 编译） | 43 分钟 | 8 分钟 |
| **从 `05-deploy-workloads.sh all` 到 pod Ready** | **94 分钟** | **79 分钟** |

编译缓存是在新节点上从空开始编译的，没有从备份恢复；派生缓存也没有恢复，由服务自己生成。
同一批节点、数据仍在 NVMe 上时重启：<!-- FILL -->。

## 第 9 步：ALB

**状态：** HTTP <!-- VALIDATION: pending (item 4) --> 待验证；HTTPS 为仅文档

`05-deploy-workloads.sh ingress`（包含在 `all` 里）apply Ingress 并打印 ALB 的属性。AWS Load Balancer Controller 创建的
ALB 设置如下：

| 设置 | 值 | 原因 |
|---|---|---|
| `scheme` | `internet-facing` | VPC 外能访问 |
| `inbound-cidrs` | `ADMIN_CIDR` | 只有你的地址能访问 |
| `subnets` | `ALT_SUBNET_ID`、`PD_SUBNET_ID` | ALB 需要两个 AZ；balancer 在 `PD_AZ` |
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

**状态：** <!-- VALIDATION: pending (items 3, 4, 5) --> 待验证

主教程的每个请求示例都能对着 ALB 用。把主教程[第 7 步](../../README.zh-CN.md#第-7-步发请求)里的 `U` 换成

```bash
U=$ALB_URL
M=deepseek-ai/DeepSeek-V4.1-Flash
```

包括 chat、思考模式、工具调用、客户端结构化输出、图片、`/v1/messages`、`/v1/responses`。

[validate/](validate/README.md) 里是我们跑的检查；每个最后输出 `<名字>_OK` 或 `<名字>_FAILED <检查项>`：

```bash
bash deploy/eks/validate/cluster_checks.sh <dir>                  # 第 1 项
PYTHON=<装有 openai 3.76.1 和 anthropic 2.25.0 的 venv>/bin/python \
  bash deploy/eks/validate/run_api_checks.sh $ALB_URL <dir> <ids dir> <carrots.jpeg> <model meta dir>   # 第 3 项
python3 deploy/eks/validate/alb_checks.py cfg --ingress dsv41 --out <dir>          # 第 4 项：配置
python3 deploy/eks/validate/alb_checks.py silent --url $ALB_URL --out <dir>
python3 deploy/eks/validate/alb_checks.py disconnect --url $ALB_URL --decode-selector <selector> --out <dir>
python3 deploy/eks/validate/alb_checks.py rollout --url $ALB_URL --balancer dsv41-balancer --balancer-selector <selector> --out <dir>
python3 deploy/eks/validate/alb_checks.py drain --url $ALB_URL --balancer-selector <selector> --out <dir>
ALB_URL=$ALB_URL MODEL_META=<model meta dir> bash deploy/eks/validate/agentx_c16.sh <work dir> <dir>   # 第 5 项
```

<!-- FILL: 按证据填写实际用的 selector 和参数 -->

- `run_api_checks.sh` 依次运行：16 条门禁提示词（`gate_first.py`：用提示词的 token id 调 `/generate`，temperature 0，生成
  1 个 token，与 [validate/gate_reference.json](validate/gate_reference.json) 比较）、README 的每个请求示例
  （`readme_examples.py`；测试图片是 checkpoint 里的 `inference/examples/images/carrots.jpeg`）、README 的结构化输出脚本和冒烟测试。
  门禁提示词的 token id 文件是插件测试工具的测试数据，不在本仓库里：`gate_first.py` 是给手里有这些文件的运维做回归检查用的。
- `<model meta dir>`：checkpoint 里除权重外的文件（`aws s3 sync $MODEL_S3_URI <dir> --exclude '*.safetensors'`），作客户端
  tokenizer 用。
- `alb_checks.py` 需要 `kubectl` 权限（它读 decode 日志、重启 balancer、排空 CPU 节点）。

结果：<!-- FILL: 每项的数字，以及按登记的标准判定的 PASS/FAIL；如有测量后放宽，照实标出 -->

## 扩展到多套 PD 和多个可用区

**状态：** 仅文档

每套 PD 是同一个 AZ 里的一台 prefill 节点和一台 decode 节点，加上它自己的 balancer。**一套 PD 不跨 AZ**：KV 交接走
EFA，EFA 只在一个 AZ 内。

要承接更多流量，就加 PD：

- **同一 AZ 再加一套**：再加两台 trn2 节点（扩大节点组或新建一个），打上新这一套的标签，再部署一份清单，用各自的名字
  （prefill、decode、Service、balancer）。一个 balancer Deployment 只服务一套 PD：它的 `PREFILL_URL` 和 `DECODE_URL` 指向
  这一套的 Service。
- **其他 AZ 的一套**：在那个 AZ 建一个用该 AZ 容量的 trn2 节点组，再建一个 CPU 节点组跑它的 balancer；这套的 balancer
  Deployment 按 `topology.kubernetes.io/zone` 选这个 AZ。把该 AZ 的子网加进 ALB 的子网。
- **所有套共用一个 ALB**：给每一套的 balancer pod 打一个共同的标签，Ingress 指向一个选中它们全部的 Service。这样所有套的
  balancer 都在同一个目标组里，`least_outstanding_requests` 会把每个新请求交给（不论哪一套）在途请求最少的 balancer。
  （一条规则后面挂多个目标组时，按固定权重分流，不看负载。）ALB 可以把请求发给另一个 AZ 的 balancer；只有一套 PD 内部的
  流量必须留在一个 AZ。

balancer 副本之间没有共享状态（每个请求随机取一个 bootstrap room），所以每套可以多开几个副本。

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
| 重启服务 | `kubectl -n $NAMESPACE rollout restart deployment/dsv41-prefill deployment/dsv41-decode`；在同一批节点上启动，复用 NVMe 上的模型和缓存 <!-- FILL: 实测重启时间 --> |
| 切换图片输入 | 设 `VISION`，运行 `05-deploy-workloads.sh pd`，重启两个 PD Deployment |
| 更新 balancer | `kubectl -n $NAMESPACE rollout restart deployment/dsv41-balancer`；正在进行的流式请求会完成 |
| trn2 节点被替换 | 新节点的 NVMe 是空的：给新节点打角色标签（`label-pd-node.sh`）；pod 重新复制模型并冷启动。公有子网做法还要再运行 `attach-trn2-eip.sh` |
| Capacity Block 到期 | EKS 在结束前 40 分钟把 trn2 节点组缩到 0；想自己选时间就提前运行 `03-create-trn2-nodegroup.sh 0` |
| 日志 | `kubectl -n $NAMESPACE logs deploy/dsv41-prefill`（以及 `-c fetch-model`、`-c prepare`）；服务日志也在节点的 `/mnt/k8s-disks/0/dsv41/*/logs` 下 |

## 清理

**状态：** 仅文档（我们保留了资源，没有删除）

```bash
bash deploy/eks/scripts/teardown.sh --yes
```

[scripts/teardown.sh](scripts/teardown.sh) 按相反顺序删除：Ingress（控制器会删掉 ALB、目标组和它的安全组）和命名空间；
trn2 节点组、启动模板和 EFA 安全组；集群连同 CPU 节点组和插件；IAM 角色和控制器策略。它不动模型桶、ECR 仓库、
Capacity Block 和 Elastic IP：这些要删或释放请自己处理。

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

<!-- FILL: 补上实测中遇到的问题。 -->

服务程序本身的问题见主教程的[故障排查](../../README.zh-CN.md#故障排查)。

## 文件

| 路径 | 内容 |
|---|---|
| [scripts/env.example](scripts/env.example)、[scripts/lib.sh](scripts/lib.sh) | 参数；共用函数和派生的名字 |
| [scripts/install-tools.sh](scripts/install-tools.sh) | eksctl、kubectl、helm，带校验 |
| [iam/](iam/) | `create-iam.sh` 以及信任策略和权限策略 |
| [cluster/cluster.yaml.tpl](cluster/cluster.yaml.tpl) | eksctl：控制平面、插件、CPU 节点组 |
| [nodegroup/](nodegroup/) | trn2 启动模板数据、user data（NodeConfig + 主机设置）、节点组；GPU 示例（未测试） |
| [scripts/01-05](scripts/) | 各步骤：集群、启动模板、trn2 节点组、控制器、工作负载 |
| [scripts/check-trn2-node.sh](scripts/check-trn2-node.sh)、[label-pd-node.sh](scripts/label-pd-node.sh)、[attach-trn2-eip.sh](scripts/attach-trn2-eip.sh)、[teardown.sh](scripts/teardown.sh) | 节点检查、角色标签、Elastic IP（仅用于验证）、清理 |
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
