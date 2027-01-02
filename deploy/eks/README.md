# Deploy DeepSeek-V4.1-Flash-1214 1P1D on Amazon EKS (trn2, DRA, ALB)

[中文版](README.zh-CN.md)

This guide deploys the 1 prefill + 1 decode service of the [main tutorial](../../README.md) on Amazon EKS, from an
empty cluster to requests through an Application Load Balancer (ALB). The serving code is the main tutorial's layer 1
([patches/layer1](../../patches/layer1/README.md)) in a container image. The cluster uses EKS managed node groups,
the Neuron and EFA Dynamic Resource Allocation (DRA) drivers, and the model in Amazon S3. It follows the
[Neuron EKS documentation](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/index.html) and the
[Amazon EKS user guide](https://docs.aws.amazon.com/eks/latest/userguide/).

The servers, their flags, the model and their measured behaviour are those of the main tutorial. This guide covers
what changes on Kubernetes: infrastructure, image, manifests and load balancer. Read the main tutorial's
[Limitations](../../README.md#limitations) first.

> [!IMPORTANT]
> **What was run and what is documentation only.** Each step has a status line:
>
> - **Validated live**: we ran the step with the files of this directory and checked the result
>   ([What was validated](#what-was-validated)).
> - **Documentation only**: written from the AWS and Neuron documentation; we did not run it.
>
> Validated on 2027-01-01 and 2027-01-02 with EKS 1.37 and two trn2.48xlarge on a Capacity Block, including a
> from-zero rebuild with this guide's commands. Items 1-3 pass. Item 4 fails on one sub-check of the first round's
> rolling restart. Item 6 fails on its strict no-outside-change check, for a reason in our test environment that is
> unrelated to this guide. Item 7 fails on an access entry that EKS creates itself and on third-party files in the image
> ([What was validated](#what-was-validated)).

## Contents

- [Overview](#overview)
- [What was validated](#what-was-validated)
- [Prerequisites](#prerequisites)
- [Parameters](#parameters)
- [Step 1. IAM roles](#step-1-iam-roles)
- [Step 2. Cluster and CPU node group](#step-2-cluster-and-cpu-node-group)
- [Step 3. trn2 launch template](#step-3-trn2-launch-template)
- [Step 4. Controllers and DRA drivers](#step-4-controllers-and-dra-drivers)
- [Step 5. trn2 node group on a Capacity Block](#step-5-trn2-node-group-on-a-capacity-block)
- [Step 6. Build and push the image](#step-6-build-and-push-the-image)
- [Step 7. Put the model in S3](#step-7-put-the-model-in-s3)
- [Step 8. Deploy prefill, decode and the balancer](#step-8-deploy-prefill-decode-and-the-balancer)
- [Step 9. The ALB](#step-9-the-alb)
- [Step 10. Send requests and validate](#step-10-send-requests-and-validate)
- [Scaling to more PD sets and Availability Zones](#scaling-to-more-pd-sets-and-availability-zones)
- [GPU node group (untested)](#gpu-node-group-untested)
- [Fallback: device plugins instead of DRA](#fallback-device-plugins-instead-of-dra)
- [Joining existing nodes to EKS](#joining-existing-nodes-to-eks)
- [Operations](#operations)
- [Teardown](#teardown)
- [Troubleshooting](#troubleshooting)
- [Files](#files)
- [References](#references)

## Overview

```
client ──> ALB (internet-facing, HTTP :80, idle timeout 540 s, least outstanding requests)
             │  target type ip
             ▼
        balancer pods ×2 (CPU node group, one per node, :8000)
             ├──> Service dsv41-prefill :30000 (bootstrap :8998) ──> prefill pod (trn2 node A)
             └──> Service dsv41-decode  :30001                   ──> decode pod  (trn2 node B)
        prefill ══ KV over NIXL LIBFABRIC / EFA (16 efa-only interfaces per node) ══> decode
```

A **PD set** is one prefill pod, one decode pod and the balancers that serve them. A PD set lives in one Availability
Zone (AZ): EFA traffic does not leave an AZ, and a Capacity Block is in one AZ.

| Part | Kubernetes objects | Where it runs |
|---|---|---|
| system components: CoreDNS, AWS Load Balancer Controller | EKS add-ons, Helm release | CPU node group: 2 × m7i.xlarge in the PD set's AZ |
| Neuron DRA driver, EFA DRA driver | DaemonSets (Helm) | trn2 nodes only |
| balancer | Deployment with 2 replicas, one per CPU node; PodDisruptionBudget; ClusterIP Service | CPU node group |
| prefill, decode | one Deployment with one pod each, a headless Service each; 16 Neuron and 16 EFA devices through DRA; model and caches on the node's NVMe RAID0 | trn2 node group: 2 × trn2.48xlarge on a Capacity Block, tainted for these pods |
| ingress | Ingress of class `alb`, created by the AWS Load Balancer Controller | ALB in two AZs (an ALB needs at least two) |

Why these choices:

- **Managed node groups**: EKS handles the AMI, bootstrap, rolling updates and the drain before a Capacity Block ends
  ([ML node groups](https://docs.aws.amazon.com/eks/latest/userguide/ml-node-groups.html)).
- **DRA**: the recommended way for new deployments on Kubernetes 1.34 and later, for Neuron
  ([Neuron DRA](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/dra.html)) and for EFA
  ([Manage EFA devices](https://docs.aws.amazon.com/eks/latest/userguide/device-management-efa.html)).
- **A CPU node group for everything else**: the trn2 nodes are tainted so that only prefill and decode run there.
  CoreDNS is an EKS add-on, but its pods run on worker nodes, not in the control plane; it needs nodes without that
  taint, as do the load balancer controller and the balancer.
- **Pod networking for prefill and decode, not `hostNetwork`**: the EFA DRA driver refuses a `hostNetwork` pod that
  claims EFA devices. Each pod gets a VPC address from the VPC CNI. The KV records go over the EFA devices that the
  claim moves into the pod, with NIXL's LIBFABRIC back end as on bare metal; only NIXL's setup exchange, the bootstrap
  port and HTTP use TCP over the pod address. The Services are headless, so their names resolve to the pod address
  and every port of the pod is reachable.
- **ALB in front of the balancers**: it routes per request, sends each new request to the balancer with the fewest
  requests in flight, and stops sending to a balancer that is being replaced. This matters once several PD sets share
  one address ([Scaling](#scaling-to-more-pd-sets-and-availability-zones)).

## What was validated

We ran this guide in us-east-2 with EKS 1.37, the AL2023 Neuron AMI release 1.37.4-20261225, two trn2.48xlarge on a
Capacity Block, two m7i.xlarge CPU nodes, the chart versions of [Prerequisites](#prerequisites), a VPC with public
subnets (the validation variant of [Prerequisites](#prerequisites)) and `VISION=on`. The criteria were written down
before the first measurement and not changed afterwards to turn a FAIL into a PASS.

There were two rounds:

- **First round** (2027-01-01 and 2027-01-02): the cluster was built while this guide was written, and several fixes
  were made on the live cluster.
- **From-zero round** (2027-01-02): `teardown.sh --yes` deleted everything the guide creates (it kept the ECR
  repository, the model in S3 and the Elastic IPs). Then we ran Steps 1-10 again with this guide's commands on new
  nodes, including the image build and push (new tag) and the model download and upload. No compile cache and no
  derived cache was restored. The times in the steps below are from this round. Items 1, 3 and 6 are judged on this
  round; items 2 and 5 were not repeated.

| Item | Result | Numbers |
|---|---|---|
| 1. Cluster and nodes: 2 trn2 nodes Ready in the managed node group on the Capacity Block; 16 Neuron and 16 EFA devices published by DRA on each; NVMe RAID0 mounted; 2 CPU nodes Ready in the PD AZ; CoreDNS on both CPU nodes | **PASS** (both rounds) | each trn2 node: 16 Neuron and 16 EFA DRA devices, equal to the devices on the host; RAID0 of 4 NVMe drives; no device plugin; CoreDNS one replica per CPU node |
| 2. Image: a container pair on two plain trn2 hosts serves a text request, an image request and the 16 gate prompts with the reference first tokens | **PASS** (first round) | gate 16/16; chat and image requests OK; containers not privileged, all capabilities dropped except `IPC_LOCK`. This ran with the first-round image; the from-zero round built and pushed a new image with the same scripts and did not repeat the bare-metal run |
| 3. Through the ALB: every request example of the main README, and the 16 gate prompts with the reference first tokens | **PASS** (both rounds) | from zero: gate 16/16, sent 5 s after both PD pods were Ready, and the balancers' request trace shows no model request before it; README examples 26/26; structured output 10/10 JSON and 10/10 tool calls; smoke test passed |
| 4. ALB: a non-streamed request silent for more than 60 s completes; a client disconnect mid-stream makes the decode release the request; a rolling restart of the balancer and the drain of a CPU node fail no request | **FAIL** (first-round sub-check 4.c) | from zero, all pass: settings as in Step 9; silent request: no byte for 254.5 s, then 30000 tokens; disconnect at 597 tokens, decode released the request at once; rolling restart: 4/4 long streams and 245/245 short requests; CPU node drain: 4/4 long streams and 588/588 short requests. First round: the same checks passed except 4.c, see below |
| 5. AgentX c16, 15 minutes (recorded, no threshold) | recorded (first round) | 494.9 tok/s output, TPOT p50 13.28 ms, TTFT mean 0.867 s and p90 1.390 s, 472 successful requests, 0 errors, cache hit rate 0.961. Run as a Job on the decode node against the balancer Service inside the cluster, **not through the ALB**, so the numbers are not comparable with the main tutorial's benchmark table |
| 6. From zero: the run used only this guide's files and commands, on new nodes, with no restored caches | **FAIL** (sub-check 6.a) | no derived cache and no compile cache was restored; the servers built them (prefill weight cache 869 GB, decode weight stores 1176 GB): PASS. 6.a, the strict no-outside-change check: not met, see below |
| 7. Security checks before publishing (repository content, IAM, ECR, S3, endpoint, pod privileges, image) | **FAIL** (7.e, 7.h) | `validate/security_scan.sh`, `aws_security_checks.sh` and `image_scan.sh` against the from-zero environment: repository content, IAM, ECR, S3, endpoint, pod privileges, IMDSv2 and security groups pass; three sub-checks fail, see below |
| Documentation only: private subnets with NAT (and `ALB_SUBNET_IDS` with them), HTTPS, GPU node group, more PD sets and AZs, device-plugin fallback, joining existing nodes; `build_push.sh check` | documentation only | not run |

**Why item 4 is FAIL.** The first round's rolling-restart check said that at least one long stream must end after
the old balancer pod's `deletionTimestamp`. Kubernetes sets that field to the delete request plus the grace period
(900 s here), and kills the pod at that moment, so a stream served by the old pod cannot end after it. We judged 4.c
FAIL under that wording. An independent review kept the FAIL; we did not relax the rule after measuring. Everything
else in 4.c held: 4 of 4 long streams and 260 of 260 short requests succeeded. Later runs used a stricter criterion
written down before they ran: each stream is tied to its balancer pod and must end after that pod's stop signal and
after its ALB target started draining. Under it, a second first-round restart, the first-round drain and the
from-zero restart and drain all passed. They are recorded and do not change the 4.c result.

**Why item 6 is FAIL.** The from-zero rebuild used only this guide's files and commands, on new nodes, without
restored caches. Its strict check that no live state came from outside the guide was not met, for a reason in our
test environment that is unrelated to this guide.

**Why item 7 is FAIL.** Three sub-checks fail under their written wording. None of them is a credential of this
deployment, and we did not relax the rules after measuring:

- **Access entries (7.e)**: the check expected exactly the admin role and the two node roles. EKS creates one more
  entry in every cluster, for its service-linked role `AWSServiceRoleForAmazonEKS` (Kubernetes group `eks:managed`,
  used by Cluster Insights, Pod Identity and EKS events). Only EKS can assume that role. We left the entry in place.
- **No weights in the image (7.h)**: the image holds one `*.safetensors` file, a 1.4 MB table of Hadamard matrices
  that ships inside the `compressed-tensors` Python package (an SGLang dependency). It is not model weights.
- **No secrets in the layers added on top of the DLC (7.h)**: the secret patterns match 87 times, all in third-party
  packages and SGLang source. 85 are public test fixtures and names: PyCryptodome self-test keys, a PEM marker in an
  SGLang test, `hf_hub` symbol names in a compiled library, AWS secret-key parameter names in code and `token:`
  type annotations. The other 2 are one Hugging Face test token that `transformers` ships in `testing_utils.py` and
  its `.pyc`; upstream says it only works on their sandboxed CI. We did not check whether it still works. It is in
  the private image only, not in this repository; a later image build should remove it.

Fixes made during the from-zero round. Each one is in this directory, and the affected step was run again with it:

| Step | Problem | Fix |
|---|---|---|
| 5 | `check-trn2-node.sh` exited without a result when its first host check came back empty; the node group step reported 1 of 2 nodes | the check retries the host check and reports an empty result |
| 6 | the build host had no trn2 device, so `build_push.sh all` stopped at `check`; `scan` ran before ECR had created the scan | the guide runs `build repo push scan` one by one without `check`; `scan` waits for the scan on push |
| 7 | the debug container had no `ensurepip` for the download tool's venv | install `python3-venv` first |
| Teardown | the CLI waiter gave up after 20 minutes while the trn2 instances were still terminating | wait up to 60 minutes and resume a deletion in progress |
| 10 | the API server closed long `kubectl logs -f` streams, so a check could miss log lines | `trace_follow.sh` and `alb_checks.py` resume a dropped stream from its last line and record each reconnect; the gate check is run after a PD restart with the trace followed from before Ready |

Two more deviations, both in the run log: Step 7 ran on a trn2 node of the first-round cluster before the teardown
(the control host's disk was too slow for 510 GB), and one rolling-restart run was void because an operator command
stopped its log follower; it was run again.

**Changed after the from-zero round.** The final review added guards to the files below. A guard only stops a run,
before it changes anything, on a wrong parameter or on a same-named resource this guide did not create; a run that passes
the guards does what it did before. These exact versions did not run the full rebuild. Each was run against the
from-zero environment in a safe mode. Cases that need a wrong or foreign resource ran with a test stub in front of
the AWS CLI, kubectl, eksctl, helm and docker, which returned the altered answer and blocked every call that would
change something:

| File | Guard | How it was checked |
|---|---|---|
| `scripts/01-create-cluster.sh` | stops unless `ADMIN_CIDR` is this host's public IPv4 address as a `/32` (before, it only warned) | a garbage value, a `/24`, `0.0.0.0/0`, an octet above 255 and another host's `/32` all stopped before any change; the matching `/32` re-ran the checks on the live cluster to `CREATE_CLUSTER OK`. That re-run showed that the `aws-node` check counted only the CPU nodes; it now counts every node |
| `iam/create-iam.sh`, `scripts/02-trn2-launch-template.sh` | refuse a same-named role, policy, security group or launch template without the tags they set when they create it, or with policies or rules they do not add; `--check` runs only the guard | `--check` against the live environment (`create-iam.sh` refused the two node roles, which carry a policy it does not grant; `02` passed) and against a cluster name that does not exist (both passed); `02` also in a full run (no new launch template version) |
| `scripts/teardown.sh` | deletes the launch template, the EFA security group, the IAM roles and the controller policy only when they carry those tags; any other is reported `NOT OWNED` and left alone | `--plan` against the live environment and against a cluster name that does not exist |
| `scripts/05-deploy-workloads.sh` | the ALB's subnets come from the new `ALB_SUBNET_IDS` (required with private node subnets): two or more subnets, one per AZ, each with a route to an internet gateway. `ALB_INBOUND_CIDRS`, if set, must equal `ADMIN_CIDR`, and `ADMIN_CIDR` must be what the cluster endpoint admits | this version: `ingress` re-applied on the live cluster with the defaults and with `ALB_INBOUND_CIDRS=ADMIN_CIDR` (Ingress unchanged, both targets healthy). The previous version, which took exactly two subnets: `ingress` re-applied live with `ALB_SUBNET_IDS` unset and set to the two public subnets. With the stub, on this version, three subnets in three AZs passed the guard; one subnet, a repeated or unknown subnet, a subnet without an internet-gateway route, `ALB_INBOUND_CIDRS=0.0.0.0/0` or another `/32`, and an `ADMIN_CIDR` other than the endpoint's stopped before any change. With private node subnets it is documentation only |
| `scripts/lib.sh`, `scripts/01-create-cluster.sh`, `scripts/03-create-trn2-nodegroup.sh`, `scripts/teardown.sh` | a same-named cluster or node group is reused or deleted only when it has the tags and settings these scripts create it with: cluster tag `project=dsv41-eks`, created by eksctl, `VPC_ID`, `K8S_VERSION`; node group tag, node role, capacity type, subnet `PD_SUBNET_ID`, label and, for trn2, the launch template. `teardown.sh` also refuses a cluster with any other node group, because deleting the cluster deletes it. Only a not-found answer counts as absent: any other error of `describe-cluster`, `list-nodegroups` or `describe-nodegroup` stops the run before any change. In `teardown.sh` all of these queries, including the trn2 node group's status, run before the first deletion; only the wait after `delete-nodegroup` comes later, and it ends only on not found and retries other errors for up to 60 minutes. `03 --check` runs only the guard | live: `01` re-ran to `CREATE_CLUSTER OK`, `03 --check` passed the guard; `teardown.sh --plan` passed it on the current version, with the same plan as before. With the stub: each mismatch and an unreadable answer stopped `01`, `03 2` and `teardown.sh`; a denied `describe-cluster` stopped `01`; a throttled `describe-nodegroup` stopped `03 2`; a denied or throttled `describe-cluster` or `list-nodegroups` and a throttled `describe-nodegroup` stopped `teardown.sh --plan` and `--yes`, all before any change. On the current `teardown.sh`: with both ownership queries answered, a denied or throttled status query that follows stopped `--plan` and `--yes` before any change, and a throttled trn2 ownership query after the CPU one was answered stopped `--yes` before any change; the previous version ran that status query after deleting the Ingress and the namespace. With owned resources, `--plan` ended `TEARDOWN PLAN OK` and `--yes` reached its first deletion |
| `scripts/04-install-controllers.sh` | an existing Pod Identity association must point at the expected role, have no target role and carry `project=dsv41-eks` (`INSTALL_CONTROLLERS REFUSED` otherwise); `--check` runs only the guard | live `--check`: both associations passed. With the stub, another role, a missing tag and a target role each stopped the full run before any change |
| `image/build_push.sh` | `repo` and `push` refuse an existing repository in another account, without immutable tags, scan on push or KMS encryption, or with a policy statement that allows everyone, another account, or an AWS service without an `aws:SourceAccount` or `aws:SourceArn` condition (`REPO REFUSED`, nothing pushed). Only `RepositoryNotFoundException` counts as no repository; any other error is printed and stops the run. Because `push` runs this check first, its host needs `ecr:DescribeRepositories`, `ecr:GetRepositoryPolicy` and `sts:GetCallerIdentity` (or `AWS_ACCOUNT_ID`), also with `SKIP_LOGIN=1` | live `repo` on the validation repository: `REPO_OK`; live `push` with `SKIP_LOGIN=1` passed the check and stopped at the missing local image, nothing pushed. With the stub, each of these stopped `repo` and `push` before any docker call; with `SKIP_LOGIN=1`, a denied `DescribeRepositories`, `GetRepositoryPolicy` or `GetCallerIdentity` stopped `push` with the AWS error, and an owned repository reached docker; a denied describe stopped `repo` without creating anything; policies that allow only this account, or an AWS service with one of those conditions, passed |
| `validate/aws_security_checks.py` | the endpoint check also compares `ADMIN_CIDR` with the checking host's public IP | item 7 ran again with it |

## Prerequisites

**AWS**

- An account and Region with trn2.48xlarge capacity. This guide uses one
  **[Capacity Block for ML](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html)** with 2
  instances. It is in one AZ; the PD set and the CPU nodes go there.
- **Network (recommended layout)**: a VPC with a **private subnet** in the Capacity Block's AZ for the nodes, and
  **public subnets in two AZs** for the ALB. The nodes reach AWS through a **NAT gateway** and/or **VPC endpoints**
  for ECR (`ecr.api`, `ecr.dkr`), S3 (gateway endpoint), STS and EKS Auth (`eks-auth`, used by Pod Identity). Some images
  come from other registries (Amazon ECR Public for the Neuron chart and the controller, the EKS chart registry for
  DRANET), which needs the NAT gateway (or copy them into your own ECR). Set
  `PUBLIC_SUBNETS=false` and `ALB_SUBNET_IDS` to the two public subnets. This layout is documentation only.
- **What our validation used instead**: the test VPC had public subnets only and no NAT gateway
  (`PUBLIC_SUBNETS=true`). EC2 gives no public IPv4 address to an instance launched with more than one network
  interface, so each trn2 node got an Elastic IP on its primary interface
  ([scripts/attach-trn2-eip.sh](scripts/attach-trn2-eip.sh), a *validation-only* step). The CPU nodes got public
  addresses from the subnet. Do not copy this to production.
- IAM permissions to create IAM roles and policies, an EKS cluster and node groups, a launch template, a security
  group and an ECR repository, to write to the model bucket, and, for a new bucket, to create and configure it
  (Step 7).
- Service quotas for 2 On-Demand m7i.xlarge instances and one ALB (the Capacity Block covers the trn2 instances).

**Control host** (where you run the commands; Linux x86_64)

- AWS CLI v2 with credentials for the account, `jq`, `git`, `curl`, `envsubst` (gettext), `python3`.
- `eksctl`, `kubectl`, `helm`: [scripts/install-tools.sh](scripts/install-tools.sh) installs pinned release binaries
  into `~/.local/bin` and checks each against its published checksum (ends with `INSTALL_TOOLS OK`).

**Image build host**: Linux x86_64 with Docker (buildx) and about 80 GB free under Docker's root, with outbound
access to GitHub, PyPI and download.pytorch.org. The build needs no Neuron device; a trn2 node works. The image check
and the bare-metal smoke test (Step 6) need trn2 hosts.

**Versions**

| Component | Version |
|---|---|
| Amazon EKS | Kubernetes 1.37; add-ons VPC CNI, CoreDNS, kube-proxy, Pod Identity Agent pinned in [scripts/01-create-cluster.sh](scripts/01-create-cluster.sh) |
| trn2 node AMI | EKS-optimized AL2023 Neuron AMI (`AL2023_x86_64_NEURON`) for 1.37; release read from SSM at create time (our run: 1.37.4-20261225) |
| Neuron DRA driver | `oci://public.ecr.aws/neuron/neuron-helm-chart` 1.12.1 (driver 1.5.1) |
| EFA DRA driver (DRANET) | `eks/aws-dranet` 1.0.4 (driver v1.2.0-eksbuild.50) |
| AWS Load Balancer Controller | `eks/aws-load-balancer-controller` 3.8.0 |
| eksctl / kubectl / helm | v0.234.0 / v1.37.4 / v3.22.2 |
| Image base | Neuron torch-neuronx DLC for SDK 2.34.0, pinned by digest ([image/README.md](image/README.md)) |
| Serving code | qingzwang/sglang-neuron `6b157ec` + layer 1, as in the main tutorial ([config/versions.env](../../config/versions.env)) |

Neuron SDK 2.34.1 exists, with its own DLCs. This guide stays on 2.34.0: the plugin pins the torch-neuronx functions
it wraps by hash (main tutorial, [Prerequisites](../../README.md#prerequisites)). Test before moving to 2.34.1.

## Parameters

Every site value is a parameter in one file. Copy [scripts/env.example](scripts/env.example) **outside the
repository**, fill it in, and point `EKS_ENV` at it in every shell:

```bash
git clone https://github.com/terrificdm/deepseek-v4.1-flash-sglang-neuron.git && cd deepseek-v4.1-flash-sglang-neuron
cp deploy/eks/scripts/env.example ~/dsv41-eks.env && vi ~/dsv41-eks.env
export EKS_ENV=~/dsv41-eks.env
set -a; source $EKS_ENV; set +a                   # the variables below ($AWS_REGION, $NAMESPACE, ...) in this shell
bash deploy/eks/scripts/install-tools.sh          # INSTALL_TOOLS OK
```

| Variable | Meaning |
|---|---|
| `AWS_REGION`, `CLUSTER_NAME`, `K8S_VERSION` | Region, cluster name, Kubernetes version (1.37) |
| `VPC_ID`, `PD_AZ`, `PD_SUBNET_ID` | the VPC; the AZ of the Capacity Block and its subnet (CPU and trn2 nodes go there) |
| `ALT_AZ`, `ALT_SUBNET_ID` | a second AZ and subnet (the cluster and the ALB need two AZs) |
| `PUBLIC_SUBNETS` | `false` for private subnets with NAT (recommended); `true` for the public-subnet variant |
| `ALB_SUBNET_IDS` | the ALB's public subnets, two or more, one per AZ, comma separated; required with `PUBLIC_SUBNETS=false`; empty = `ALT_SUBNET_ID,PD_SUBNET_ID` |
| `ADMIN_CIDR` | the only address that reaches the cluster API endpoint and the ALB: the public IPv4 address of the host that runs the scripts, as a `/32` (`01-create-cluster.sh` stops otherwise) |
| `CPU_INSTANCE_TYPE`, `CPU_NODES` | CPU node group (m7i.xlarge × 2) |
| `TRN2_INSTANCE_TYPE`, `TRN2_NODES`, `TRN2_CAPACITY_RESERVATION_ID` | trn2 node group and the Capacity Block ID |
| `TRN2_SSH_KEY_NAME` | optional break-glass SSH key; port 22 then opens to `ADMIN_CIDR` only |
| `TRN2_EIP_ALLOCATION_IDS` | public-subnet variant only: Elastic IPs for the trn2 nodes |
| `MODEL_S3_URI` | S3 prefix of the model files and their `SHA256SUMS` (ends with `/`) |
| `IMAGE_URI` | the serving image in your ECR repository, pinned by digest (`...@sha256:...`) |
| `VISION` | image input `on` or `off` |
| `NAMESPACE` | Kubernetes namespace of the serving stack (`dsv41`) |
| `LBC_CHART_VERSION`, `NEURON_HELM_CHART_VERSION`, `DRANET_CHART_VERSION` | pinned chart versions |

The scripts read the account ID from `aws sts get-caller-identity`; it is not stored in the file. Every script ends
with one line `<NAME> OK` (or a check result); stop when it does not.

## Step 1. IAM roles

**Status:** validated live (items 1, 3; the IAM checks of item 7 run before publishing)

```bash
bash deploy/eks/iam/create-iam.sh            # CREATE_IAM OK
```

[iam/create-iam.sh](iam/create-iam.sh) creates the roles with least privilege:

| Role | Used by | Permissions |
|---|---|---|
| `<cluster>-node-cpu`, `<cluster>-node-trn2` | EC2 nodes | `AmazonEKSWorkerNodePolicy`, `AmazonEC2ContainerRegistryPullOnly` (no CNI, SSM or S3 rights) |
| `<cluster>-vpc-cni` | VPC CNI (`kube-system/aws-node`) through Pod Identity | `AmazonEKS_CNI_Policy` |
| `<cluster>-aws-lbc` | AWS Load Balancer Controller through Pod Identity | the controller's published policy v3.8.0 ([iam/](iam/), checked by sha256) |
| `<cluster>-model-reader` | prefill and decode pods (`<namespace>/dsv41-pd`) through Pod Identity | `s3:GetObject` on the model prefix, `s3:ListBucket` limited to it |

Each Pod Identity trust policy accepts only the EKS Pod Identity service for this account and this cluster, and only
the one namespace and service account. eksctl creates the cluster service role.

Before it changes anything, the script refuses a role or policy of these names that already exists without its
tags (`project=dsv41-eks`, `eks-cluster=<cluster>`) or with a policy it does not grant (`CREATE_IAM REFUSED`).
`create-iam.sh --check` runs only that check.

## Step 2. Cluster and CPU node group

**Status:** validated live (item 1)

```bash
bash deploy/eks/scripts/01-create-cluster.sh    # CREATE_CLUSTER OK
aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER_NAME   # if eksctl did not write it
```

[cluster/cluster.yaml.tpl](cluster/cluster.yaml.tpl) (eksctl) creates:

- the EKS 1.37 control plane in your VPC, **public endpoint limited to `ADMIN_CIDR`**, private endpoint on (nodes
  reach the API inside the VPC); the script stops first unless `ADMIN_CIDR` is this host's public IP as a `/32`;
- authentication by **EKS access entries** only (the identity that runs eksctl becomes cluster admin; add other
  principals as access entries); **EKS Pod Identity** instead of IRSA (no OIDC provider);
- the managed add-ons, pinned: Pod Identity Agent, **VPC CNI** (1.18.5 or later is needed for `efa-only` interfaces;
  on its own Pod Identity role), kube-proxy, **CoreDNS** with 2 replicas on the CPU nodes, one per node;
- the **CPU managed node group**: 2 × m7i.xlarge, label `dsv41.io/pool=cpu`, only in `PD_AZ`, 200 GiB encrypted
  gp3 root volume (the balancer runs from the serving image), IMDSv2 with hop limit 1 so pods cannot read the node
  role.

Both CPU nodes are in the PD set's AZ, so balancer-to-server traffic stays in one AZ. Two nodes, because with one a
node update or failure stops the balancer and CoreDNS together.

The script checks the cluster, the endpoint, the access entry, the add-ons, the CPU nodes and the CoreDNS placement.
An existing cluster or CPU node group of the same name must have the tags and settings the script creates it with
(cluster: tag `project=dsv41-eks`, created by eksctl, `VPC_ID`, `K8S_VERSION`; node group: the same tag, node role,
capacity type, subnet, label); otherwise the script stops before any change (`CREATE_CLUSTER REFUSED`).
Control-plane logging to CloudWatch is off in the template; turn it on for production (the template shows how).

Measured (from-zero round): 15 minutes to `CREATE_CLUSTER OK`. Right after the control plane is created, CoreDNS
reports `DEGRADED` until the CPU nodes join; the script waits for it.

## Step 3. trn2 launch template

**Status:** validated live (item 1; the from-zero round used this step's launch template with the
`vm.max_map_count` boot service)

```bash
bash deploy/eks/scripts/02-trn2-launch-template.sh   # TRN2_LAUNCH_TEMPLATE OK
```

It creates the EFA security group `<cluster>-trn2-efa` (all traffic to and from itself; EFA needs both directions)
and the launch template `<cluster>-trn2` ([nodegroup/launch-template-data.json.tpl](nodegroup/launch-template-data.json.tpl)).
Before it changes anything, it refuses a same-named security group or launch template without the tag
`project=dsv41-eks`, or a security group with rules it does not add (`TRN2_LAUNCH_TEMPLATE REFUSED`); `--check` runs
only that check. The launch template's settings:

| Setting | Value | Why |
|---|---|---|
| `InstanceMarketOptions.MarketType` | `capacity-block` | required for a Capacity Block |
| `CapacityReservationTarget` | `TRN2_CAPACITY_RESERVATION_ID` | the reservation to launch into |
| `InstanceType` | `trn2.48xlarge` | must match the reservation |
| network interfaces | card 0 device 0: `interface` (primary, IP traffic); card 0 device 1 and cards 1-15 device 0: `efa-only`; each with the cluster security group and the EFA group | 16 EFA devices, as on the main tutorial's nodes, and one interface that uses an IP address. eksctl's `efaEnabled` cannot create `efa-only` interfaces |
| metadata | IMDSv2 required, hop limit 1 | pods cannot read the node role |
| root volume | 100 GiB gp3, encrypted | the data goes to the NVMe RAID0 |
| user data, nodeadm `NodeConfig` ([nodegroup/user-data.mime](nodegroup/user-data.mime)) | `localStorage.strategy: RAID0` | the instance-store NVMe drives as one RAID0 on `/mnt/k8s-disks/0` (about 6.9 TB); the pods keep model and caches under `/mnt/k8s-disks/0/dsv41` |
| user data, shell part | a boot service `dsv41-node-tuning` that sets `vm.max_map_count=1048576` and turns deep CPU idle states off on every boot, and creates the data directory once the RAID0 is mounted | what the main tutorial sets on the host; an unprivileged container cannot set either (deep idle states off: decode step 84.0 → 56.8 ms in the plugin's measurements) |

No AMI is set in the template: the node group's AMI type picks the EKS AL2023 Neuron AMI, which has the Neuron
driver and the EFA software.

Two things we found on that AMI:

- `vm.max_map_count` must be set on **every boot**. The AMI's `/etc/sysctl.conf` sets 524288, and `systemd-sysctl`
  applies it after `/etc/sysctl.d` at boot, so a value written once by the user data is lost at the first reboot.
  The user data therefore installs the boot service above; `check-trn2-node.sh` (Step 5) checks the value.
- The AMI boots with `intel_idle.max_cstate=1 processor.max_cstate=1`, so there is no deep idle state to turn off;
  the service finds none, and the check confirms that no deep idle state is usable.

Our first-round nodes came from an earlier launch template, written before the every-boot fix. They got the same
setting through [scripts/apply-trn2-host-tuning.sh](scripts/apply-trn2-host-tuning.sh), which installs the boot
service of the current user data on a running node. A new launch template version reaches a Capacity Block node
group only through a rolling update, which needs a free instance in the block; there was none while both nodes ran.
The from-zero round used the launch template of this step, which has the fix, and `check-trn2-node.sh` found
`vm.max_map_count=1048576` on both new nodes. You need `apply-trn2-host-tuning.sh` only for nodes launched from an
older version.

## Step 4. Controllers and DRA drivers

**Status:** validated live (item 1)

```bash
bash deploy/eks/scripts/04-install-controllers.sh    # INSTALL_CONTROLLERS OK
```

[scripts/04-install-controllers.sh](scripts/04-install-controllers.sh) installs, pinned:

- the Pod Identity associations for the load balancer controller and for the PD pods' service account `dsv41-pd`
  (the namespace and service account are created here). An existing association for either service account must
  point at the expected role, have no target role and carry `project=dsv41-eks`; otherwise the script stops before
  any change (`INSTALL_CONTROLLERS REFUSED`). `--check` runs only this check;
- the **AWS Load Balancer Controller** (2 replicas on the CPU nodes, Pod Identity, no IRSA annotation);
- the **Neuron DRA driver**, as the Neuron documentation installs it:
  `helm upgrade --install neuron-helm-chart oci://public.ecr.aws/neuron/neuron-helm-chart --set "draDriver.enabled=true"`.
  With DRA on, the chart renders no Neuron device plugin. The chart also installs the Neuron node problem detector
  (privileged, as upstream requires, with recovery off);
- the **EFA DRA driver** (DRANET), as the EKS documentation installs it (`helm install aws-dranet eks/aws-dranet -n kube-system`),
  plus a toleration for the trn2 taint: `--set 'tolerations[0].key=aws.amazon.com/neuron' --set 'tolerations[0].operator=Exists'
  --set 'tolerations[0].effect=NoSchedule'`. The chart tolerates no custom taint by default, so without this its DaemonSet
  never runs on the tainted trn2 nodes and they publish no EFA devices. It creates the DeviceClass `efa.networking.k8s.aws`
  (driver `dra.net`).

Do not install the Neuron device plugin or the EFA device plugin on these nodes: a node uses device plugins or DRA,
not both.

**Privileged containers.** Only these upstream containers run privileged in this cluster: the VPC CNI add-on's
`aws-node` DaemonSet (init container `aws-vpc-cni-init` and the network policy agent `aws-eks-nodeagent`), the
kube-proxy add-on, the EKS Pod Identity Agent add-on (init container `eks-pod-identity-agent-init`) and the Neuron
chart's `node-problem-detector`. The Neuron DRA driver, DRANET, the AWS Load Balancer Controller, CoreDNS and the
prefill, decode and balancer pods are not privileged.

The PD pods request their devices with one `ResourceClaimTemplate`
([manifests/10-resourceclaimtemplate.yaml.tpl](manifests/10-resourceclaimtemplate.yaml.tpl)): 16 devices of class
`neuron.aws.com` with `NeuronConfig` `logicalNeuronCore: 2` (the 64 logical cores the servers use), and 16 devices
of class `efa.networking.k8s.aws`. Each pod also requests `hugepages-2Mi` (EFA needs hugepages; the EFA installer
on the AMI reserves them at boot), sized at deploy time to what the node reports.

## Step 5. trn2 node group on a Capacity Block

**Status:** validated live (item 1)

The Capacity Block must be active and have the instances free.

```bash
bash deploy/eks/scripts/03-create-trn2-nodegroup.sh 2    # TRN2_NODEGROUP OK 2/2
```

[scripts/03-create-trn2-nodegroup.sh](scripts/03-create-trn2-nodegroup.sh) creates the managed node group from
[nodegroup/trn2-nodegroup.json.tpl](nodegroup/trn2-nodegroup.json.tpl): capacity type `CAPACITY_BLOCK`, AMI type
`AL2023_x86_64_NEURON` at the release it reads from SSM, only the subnet in `PD_AZ`, minimum 0 and maximum 2, the
launch template of Step 3, label `dsv41.io/pool=trn2`, taint `aws.amazon.com/neuron=true:NoSchedule`.
The cluster, and a node group of this name if it exists, must have the tags and settings Step 2 and this script
create them with; otherwise the script stops before any change (`TRN2_NODEGROUP REFUSED`). `--check` runs only this
check.
Node auto repair is off: a repaired node is a new instance with an empty NVMe (a cold start of about 95 minutes,
Step 8), and while both instances of the Capacity Block run there is none left for a replacement. Replace a node on
purpose ([Operations](#operations)).
With `PUBLIC_SUBNETS=true` it runs [scripts/attach-trn2-eip.sh](scripts/attach-trn2-eip.sh) (**validation only**;
skip it with private subnets). It waits until every instance of the new desired size has an Elastic IP; a node that
booted without one cannot join (see [Troubleshooting](#troubleshooting)). It then waits for the nodes and runs
[scripts/check-trn2-node.sh](scripts/check-trn2-node.sh) on each: Ready, label, taint, AZ, capacity type,
`hugepages-2Mi`, 16 Neuron and 16 EFA devices in the DRA `ResourceSlice`s, the RAID0 mounted at `/mnt/k8s-disks/0`,
the data directory, `vm.max_map_count`, the idle states (`CHECK_TRN2_NODE PASS <node>`). The Neuron DRA driver
publishes its devices about a minute after the node is Ready; the check waits up to 5 minutes for them.

Then tell each node which role it serves. The prefill and decode Deployments select this label, so each role's
node-local data stays on its node across restarts:

```bash
kubectl get nodes -l dsv41.io/pool=trn2
bash deploy/eks/scripts/label-pd-node.sh <node A> prefill
bash deploy/eks/scripts/label-pd-node.sh <node B> decode
```

**Capacity Block end**: EKS adds a scheduled action to the node group's Auto Scaling group that scales it to 0
**40 minutes before the reservation ends**; EC2 starts terminating the instances 30 minutes before the end. Do not
edit or delete that action. A new node starts cold (Step 8), so plan starts with that time in mind.

Measured (from-zero round): both nodes were Ready about 4 minutes after the node group was created and passed the
check about 5 minutes after it (including a re-run after the `check-trn2-node.sh` fix). An instance terminated in
the Capacity Block took 21-22 minutes to free its slot.

## Step 6. Build and push the image

**Status:** validated live: `build`, `repo`, `push` and `scan` in the from-zero round on an x86 host without a Neuron
device; `check` and the bare-metal smoke test in the first round on trn2 hosts, with the first-round image (item 2)

This step needs no cluster; run it at any time before Step 8. On the build host, from a checkout of this repository:

```bash
export AWS_REGION=<region> IMAGE_TAG=6b157ec-layer1-sdk2.34.0-$(date -u +%Y%m%dT%H%MZ)
bash deploy/eks/image/build_push.sh all     # BUILD_OK ..., IMAGE_CHECK_OK, PUSH_OK <repository URI>:<tag> <digest>
```

[image/](image/README.md) describes the image. In short:

- base: the Neuron torch-neuronx DLC for SDK 2.34.0, pinned by digest, with the same Neuron package versions as the
  DLAMI of the main tutorial;
- the software of the main tutorial's [Step 3](../../README.md#step-3-install-the-software) and
  [layer 1](../../README.md#apply-the-patches), installed by [image/setup_image.sh](image/setup_image.sh) (the
  container counterpart of `scripts/setup_node.sh`) at the pins of `config/versions.env`, with the same checks;
- no model weights and no node-local data; the build adds no credentials. Third-party packages in the image bring
  their own test material, including a Hugging Face CI test token in `transformers` (item 7 in
  [What was validated](#what-was-validated));
- ECR repository: private, immutable tags, scan on push, KMS encryption; each build gets a new tag. `repo` and
  `push` stop (`REPO REFUSED`) on an existing repository without these settings, in another account, or with a
  policy that allows everyone, another account, or an AWS service without an `aws:SourceAccount` or
  `aws:SourceArn` condition.

Set `IMAGE_URI` in your `EKS_ENV` file to the `<repository URI>@sha256:<digest>` that `PUSH_OK` prints. `check`
runs on a trn2 host with docker. On a build host without a Neuron device, `all` stops at `check`; run the other steps
one by one with the same `IMAGE_TAG` (see [image/README.md](image/README.md)):

```bash
for s in build repo push scan; do bash deploy/eks/image/build_push.sh $s || break; done   # BUILD_OK, REPO_OK, PUSH_OK, SCAN_OK
```

Without a trn2 host that has docker, `check` is skipped: the PD pods of Step 8 are then the first to import
`torch_neuronx` with a device, and they fail at start if the image is broken.

**Smoke test on bare metal** (optional, before the cluster uses the image): [image/smoke_baremetal.sh](image/smoke_baremetal.sh)
runs the image as a real PD pair on two plain trn2 hosts: host networking, the 16 Neuron and 16 EFA devices passed
in, `IPC_LOCK` only, NIXL over LIBFABRIC, started with the plugin's `serve_pd.sh` exactly as on the DLAMI. We ran it
on the main tutorial's two nodes before they were replaced, with
[validate/baremetal_checks.py](validate/baremetal_checks.py) and `run_api_checks.sh` (Step 10).
The sequence we ran, with `IMAGE` set to the image by digest and `VISION=on`:

```bash
S=deploy/eks/image/smoke_baremetal.sh
# prefill host                                  # decode host
bash $S prepare prefill                         bash $S prepare decode       # PREPARE_OK (decode: ~30 min)
bash $S serve prefill <PF IP> <DEC IP>          bash $S serve decode <PF IP> <DEC IP>
                                                bash $S balancer <PF IP> <DEC IP>
                                                bash $S ready <PF IP>        # READY <time>
# then, on the decode host: gate_first.py and readme_examples.py --only chat,chat_image against http://127.0.0.1:8000,
# validate/baremetal_checks.py node on each host and combine; at the end: bash $S stop on both hosts
```

On empty caches the decode was up 8 minutes after its server container started; the prefill 48 minutes (compiling
and building its weight cache while the decode built its stores).

Measured: build 10 minutes on an x86 host including the pull of the base image (from-zero round; 8 minutes on a trn2
host with the base image already pulled); push and scan 4 minutes; the image is about 20 GB unpacked and 6.3 GB in
ECR; pull on a trn2 node 54-58 s.

## Step 7. Put the model in S3

**Status:** validated live (from-zero round, on a trn2 node of an EKS cluster in a debug container, as below; the
upload went to the same prefix, which is versioned, and its `SHA256SUMS` matched the earlier one for every file)

The pods copy the model from `MODEL_S3_URI` to the node's NVMe and check every file against `SHA256SUMS` at that
prefix. First the bucket, on the control host:

```bash
bash deploy/eks/scripts/create-model-bucket.sh create   # new bucket; MODEL_BUCKET OK <bucket>
bash deploy/eks/scripts/create-model-bucket.sh check    # a bucket you already have (read-only); MODEL_BUCKET OK <bucket>
```

[scripts/create-model-bucket.sh](scripts/create-model-bucket.sh) `create` makes the bucket of `MODEL_S3_URI` in
`AWS_REGION` with all four Block Public Access settings, versioning, default encryption SSE-S3 and the bucket policy
[iam/model-bucket-policy.json.tpl](iam/model-bucket-policy.json.tpl), which denies every request that does not use
TLS. It refuses a bucket that exists. `check` reads these settings back and also fails on a policy statement that
allows every principal. We ran `create` and `check` on a new, empty bucket (both `MODEL_BUCKET OK`; a request without
TLS got `AccessDenied`) and deleted it afterwards, and `check` on the bucket that holds our model.

Then put the model there once, from a Linux machine with about 520 GB free under `/mnt/nvme` (for example a trn2
node of the main tutorial), as root, with credentials that can write to the bucket. The disk and the network set the
time: about 510 GB are written once and read three times (check, checksum list, upload).

On a trn2 node of an EKS cluster built with this guide, use a debug container of the serving image (the node's own
Python is too old for the pinned download tool) and put the download on the node's RAID0:

```bash
kubectl debug node/<trn2 node> --profile=sysadmin --image=$IMAGE_URI -- sleep 7200
P=$(kubectl get pods -o name | grep node-debugger)                # the debug pod, namespace default
git archive HEAD | kubectl exec -i $P -- bash -c 'mkdir -p /root/repo && tar -x -C /root/repo'
kubectl exec -it $P -- bash                                       # root in the image; then cd /root/repo
apt-get update && apt-get install -y python3-venv                 # the download tool's venv needs ensurepip
export MODEL_DIR=/host/mnt/k8s-disks/0/model-upload/DeepSeek-V4.1-Flash-1214
# the node role cannot write to S3: export short-lived credentials of your own in this shell
# (for example the output of `aws configure export-credentials --format env` on the control host)
```

Then run, in either case:

```bash
# download at the pinned revision and check (main tutorial, Step 2), then the checksum list and the upload
bash scripts/download_model.sh --sha256                       # MODEL_OK
cd ${MODEL_DIR:-/mnt/nvme/dsv41/models/DeepSeek-V4.1-Flash-1214}
find . -type f ! -path './.cache/*' ! -path '*/__pycache__/*' -printf '%P\n' | sort | xargs -d '\n' sha256sum > /tmp/SHA256SUMS
wc -l /tmp/SHA256SUMS                                          # 85
aws s3 sync . $MODEL_S3_URI --exclude '.cache/*' --exclude '*__pycache__*'
aws s3 cp /tmp/SHA256SUMS ${MODEL_S3_URI}SHA256SUMS
```

On the EKS node, remove the download and the debug pod afterwards: `rm -rf /host/mnt/k8s-disks/0/model-upload` in the
debug pod, then `kubectl delete $P`.

- 85 files, 510,311,320,090 bytes, revision `1589ebaa` ([config/model.lock.json](../../config/model.lock.json)).
  The Hugging Face download cache (`.cache/`) and `__pycache__` are tool files, not model content.
- The pods read the prefix through the `<cluster>-model-reader` role (Step 1); nothing else has access.

Measured (from-zero round, on a trn2 node): download and check 3 minutes, checksum list 7 minutes, upload
11 minutes (about 735 MiB/s). Copy from S3 to the nodes by the pods (Step 8): 54 minutes, both nodes at the same
time; the copy is slower for the two ~101 GB files at the end.

## Step 8. Deploy prefill, decode and the balancer

**Status:** validated live (items 3, 6.b, 6.c)

```bash
bash deploy/eks/scripts/05-deploy-workloads.sh all     # DEPLOY OK all
kubectl -n $NAMESPACE get pods -o wide -w
```

[scripts/05-deploy-workloads.sh](scripts/05-deploy-workloads.sh) renders and applies, in this order:

| Part | Objects ([manifests/](manifests/)) |
|---|---|
| `pd` | ConfigMaps `dsv41-pd-config` (`VISION`) and `dsv41-pd-scripts` ([pd-start.sh](manifests/pd-start.sh), [fetch-model.sh](manifests/fetch-model.sh)); the `ResourceClaimTemplate`; the prefill and decode Deployments and their headless Services ([20-pd-server.yaml.tpl](manifests/20-pd-server.yaml.tpl)) |
| `ingress` | the ALB Ingress ([40-ingress.yaml.tpl](manifests/40-ingress.yaml.tpl), Step 9), first, so that the balancer pods get their ALB readiness gate |
| `balancer` | the balancer Deployment, its PodDisruptionBudget and its Service ([30-balancer.yaml.tpl](manifests/30-balancer.yaml.tpl)) |

Each PD pod runs three containers in turn:

1. `fetch-model` (AWS CLI image, Pod Identity): `aws s3 sync` of the model to `/mnt/k8s-disks/0/dsv41/models`, then
   every file against `SHA256SUMS` (`FETCH_MODEL OK`). A node that already holds a verified copy skips it.
2. `prepare` (serving image): the node-local data of the main tutorial's
   [Step 5](../../README.md#step-5-build-the-node-local-data): the prefill's token map; the decode's weight stores
   (about 25 minutes, 1.1 TB). Skipped when already complete.
3. `server`: writes `pd.env` the way `write_pd_env.sh`, `set_api.sh on` and `set_vision.sh` write it on the DLAMI,
   then starts the plugin's `serve_pd.sh <role>`. The `startupProbe` allows 150 minutes; readiness is `/health`,
   liveness a TCP check (`/health` can be slow during a 1M-token prefill).

Placement and security: the PD pods select `dsv41.io/pool=trn2` and their `dsv41.io/pd-role`, tolerate the Neuron
taint, and never share a node. They run without privileges: all capabilities dropped except `IPC_LOCK` (locked memory
for EFA and Neuron DMA), no privilege escalation, the `RuntimeDefault` seccomp profile, no Kubernetes API token. The
devices come from the DRA claim. The node-local data is mounted one subdirectory at a time from the RAID0 (a mount
over the image's software directories would hide it). The balancer has no capabilities at all.

Image input: `VISION=on` in the `EKS_ENV` file (our run; as in [Images on or off](../../README.md#images-on-or-off)).
To change it, set `VISION`, run `05-deploy-workloads.sh pd` and restart the two PD Deployments.

Start times on new nodes (measured in the from-zero round, empty NVMe, empty compile caches):

| Phase | prefill | decode |
|---|---|---|
| `fetch-model` (S3 copy + sha256) | 54 min | 54 min |
| `prepare` | 9 s (token map) | 19 min (weight stores, 1.2 TB) |
| `server` until Ready (prefill: weight cache 869 GB + compilation) | 42 min | 8 min |
| **pod Ready, from `05-deploy-workloads.sh all`** | **98 min** | **83 min** |

The compile caches were compiled from empty on the new nodes, not restored from a backup, and no derived cache
was restored: the servers built them.
A restart on the same nodes with the data still on NVMe (`kubectl rollout restart` of both PD Deployments): the
prefill was Ready 16.3 minutes and the decode 6.4 minutes after its server container started; 17 minutes from the
command until both were Ready.

## Step 9. The ALB

**Status:** validated live for HTTP (item 4: in the from-zero round all ALB checks passed; item 4 stays FAIL
because of the first round's rolling-restart sub-check, see [What was validated](#what-was-validated));
documentation only for HTTPS

`05-deploy-workloads.sh ingress` (part of `all`) applies the Ingress and prints the ALB's attributes. The AWS Load
Balancer Controller creates an ALB with:

| Setting | Value | Why |
|---|---|---|
| `scheme` | `internet-facing` | reachable from outside the VPC |
| `inbound-cidrs` | `ADMIN_CIDR` | only your address reaches it (the script stops if `ALB_INBOUND_CIDRS` is set to anything else, or if `ADMIN_CIDR` is not what the cluster endpoint admits) |
| `subnets` | `ALB_SUBNET_IDS` (empty with public subnets: `ALT_SUBNET_ID`, `PD_SUBNET_ID`) | an ALB needs public subnets in at least two AZs, one per AZ (the script checks each); the balancers run in `PD_AZ` |
| `target-type` | `ip` | the ALB sends to the balancer pods directly; pod readiness gates hold a new pod until the ALB sees it healthy |
| listener | HTTP 80 | see HTTPS below |
| health check | `/health`, every 10 s | the balancer answers without calling the servers |
| `idle_timeout.timeout_seconds` | 540 | below the balancer's keep-alive of 600 s |
| `load_balancing.algorithm.type` | `least_outstanding_requests` | a new request goes to the balancer with the fewest in flight |
| `deregistration_delay.timeout_seconds` | 900 | a balancer being replaced keeps its streams that long |
| `routing.http.drop_invalid_header_fields.enabled` | true | drops malformed headers |

**Idle timeout and long requests.** The balancer (uvicorn) keeps an idle connection open for 600 s, a fixed value in
its code. AWS recommends an application idle timeout longer than the ALB's; otherwise the ALB can send a request on a
connection the balancer has just closed, and the client gets 502. So the ALB's idle timeout is 540 s. The ALB closes
a connection on which no byte has moved for 540 s: **a non-streamed request whose answer takes longer than that is
cut**. Stream long generations (`"stream": true`); the events keep the connection active.

The ALB idle timeout is a parameter: set `ALB_IDLE_TIMEOUT_S` in the `EKS_ENV` file (ALB range 1-4000 s) and run
`05-deploy-workloads.sh ingress`. Keep it below the balancer's keep-alive, which is 600 s and fixed in the code
(`timeout_keep_alive` in `sglang_neuron/disaggregation/balancer.py`). To allow longer silent non-streamed requests,
raise that value in the balancer and set the ALB timeout a little below it.

**Rolling updates and drains.** The ALB learns that a pod is going away at the same time as the pod gets its stop
signal. Each balancer pod therefore sleeps 30 s in `preStop`, so the ALB stops sending it new requests, and then has
900 s (`terminationGracePeriodSeconds`, equal to the deregistration delay) to finish its streams. The Deployment
replaces one pod at a time (`maxUnavailable: 0`), and the PodDisruptionBudget keeps one balancer running during a
node drain.

```bash
kubectl -n $NAMESPACE get ingress dsv41     # ADDRESS: the ALB DNS name, after 2-3 minutes
ALB_URL=http://<ALB DNS name>
curl -s $ALB_URL/health
```

**HTTPS** (documentation only, not run: we had no domain or certificate). With a domain and an ACM certificate in the
same Region, add to the Ingress `alb.ingress.kubernetes.io/certificate-arn: <certificate ARN>`,
`alb.ingress.kubernetes.io/listen-ports: '[{"HTTP": 80}, {"HTTPS": 443}]'`,
`alb.ingress.kubernetes.io/ssl-redirect: "443"` and an `alb.ingress.kubernetes.io/ssl-policy`, point a DNS record
at the ALB, and use `https://<your domain>`.

## Step 10. Send requests and validate

**Status:** validated live (items 3, 4, 5)

Every request example of the main tutorial works against the ALB. Set

```bash
U=$ALB_URL
M=deepseek-ai/DeepSeek-V4.1-Flash
```

in place of the `U` of the main tutorial's [Step 7](../../README.md#step-7-send-requests): chat, thinking, tool
calls, client-side structured output, images, `/v1/messages`, `/v1/responses`.

[validate/](validate/README.md) holds the checks we ran; each ends with `<NAME>_OK` or `<NAME>_FAILED <checks>`:

```bash
bash deploy/eks/validate/cluster_checks.sh <dir>                  # item 1
bash deploy/eks/validate/trace_follow.sh start <trace dir>   # before the PD pods are Ready: the balancer request trace
TRACE_DIR=<trace dir> PYTHON=<venv with openai 3.76.1 and anthropic 2.25.0>/bin/python \
  bash deploy/eks/validate/run_api_checks.sh $ALB_URL <dir> <ids dir> <carrots.jpeg> <model meta dir>   # item 3
bash deploy/eks/validate/trace_follow.sh stop <trace dir>    # after item 3
python3 deploy/eks/validate/alb_checks.py cfg --out <dir>          # item 4: ALB settings
python3 deploy/eks/validate/alb_checks.py silent --url $ALB_URL --out <dir>
python3 deploy/eks/validate/alb_checks.py disconnect --url $ALB_URL --out <dir>
python3 deploy/eks/validate/alb_checks.py rollout --url $ALB_URL --out <dir>
bash deploy/eks/validate/respread.sh <dir>                        # before each drain: pods back on both CPU nodes
python3 deploy/eks/validate/alb_checks.py drain --url $ALB_URL --out <dir>
bash deploy/eks/validate/agentx_job.sh <dir>                      # item 5: AgentX c16, 900 s, as a Job on the decode node
```

We ran `alb_checks.py` with its defaults: Ingress `dsv41`, namespace from `NAMESPACE`, the selectors
`app.kubernetes.io/name=dsv41-decode` and `app.kubernetes.io/name=dsv41-balancer`, 4 long streams of 30000 tokens,
and for `drain` the node of the first balancer pod.

- `run_api_checks.sh` runs, in this order, the 16 gate prompts (`gate_first.py`: `/generate` with the prompt token
  ids, temperature 0, one new token, compared with [validate/gate_reference.json](validate/gate_reference.json)),
  every README request example (`readme_examples.py`; the test image is the checkpoint's
  `inference/examples/images/carrots.jpeg`), the README's structured-output script and its smoke test. The gate
  prompts' token-id files are test data of the plugin's test tooling and are not in this repository:
  `gate_first.py` is a regression check for operators that have them.
- The gate check counts only as the first model requests after the PD pods are Ready. To repeat it on its own (we
  did, after the API server closed our first trace followers): `trace_follow.sh start <trace dir>`, restart both PD
  Deployments ([Operations](#operations)), wait until both are Ready, then
  `gate_first.py --url $ALB_URL --ids-dir <ids dir> --out <dir>`,
  `gate_quiet.py --trace-dir <trace dir> --gate <dir>/gate_first.json --out <dir>` and `trace_follow.sh stop <trace dir>`.
- `<model meta dir>`: the checkpoint's files without the weights
  (`aws s3 sync $MODEL_S3_URI <dir> --exclude '*.safetensors'`), used as the client tokenizer.
- `alb_checks.py` needs `kubectl` access, including `kubectl exec` into the balancer pods (a TCP probe inside the pod
  marks when it stops accepting connections), and `aws elbv2 describe-target-health` (when its ALB target starts
  draining). It follows the decode log for the whole check and ties each stream to its balancer pod through an
  `x-correlation-id` header and the balancer's request trace (one JSON line per request in the balancer log, no
  prompt text).
- A drain leaves the evicted pods on the other CPU node; `respread.sh` puts CoreDNS, the load balancer controller and
  the balancer back on both nodes, so that the drain check starts from the normal placement.
- Run heavy clients such as AgentX inside the cluster (`agentx_job.sh`: a Job on the decode trn2 node, no device
  claims, against the in-cluster balancer Service), not on a small control host: the AgentX dataset step grew past
  17 GB and ran our 30 GB control host out of memory. `agentx_c16.sh` runs the same point from a client machine
  through the ALB if it has the memory.
- The balancer, Ingress and PD manifests changed after our first item 4 measurement (balancer request trace on): if
  you change them again, repeat all four ALB checks.

Results of our run: [What was validated](#what-was-validated).

## Scaling to more PD sets and Availability Zones

**Status:** documentation only

A PD set is one prefill node and one decode node in one AZ. **A PD set never spans AZs**: the KV hand-off runs over
EFA, which stays inside one AZ.

To serve more traffic, add prefill and decode servers:

- **The balancer rule is one AZ, not one set.** The balancer takes `--prefill` and `--decode` more than once. For each
  request it picks the prefill DP replica with the fewest prefills in flight and, separately, the decode server with
  the fewest requests in flight, so the prefill and the decode of one request can come from different sets. A
  balancer must therefore list servers of one AZ only: a prefill in one AZ paired with a decode in another fails,
  because the KV hand-off over EFA cannot cross AZs.
- **More servers in the same AZ**: add trn2 nodes (a larger node group or a second one), deploy the extra prefill and
  decode copies with their own names and Services, and start that AZ's balancer with one `--prefill` per prefill
  Service and one `--decode` per decode Service. The shipped `pd-start.sh` passes one of each (`PREFILL_URL`,
  `DECODE_URL`), so change its balancer command for this layout. One balancer Deployment in front of all of them
  balances on the real prefill and decode load, and the ratio need not be 1:1 (for example 2 prefill servers to 1
  decode server). We did not test a prefill handing its KV to the decode of another copy: it needs EFA between all
  trn2 nodes of the AZ (the EFA security group allows all traffic inside itself) and the same parallel settings on
  every prefill server and on every decode server.
- **Servers in another AZ**: in that AZ, a trn2 node group on capacity there, a CPU node group, and a separate
  balancer Deployment that selects that AZ (`topology.kubernetes.io/zone`) and lists only that AZ's servers. Add the
  AZ's public subnet to `ALB_SUBNET_IDS` (one subnet per AZ).
- **One ALB for all AZs**: give every balancer pod one shared label and point the Ingress at one Service that selects
  them all. All balancers are then targets of one target group, and `least_outstanding_requests` sends each new
  request to the balancer with the fewest requests in flight. (Several target groups behind one rule split traffic by
  fixed weights, not by load.) The ALB may send a request to a balancer in another AZ; only the traffic between a
  balancer and its prefill and decode servers must stay in one AZ.

Balancer replicas share no state (each request gets a random bootstrap room), so a balancer Deployment can run more
replicas. Each replica counts only its own requests in flight, so the least-loaded choice is made per replica.

## GPU node group (untested)

**Status:** documentation only. We ran no GPU nodes.

In a mixed cluster each accelerator type gets its own managed node group with its own label and taint, so each pod
lands only where it asks to. [nodegroup/gpu-nodegroup.example.json.tpl](nodegroup/gpu-nodegroup.example.json.tpl) is
an untested example: AMI type `AL2023_x86_64_NVIDIA`, label `dsv41.io/pool=gpu`, taint `nvidia.com/gpu`.

- Devices: the NVIDIA DRA driver for GPUs (or the NVIDIA device plugin) and, for EFA, the EFA DRA driver with a launch
  template like Step 3's ([Manage NVIDIA GPUs](https://docs.aws.amazon.com/eks/latest/userguide/device-management-nvidia.html),
  [EFA and GPU alignment](https://docs.aws.amazon.com/eks/latest/userguide/device-management-efa.html)).
- On a Capacity Block, use the launch-template pattern of Step 3 and capacity type `CAPACITY_BLOCK`.
- This guide's image runs on Neuron only; GPU workloads need their own image.

## Fallback: device plugins instead of DRA

**Status:** documentation only

Use device plugins only where DRA is not available (Kubernetes before 1.34, or a node image without DRA support). A
node uses device plugins or DRA drivers, never both.

- Neuron: the Neuron Helm chart with its device plugin (and the scheduler extension for connected devices), see
  [Neuron Helm chart](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/helm-chart.html) and
  [Kubernetes setup](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/setup.html). LNC 2 is the
  trn2 default.
- EFA: `helm install efa eks/aws-efa-k8s-device-plugin -n kube-system`.
- In the PD pods, replace the resource claim by `aws.amazon.com/neuron: 16`, `vpc.amazonaws.com/efa: 16` and
  `hugepages-2Mi` in both `requests` and `limits`. With the device plugin, `hostNetwork` is possible again.

## Joining existing nodes to EKS

**Status:** documentation only

Instead of replacing existing instances with a managed node group, you can join them to the cluster as
**self-managed nodes**. In outline:

1. The instance needs a kubelet set up for the cluster. The simple way is an EKS-optimized AMI: on AL2023, nodeadm
   reads a `NodeConfig` (cluster name, API endpoint, certificate authority, service CIDR) from user data
   ([Create self-managed Amazon Linux nodes](https://docs.aws.amazon.com/eks/latest/userguide/launch-workers.html));
   for Ubuntu, Canonical publishes EKS images
   ([Create self-managed Ubuntu Linux nodes](https://docs.aws.amazon.com/eks/latest/userguide/launch-node-ubuntu.html)).
   An instance on another image, such as the main tutorial's DLAMI, must be re-imaged or have the node components
   installed by you.
2. Give the instance a node IAM role and create an **access entry** of type `EC2_LINUX` for that role
   ([Create access entries](https://docs.aws.amazon.com/eks/latest/userguide/creating-access-entries.html)).
3. Security groups: the node must reach the cluster security group; keep the EFA self-referencing group.
4. Apply the host settings of Step 3 (RAID0, `vm.max_map_count`, idle states), install the DRA drivers (Step 4), label
   and taint the node as in Step 5, and deploy Step 8 unchanged.

You then own the node lifecycle: AMI and kubelet updates, drains, and the scale-down before a Capacity Block ends
(EKS does it only for managed node groups; see the self-managed steps in
[ML node groups](https://docs.aws.amazon.com/eks/latest/userguide/ml-node-groups.html) and the AWS Node Termination
Handler). For servers outside AWS, see
[Amazon EKS Hybrid Nodes](https://docs.aws.amazon.com/eks/latest/userguide/hybrid-nodes-overview.html).

## Operations

| Situation | What to do |
|---|---|
| Restart the servers | `kubectl -n $NAMESPACE rollout restart deployment/dsv41-prefill deployment/dsv41-decode`; they start on the same nodes and reuse the model and caches on NVMe (measured: both Ready 17 minutes after the command) |
| Switch image input | set `VISION`, `05-deploy-workloads.sh pd`, restart both PD Deployments |
| Update the balancer | `kubectl -n $NAMESPACE rollout restart deployment/dsv41-balancer`; streams in flight finish |
| A trn2 node is replaced | its NVMe is empty: label the new node (`label-pd-node.sh`); the pod copies the model and starts cold. Public-subnet variant: run `attach-trn2-eip.sh` again |
| Capacity Block ends | EKS scales the trn2 node group to 0 40 minutes before the end; to choose the moment, run `03-create-trn2-nodegroup.sh 0` earlier |
| OS patches | keep the EKS nodes out of in-place patching that reboots them (for example a Systems Manager patch baseline with `RebootIfNeeded`): it reboots a node without a drain, and the PD server on it restarts (about 16 minutes for the prefill with its data on NVMe). Update nodes with a new AMI release through a node group update instead (for the trn2 node group this needs a free instance in the Capacity Block) |
| Benchmarks and heavy clients | run them inside the cluster, for example `validate/agentx_job.sh`, not on a small control host |
| Logs | `kubectl -n $NAMESPACE logs deploy/dsv41-prefill` (and `-c fetch-model`, `-c prepare`); server logs also under `/mnt/k8s-disks/0/dsv41/*/logs` on the node |

## Teardown

**Status:** validated live: the from-zero round started with `teardown.sh --plan` and `--yes` against the
first-round cluster (about 40 minutes, including a re-run after the waiter fix). The from-zero environment is left
running

```bash
bash deploy/eks/scripts/teardown.sh --plan    # read-only: what would be deleted and what is kept; TEARDOWN PLAN OK
bash deploy/eks/scripts/teardown.sh --yes     # deletes; TEARDOWN OK
```

`kubectl` must point at the cluster in `EKS_ENV` (the script checks the API endpoint and stops otherwise).
[scripts/teardown.sh](scripts/teardown.sh) deletes, in this order:

1. the Ingress (the load balancer controller deletes the ALB, its target group and its security groups), then the
   namespace with the PD and balancer pods;
2. the trn2 node group (its instances terminate, and the node-local data on NVMe with them), the launch template and
   the EFA security group;
3. the cluster with the CPU node group, the add-ons and the Pod Identity associations (`eksctl delete cluster`);
4. the IAM roles of Step 1 and the load balancer controller policy.

It deletes the launch template, the EFA security group, the IAM roles and the policy only when they carry the tags
the scripts set when they create them; a same-named resource without them is reported `NOT OWNED` and left alone.
The cluster and its node groups must have the tags and settings Steps 2 and 5 create them with, and the cluster may
have no other node group (deleting the cluster would delete it); otherwise the script stops with `TEARDOWN REFUSED`
before it deletes anything. Only a not-found answer counts as absent: if a cluster or node group query fails for any
other reason (access denied, throttling), the script stops before it deletes anything. All of these queries run before
the first deletion. The wait after `delete-nodegroup` is the only later node group query: it ends only on not found
and retries other errors for up to 60 minutes.

It keeps, and checks before and after that they still exist:

- the **ECR repository and its images** (Step 6);
- the **S3 bucket and the model** under `MODEL_S3_URI` with its `SHA256SUMS` (Step 7);
- the **Elastic IP allocations** of `TRN2_EIP_ALLOCATION_IDS` (public-subnet variant): terminating the instances only
  disassociates them. They stay allocated, and billed, until you release them with `aws ec2 release-address`.

It does not touch the Capacity Block, the VPC or its subnets. Nothing it deletes is needed for a rebuild: run the
guide again from Step 1, and Steps 6 and 7 can be skipped because the image and the model are still there. If the
script reports security groups left behind by the load balancer controller, delete them by hand.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| A PD pod stays `Pending`, its resource claim is not allocated | the node publishes no devices (`kubectl get resourceslices`), a DeviceClass is missing, or the node runs a device plugin |
| A PD pod fails with `pod ... using host network can not claim host devices` | a `hostNetwork` pod claimed EFA devices through DRA; the PD pods must use pod networking |
| A PD pod requesting `hugepages-2Mi` stays `Pending` | the node has no EFA interface, or the request is above the node's `hugepages-2Mi` allocatable |
| The trn2 node group reports launch errors | the Capacity Block is not active or has no free instance, or the subnet is not in its AZ |
| The trn2 nodes join but cannot pull images or read S3 | no outbound path: NAT gateway or VPC endpoints (or, public-subnet variant, no Elastic IP yet) |
| The KV hand-off fails (`Decode transfer failed`) | the EFA security group lacks the self-referencing inbound or outbound rule |
| The ALB returns 502 now and then | the ALB idle timeout is not below the balancer's keep-alive of 600 s |
| A long non-streamed request ends with 504 or a closed connection | it was silent for longer than the ALB idle timeout (540 s): stream it |
| The prefill stops during its first warm-up | `SGLANG_WARMUP_TIMEOUT` must be 3600 (the pods set it) |
| `/v1/responses` is missing | `pd.env` lacks the two lines of `set_api.sh on`; `pd-start.sh` runs it at every start |

Problems we met in our run:

| Symptom | Cause and fix |
|---|---|
| The trn2 nodes publish no EFA devices; the `aws-dranet` DaemonSet has 0 pods on them | the chart tolerates no custom taint; `04-install-controllers.sh` adds the toleration for `aws.amazon.com/neuron` |
| `check-trn2-node.sh` reports 0 Neuron devices right after the node is Ready | the Neuron DRA driver publishes its `ResourceSlice` about a minute later; the check waits up to 5 minutes (`DRA_WAIT`) |
| `vm.max_map_count` is 524288 after a reboot | the AMI's `/etc/sysctl.conf` wins at boot over a value set once; the launch template's boot service sets it on every boot. For nodes from an older launch template version: `apply-trn2-host-tuning.sh <node>` |
| Public-subnet variant: a new trn2 node never joins; its console shows nodeadm timing out on EC2 `DescribeInstances` after about 10 minutes | the instance booted without a public address (an instance with several network interfaces gets none). Run `attach-trn2-eip.sh`, then reboot the instance (it keeps its Capacity Block slot) |
| CoreDNS is `DEGRADED` right after the cluster is created | no node yet; it turns `ACTIVE` when the CPU nodes join |
| A check that reads the decode log misses requests | the kubelet rotates container logs at 10 MiB; follow the log (`kubectl logs -f`) for the whole check, as `alb_checks.py` does |
| The control host runs out of memory during AgentX | the dataset step needs more than 17 GB; run `agentx_job.sh` in the cluster |

Server-side problems: the main tutorial's [Troubleshooting](../../README.md#troubleshooting).

## Files

| Path | Content |
|---|---|
| [scripts/env.example](scripts/env.example), [scripts/lib.sh](scripts/lib.sh) | the parameters; shared helpers and derived names |
| [scripts/install-tools.sh](scripts/install-tools.sh) | eksctl, kubectl, helm with checksum checks |
| [iam/](iam/) | `create-iam.sh` and the trust and permission policies; the model bucket policy |
| [cluster/cluster.yaml.tpl](cluster/cluster.yaml.tpl) | eksctl: control plane, add-ons, CPU node group |
| [nodegroup/](nodegroup/) | trn2 launch template data, user data (NodeConfig + host settings), node group; GPU example (untested) |
| [scripts/01-05](scripts/) | the steps: cluster, launch template, trn2 node group, controllers, workloads |
| [scripts/check-trn2-node.sh](scripts/check-trn2-node.sh), [apply-trn2-host-tuning.sh](scripts/apply-trn2-host-tuning.sh), [label-pd-node.sh](scripts/label-pd-node.sh), [attach-trn2-eip.sh](scripts/attach-trn2-eip.sh), [create-model-bucket.sh](scripts/create-model-bucket.sh), [teardown.sh](scripts/teardown.sh) | node check, host tuning on a running node, role label, Elastic IPs (validation only), model bucket (`create`, `check`), teardown (`--plan` read-only, `--yes`) |
| [image/](image/README.md) | Dockerfile, `setup_image.sh`, `build_push.sh`, `smoke_baremetal.sh` |
| [manifests/](manifests/) | ResourceClaimTemplate, PD servers, balancer, Ingress, the pod scripts |
| [validate/](validate/README.md) | the validation and security checks |

## References

- Neuron: [Amazon EKS](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/index.html),
  [DRA](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/dra.html),
  [Helm chart](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/helm-chart.html),
  [EKS prerequisites](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/eks/prerequisites.html),
  [Deep Learning Containers](https://awsdocs-neuron.readthedocs-hosted.com/en/latest/deploy/environments/dlc-images.html)
- Amazon EKS: [ML node groups and Capacity Blocks](https://docs.aws.amazon.com/eks/latest/userguide/ml-node-groups.html),
  [Manage EFA devices](https://docs.aws.amazon.com/eks/latest/userguide/device-management-efa.html),
  [Launch templates](https://docs.aws.amazon.com/eks/latest/userguide/launch-templates.html),
  [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html),
  [Access entries](https://docs.aws.amazon.com/eks/latest/userguide/creating-access-entries.html),
  [AWS Load Balancer Controller](https://docs.aws.amazon.com/eks/latest/userguide/lbc-helm.html),
  [AI/ML performance best practices](https://docs.aws.amazon.com/eks/latest/best-practices/aiml-performance.html)
- Elastic Load Balancing: [ALB attributes and idle timeout](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html)
