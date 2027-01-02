# deploy/eks/validate

The checks we ran to validate this deployment guide. Every script takes the site values as parameters (command line,
or the variables of your `EKS_ENV` file, see `../scripts/env.example`), writes its raw data and a JSON verdict into an
evidence directory you name, and ends with one line `<NAME>_OK` or `<NAME>_FAILED <checks>`. Some checks can also end
`_INVALID` (the condition under test was not reached, for example a request ended too soon: run it once more as the
message says) or `_ERROR` (the check could not be evaluated: fix the cause; it is not a result).

| Script | What it checks | Runs on |
|---|---|---|
| `cluster_checks.sh <dir> [--trn2-count 1]` | cluster version and add-ons; node groups; the trn2 nodes on the Capacity Block (instance, AZ, labels, taints); Neuron DRA devices (16 per trn2.48xlarge) and EFA DRA devices (16, the ones the `efa.networking.k8s.aws` DeviceClass selects) against the devices on the node; no device plugins; NVMe RAID0 under the PD hostPath; CPU nodes; CoreDNS and the AWS Load Balancer Controller on the CPU nodes | a machine with `aws`, `kubectl` |
| `baremetal_checks.py node ... / combine ...` | the image smoke test on plain hosts before the move to EKS: image digest, host networking, Neuron and EFA devices, NIXL over LIBFABRIC, images on, equal tokenizer digests (`VL_TOKCHECK`) on both nodes | each trn2 host (docker), then anywhere |
| `run_api_checks.sh <url> <dir> <ids dir> <image> [model meta dir]` | in this order: `gate_first.py`, `readme_examples.py`, the README's `scripts/structured_output_example.py` and `scripts/smoke.py` | a client that reaches the balancer (through the ALB) |
| `trace_follow.sh start\|status\|stop <dir>`, `gate_quiet.py` | the gate's precondition: the balancer request trace, followed from before the PD pods are Ready, shows no model request between Ready and the first gate request (`run_api_checks.sh` runs `gate_quiet.py` when `TRACE_DIR` is set) | a machine with `kubectl` |
| `gate_first.py` | first tokens of the 16 text gate prompts (`/generate` with token ids, temperature 0, max_new_tokens 1, one after the other) against `gate_reference.json`; the token-id files are checked by sha256 first | same |
| `readme_examples.py` | every request example of the repository README: chat (plain, streamed, thinking, reasoning effort, tool calls and the follow-up turn, Python), images, Anthropic Messages (plain, streamed, thinking, tools and follow-up, image, count_tokens, Python), OpenAI Responses (plain, streamed, reasoning, tools, replay without server state, image, Python). The image is the checkpoint's `inference/examples/images/carrots.jpeg`; the Python cases need openai 3.76.1 and anthropic 2.25.0 | same |
| `alb_checks.py cfg / silent / disconnect / rollout / drain` | the ALB settings (idle timeout below the balancer's 600 s keep-alive, HTTP listener, target type ip, least outstanding requests, `/health`, deregistration delay, inbound only from your CIDR); a non-streamed request silent for more than 60 s completes; a client that closes a stream makes decode release the request within 30 s; a rolling restart of the balancer and a drain of a CPU node under traffic fail no request, and a long stream of the pod being stopped ends normally after that pod's SIGTERM (in-pod TCP probe) and its ALB target's draining; each stream is tied to its balancer pod through an `x-correlation-id` header and the balancer's request trace; node clocks measured and converted, every poll sample and child process recorded (see the script's header) | a client through the ALB, with `kubectl`, python3 boto3 (and `aws` for `cfg`) |
| `respread.sh <dir>` | test preparation after a drain: CoreDNS, the AWS Load Balancer Controller and the balancer back on two nodes (deletes the newest pod of a workload whose pods all sit on one node; records the placement) | a machine with `kubectl` |
| `agentx_c16.sh <work dir> <dir> [900] [16]` | an AgentX point through the ALB (recorded, no threshold) with the README's pinned client | a client machine with enough memory (the dataset step grew past 17 GB) |
| `agentx_job.sh <dir> [900] [16]`, `agentx-job.yaml.tpl` | the same AgentX point as a Kubernetes Job on a trn2 node (tolerates the trn2 taint, no device claims, 16-32 CPUs, 128-192 GiB), against the in-cluster balancer Service; the way we ran it | a machine with `kubectl` (EKS_ENV) |
| `fresh_state.py` | before the first start: the derived-cache directories on the trn2 nodes are absent or empty; the compile cache is recorded | a machine with `kubectl` |
| `security_scan.sh <dir> [base]` | before publishing: no secrets, kubeconfig content, account IDs, load-balancer DNS names, internal IPs, resource IDs or private paths in the commits, their messages and `deploy/eks`; clean tree, commit identity, `.gitignore`, tags unchanged | the repository |
| `aws_security_checks.sh <dir>` | IAM least privilege (Access Analyzer included), private ECR with scan on push and immutable tags, private S3 with TLS only, cluster endpoint limited to your CIDR, access entries, no unneeded privileged pods or exposed Services, IMDSv2, no open security groups | a machine with `aws`, `kubectl` |
| `image_scan.sh <image@digest> <base@digest> <dir>` | no model weights in the image; no secrets in the layers added on top of the Neuron DLC, in the image environment or in its history | a machine with `docker` |

`gate_reference.json` holds the reference first tokens (the final layer-1 PD pair with images on) and the sha256 of
each gate prompt's token-id file. The token-id files are node-local test data of the plugin's test tooling (the 16
gate prompts, made by its `make_text_gate.py`); they are not in this repository, so `gate_first.py` is a regression
check for operators that have them.

Examples (the values in angle brackets are yours):

```bash
export EKS_ENV=$HOME/dsv41-eks.env ALB_URL=http://<ALB DNS name>
bash deploy/eks/validate/cluster_checks.sh /tmp/evidence/item1
PYTHON=<venv>/bin/python bash deploy/eks/validate/run_api_checks.sh $ALB_URL /tmp/evidence/item3 <ids dir> <carrots.jpeg> <model meta dir>
python3 deploy/eks/validate/alb_checks.py disconnect --url $ALB_URL --out /tmp/evidence/item4
```
