# 第 1 层：图片、Messages 和 Responses 接口（`patches/layer1`）

[English](README.md)

第 1 层给本教程的 1P1D 部署加了三样东西：

- **图片输入**（DeepSeek-V4.1-Flash-1214），可选，默认关闭，分工与 GPU 部署相同：图片预处理在 CPU 上做（SGLang 的
  DeepSeek-V4.1 图片处理器，PIL 后端，在两台节点的 tokenizer 进程里），视觉塔（ViT，32 个 block）和 aligner 在 prefill
  节点的 64 个 NeuronCore 上、与语言模型在同一个引擎里算。两个带图请求在首 token 步骤里一起算，与两个文本请求的做法
  相同。decode 节点只在主机侧处理 prompt id。
- **Anthropic Messages 和 OpenAI Responses**：经 balancer 提供 `/v1/messages`、`/v1/messages/count_tokens` 和
  `/v1/responses`，由两台节点上 SGLang 自带的处理函数服务。
- **对所有请求生效的改动**：首 token 采样前检查 logits 是否有限；请求校验错误里不带服务器路径和路由字段；打开图片时，
  chat 渲染之前只接受内联图片。

这些补丁是我们在 qingzwang/sglang-neuron `6b157ec`（第 0 层）之上做的改动，不属于那个仓库。

- [改了什么](#改了什么)
- [打补丁和打开](#打补丁和打开)
- [关掉或回退](#关掉或回退)
- [请求限制](#请求限制)
- [验证](#验证)
- [实测影响](#实测影响)
- [已知限制](#已知限制)
- [代码说明](#代码说明)

## 改了什么

[series](series) 里的 6 个补丁用 `git am` 打在 qingzwang/sglang-neuron `6b157ec` 上。打完后插件的 tree 是
`6b4bf48c...`（[layer.env](layer.env)）：它就是我们测过的代码，只差注释、docstring 和一个测试工具的缺省值
（[代码说明](#代码说明)）。

| 补丁 | 文件 | 作用 |
|---|---|---|
| 0001 `dsv41vl` | `sglang_neuron/models/dsv41/dsv41vl/`（新增：`vit.py`、`vlprog.py`、`encache.py`、`plan.py`、`admit.py`、`__init__.py`） | ViT + aligner 在 prefill 的 64 个 rank 上（TP4 × CP16，编译 2048 / 4608 / 9216 patch 三个桶）；每个 rank 一份设备上的编码缓存（18,431 行；见过的图片不再重新编码）；每个请求的图片计划和准入规则；两台节点 tokenizer 里的图片准入钩子（尺寸、像素、base64、每台节点的解码预算），以及 chat 渲染之前的规则：chat、messages、responses 请求只能带 data URL；编码器和尾部程序的图片（"VL"）版本（embedding 的图片行、图片行上按 `bias_vl` 路由 expert、Engram 的图片掩码）、图片预热，以及两个带图请求一起算首 token |
| 0002 `dsv41` | `dsv41cp/{batch,engine,mlp}.py`、`dsv41pf/layer.py`、`dsv41serve/{prefill_host_cp,nonfinite,launch,model}.py` | `DSV41_VL=1` 时：把每个请求的图片交给 prefill 引擎，启动时加图片预热阶段，批量首 token 调用里带图请求只和带图请求配对，图片行按 `bias_vl` 路由，核对启动参数。对所有请求：`nonfinite.py` 在采样首 token 之前检查 logits；含 NaN 或 inf 时让这个请求（批量调用里的两个成员）以 5xx 失败，打一行 `DSV41_NONFINITE_LOGITS`，保存现场，并告诉流式请求的 decode 交接已失败 |
| 0003 `dsv41serve` | `dsv41serve/worker.py` | `DSV41_VL=1` 时：decode 把 prompt id 保留为 int64（图片位置存的是身份值），自己查表时换成 pad id |
| 0004 `balancer` | `disaggregation/{balancer,body_limit,vl_fetch,protocols}.py` | balancer 上的请求体上限（缺省 192 MiB），`DSV41_VL=1` 时节点上也有；`DSV41_BAL_FETCH_IMAGES=1` 时 balancer 把 `http(s)` 图片 URL 下载一次后内联，两台节点都不下载任何东西；`/v1/messages`、`/v1/messages/count_tokens`、`/v1/responses` 三个路由，按各自协议处理流、错误和重试；SGLang 会丢掉图片的位置上有图时返回 400；错误回答里不带服务器地址和源码位置 |
| 0005 `dsv41api` | `dsv41api/{__init__,responses_guard,error_scrub}.py`、`general_plugin.py` | `DSV41_API_RESPONSES_GUARD=1` 时：每个 Responses 请求的 `reasoning.encrypted_content` 最多解压 16 MiB。每次启动 DeepSeek-V4.1 时：请求校验错误去掉源码位置，PD 路由字段的值换成 `<redacted>`。`general_plugin.py` 注册这些钩子和图片钩子；钩子锁定的 SGLang 源码对不上时拒绝启动 |
| 0006 `pd tools` | `tools/dsv41/pd/{fresh_pd,pd_remote}.sh`、`tools/dsv41/vision/{vl_tokcheck,vl_perf,vlcommon}.py`、`tools/dsv41/vision/testdata/perf_seeds.json` | `DSV41_VL=1` 时，`fresh_pd.sh` 在启动服务之前比较两台节点 tokenizer 的图片预处理（`vl_tokcheck.py`），文本预热之后发 1 个不计时和 3 个计时的带图请求（`vl_perf.py --startup`）；`pd_remote.sh` 在远端登录文件之后重新导出 driver 的 `DSV41_PD_ENV` |

`DSV41_VL` 不设或为 `0` 时不导入任何图片模块。首 token 检查、错误清理和 balancer 的请求体上限（192 MiB）一直生效；
`openai` 2.8.0 在服务进程的导入路径上时两个接口路由才能用（[scripts/set_api.sh](../../scripts/set_api.sh)）。

## 打补丁和打开

在[第 3 步](../../README.zh-CN.md#第-3-步安装软件)和[第 4 步](../../README.zh-CN.md#第-4-步节点间-ssh-和-pdenv)之后
（或在已有的第 0 层部署上）。**decode 节点**：服务在运行时先停掉：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/stop_pd.sh
```

**两台节点**：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && git pull    # 取得带 patches/layer1 的本仓库
bash scripts/apply_patches.sh layer1   # API_ON ... (md5 ...)，然后 APPLY_OK layer1 (tree 6b4bf48c...)
bash scripts/set_vision.sh on          # 只在需要图片输入时：VISION_ON ... (md5 ...)，两台节点的 md5 相同
```

**decode 节点**：按第 6 步启动，等到 `START_OK`：

```bash
nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/start_serve.log
```

- [scripts/apply_patches.sh](../../scripts/apply_patches.sh) 核对 checkout 在第 0 层且没有改动，建本地分支
  `tutorial/layer1`，用 `git am` 打补丁，核对结果 tree，然后运行 `scripts/set_api.sh on`。`apply_patches.sh layer1
  --code-only` 只打补丁（不需要 root），例如打在 `DSV41_REPO` 指定的临时克隆上。
- [scripts/set_api.sh](../../scripts/set_api.sh) `on` 把 `openai==2.8.0` 装进 `$DSV41_ROOT/openai_pkg`（wheel 的 sha256
  锁定在 [config/versions.env](../../config/versions.env)；`pip --no-deps --no-index --require-hashes` 装进暂存目录，
  按 wheel 的文件清单核对后再改名），并在 `pd.env` 里写两行：`DSV41_EXTRA_PYTHONPATH=$DSV41_ROOT/openai_pkg` 和
  `DSV41_API_RESPONSES_GUARD=1`。任何一步失败都在改名之前停下，`pd.env` 保持原样。SGLang 的 Responses 代码需要 openai
  2.8.0；服务 venv 里是 2.6.1，不改动。
- [scripts/set_vision.sh](../../scripts/set_vision.sh) `on` 写入 `DSV41_VL=1`、`DSV41_BAL_FETCH_IMAGES=1`、
  `SGLANG_WARMUP_TIMEOUT=3600` 和

  ```bash
  EXTRA='--enable-multimodal --image-processor-backend pil --limit-mm-data-per-request {"image":64} --tool-call-parser deepseekv41 --reasoning-parser deepseek-v41'
  ```

  （插件的 `serve_pd.sh` 按空白切分 `EXTRA`，所以 JSON 里没有空格）。
- 打开图片时，启动日志在 `FRESH_PD_READY` 之前先有 `VL_TOKCHECK prefill <digest>` 和 `VL_TOKCHECK decode <digest>`
  （两者相同），再有 `VL_STARTUP_TTFT large|medium|small <秒>`；两台服务的日志里都有 `API_RESPONSES_GUARD on 16777216`。
- 打开图片后第一次启动要编译图片程序：空编译缓存时到 `FRESH_PD_READY` 用了 26.3 分钟（其他几次最长 36 分钟），从缓存
  重启 15.5 分钟（第 0 层：10.3–12.5 分钟）。SGLang 缺省的预热时限 1800 秒会在这样的启动中停掉 prefill；
  `SGLANG_WARMUP_TIMEOUT=3600` 把它放宽。关掉图片时启动编译的程序与第 0 层相同。
- 首 token 的 logits 不是有限值的请求，prefill 会把现场存在 `DSV41_PF_NONFINITE_DIR` 下（缺省 `$PF_ROOT/nonfinite`，
  即 `/mnt/nvme/dsv41/prefill/nonfinite`）：`ids.npy`（prompt 的 token id）、`logits.npy`、`images.json`（图片的身份和
  位置，不含像素）、`meta.json`，每个进程最多 32 份。这些文件随时可以删；`DSV41_PF_NONFINITE_DIR=off` 时只打日志行。

请求的写法：[README，第 1 层](../../README.zh-CN.md#第-1-层图片messages-和-responses-接口)（图片、`/v1/messages`、
`/v1/responses`、客户端做的结构化输出）。

## 关掉或回退

| 目标 | 两台节点 | 之后 |
|---|---|---|
| 只用文本，保留第 1 层代码 | `bash scripts/set_vision.sh off` | 重启服务 |
| 保留第 1 层代码，不要 `/v1/responses` | `bash scripts/set_api.sh off`（去掉那两行；`openai_pkg` 改名为 `openai_pkg.off`） | 重启服务 |
| 回到第 0 层 | `bash scripts/set_vision.sh off && bash scripts/apply_patches.sh --revert`（`--revert` 会先运行 `set_api.sh off`） | 重启服务（程序要重新编译） |
| 查看当前在哪一层 | `bash scripts/apply_patches.sh --status` | |

关掉图片时，对带图请求的处理与第 0 层相同：chat 消息里带 `image_url` 返回 400，`/generate` 忽略 `image_data`。

## 请求限制

| 限制 | 值 | 超出时 |
|---|---|---|
| 每个请求的图片数 | 64（`--limit-mm-data-per-request {"image":64}`） | 400 "65 images in one request; at most 64" |
| 单张图片 | 20 MiB 字节；89,478,485 像素（Pillow 的缺省值）；边长最多 32,768 | 400 |
| 一个请求的全部图片 | 128 MiB（`DSV41_VL_MAX_REQ_IMAGE_BYTES`）；128,000,000 像素（`DSV41_VL_MAX_REQ_PIXELS`） | 400 |
| 请求体 | balancer 和节点上都是 192 MiB（`DSV41_BAL_MAX_BODY_BYTES`、`DSV41_VL_MAX_BODY_BYTES`） | 413 |
| 同时解码的图片 | 每台节点 256,000,000 像素（`DSV41_VL_MAX_INFLIGHT_PIXELS`） | 请求等待（不报错） |
| 图片格式 | Pillow 能打开的格式（PNG、JPEG、GIF、WebP、BMP 等） | 400 "image bytes cannot be decoded" |
| 节点接受的图片来源 | 只接受内联：`data:image/...;base64,` URL（chat、messages、responses）或裸 base64（`/generate`） | 400 "only inline images are accepted ..." |
| balancer 下载的图片 URL | `http`/`https`，端口 80 和 443（`DSV41_BAL_FETCH_PORTS` 可加端口），只允许公网地址（不允许回环、私网、链路本地和元数据地址），最多 3 次重定向，10 秒，20 MiB | 400 "image fetch refused: <原因>" |
| SGLang 会丢掉的图片（Messages：`system`、assistant 的 `tool_result`、更深的嵌套、`file` 来源；Responses：`system` / `developer` 消息、工具输出、只有 `file_id`） | 拒绝 | 400 "image not deliverable: <位置>" |
| 每个 Responses 请求解压后的 `reasoning.encrypted_content` | 16 MiB（`DSV41_API_RESPONSES_GUARD=1`） | 400 "reasoning.encrypted_content decodes to more than 16777216 bytes in one request" |
| 视频、音频 | 不在模型的能力范围内：模型本身只支持文本和图片输入（1214 模型卡的任务类型是 image-text-to-text；它的配置和对话模板里只有图片占位符） | 400 |
| 调用方自带的 `mm_hashes` | 不支持 | 400 |

## 验证

补丁在两台 trn2.48xlarge 上测试，软件与第 0 层相同（Neuron SDK 2.34.0、SGLang `43881a7`、1214 权重）。用来判定各条目的
运行都在同一份测过的代码上；有两个数字来自更早代码上的运行，已注明（[results/README.md 第 9 节](../../results/README.md#9-layer-1)）。
设备运行之前登记了三组验收条目（之后的修订在受影响的测量之前重新登记），用脚本判定：图片输入（47 条）、两个接口（39 条）、
对所有请求生效的改动（23 条）。并没有全部通过；没通过的条目，以及测量后放宽了什么，列在
[results/README.md 第 9 节](../../results/README.md#9-layer-1)。摘要：

- **文本路径不变**：单节点上 16 个文本 prompt 与第 0 层逐位相同，做了两遍；关掉图片时 prefill 和 decode 编译的程序与第
  0 层相同（空缓存时 69 个和 18 个）；两台节点上文本的首 token 和 prompt id 与第 0 层相同。
- **带图配对与单独计算对比**：在不受图片影响的行上，批量读图程序与批量文本程序的结果相同（3 个编码器程序 × 3 个桶，
  差异为 0）；配对时的首 token logits 与同样两个请求分开算时一致（余弦 ≥ 0.99999999999996）；配对的两个成员互不看到
  对方的图片；负载下 93%–98% 的带图请求是配对算的。
- **视觉塔与参考实现对比**：图片预处理与官方参考实现（checkpoint 里的 `inference/`）相同；ViT 输出的误差在参考实现自己
  的 bf16 路径的误差之内；带图 prompt 的首 token 与 CPU 上的参考模型相同。
- **功能**：多张图、跨分块边界的图片、同一段文字配两张不同的图（不串图）、前缀缓存命中、取消、编码缓存淘汰（478 次
  淘汰、188 次重新编码，首 token 相同）、图片与工具调用和 thinking 一起用、`/generate` 带图、上面的各项限制。
- **Messages 和 Responses**：文本、thinking、并行工具调用和它的往返、agent 循环、count_tokens、流式事件顺序、错误格式、
  被拒的图片和 URL、16 MiB 上限（单元测试在上限和超出 1 个字节时，以及经 balancer 和直连两台节点的 1 GiB 请求）、无
  状态多轮重放，三个入口并发 16 跑 10 分钟（983 / 971 / 997 个请求，没有 HTTP 错误，没有重启）。
- **首 token 检查**：注入了 NaN/inf logits 的请求返回 500（配对时两个成员都失败），其他请求和之后的请求不受影响，服务
  不重启，请求占用的引擎状态都已释放，现场已保存；流式请求在 0.27–0.42 秒内以错误结束，失败通知发到全部 64 个 decode
  端点。带图和文本请求交替的两小时浸泡（14,777 个和 17,173 个）没有非 200 的回答，没有重启，没有非有限的 logits。
- **错误回答**：在清理的单元测试里和经 balancer 时，格式错误请求的错误回答里都没有服务器路径、源码位置、内网地址或路由
  字段的值。
- **精度**（各 200 题子集，不开思考，贪心）：DocVQA ANLS 0.964（去掉图片 0.037）；MMMU-Pro（standard，10 个选项）0.585
  （去掉图片 0.355），开思考 0.77；打开图片时 GSM8K 1279/1319，经 chat / messages / responses 分别是 1274 / 1276 / 1277。

## 实测影响

AgentX c16，3600 秒，压测模式（同第 9 步），只有文本请求：

| 配置 | 输出 tok/s | TPOT p50（ms） | 交互 p50 | TTFT 均值（s） | TTFT p90（s） |
|---|---:|---:|---:|---:|---:|
| 第 0 层，不加 parser 参数（第 9 步的表） | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 |
| 第 0 层，加 parser 参数 | 569.27 | 9.82 | 101.81 | 0.883 | 1.566 |
| 第 1 层，关掉图片 | 568.12 | 9.85 | 101.48 | 0.874 | 1.519 |
| 第 1 层，打开图片 | 567.87 | 9.82 | 101.84 | 0.887 | 1.578 |
| 第 1 层，打开图片，不带 openai 2.8.0 目录 | 567.72 | 9.82 | 101.77 | 0.886 | 1.563 |
| 第 1 层，打开图片，不带 openai 2.8.0 目录，另外每 5 秒 1 个带图请求（共 958 个） | 567.10 | 9.89 | 101.09 | 0.951 | 1.746 |

带图请求（一张新图加一个短问题，经 balancer）：

| | 大 1302×1302（994 个图片 token） | 中 1024×768（496） | 小 544×544（184） |
|---|---:|---:|---:|
| 并发 1 的 TTFT p50，带图 / 同长度文本（s） | 0.503 / 0.303 | 0.428 / 0.292 | 0.384 / 0.283 |
| 并发 16 的请求/秒，带图 / 文本（输出 64 个 token） | 3.80 / 4.64（0.82） | 4.22 / 4.82（0.88） | 4.54 / 5.09（0.89） |
| 并发 16 的 TPOT p50，带图 / 文本（ms） | 15.1 / 12.4 | 15.1 / 12.2 | 15.6 / 12.3 |
| 并发 16 的 TTFT p90，带图 / 文本（s） | 3.27 / 2.80 | 2.95 / 2.71 | 2.65 / 2.53 |

- 首 token 步骤里带图请求一个一个算时（在不含配对的构建上实测），并发 16 的带图处理量是文本的 0.67–0.70，TTFT p90
  比文本高 1.1–1.4 秒；配对后是 0.82–0.89 和 0.12–0.47 秒。
- 同一张图再问一次（命中编码缓存）：TTFT 0.525 秒；历史里有 10 张图的第 11 轮：1.11 秒。
- 两个接口在并发 1 时（各 20 个请求，与同一次运行里的 chat 对比）：TTFT 中位数 0.295 秒（messages）、0.294 秒
  （responses）、0.294 秒（chat）；解码速度中位数 64.5、64.3、64.2 tok/s。
- prefill 每个逻辑核的设备显存（24 GiB）：打开图片时 READY 时 23.03–23.27 GiB，300 个带图请求之后最高 23.36 GiB（第 0
  层：21.2–21.4）；decode 不变（19.32–19.36 GiB）。

## 已知限制

- **带图回答解码较慢。** 并发 16、每个请求都带图时，TPOT 比同长度文本请求高 22%–27%：带图回答的投机接受长度更低（2.53，
  文本 2.94–3.18；在图片位置上 draft 层得到的输入与官方参考实现相同，这是模型本身的特性）。每秒请求数是文本的 0.82–0.89。
- **混合负载下慢尾偏慢**：AgentX c16 旁边每 5 秒 1 个带图请求时，TTFT p90 是 1.746 秒，同一配置没有带图请求时 1.563 秒
  （+12%；[实测影响](#实测影响)表里“第 1 层，打开图片，不带 openai 2.8.0 目录”的两行）；吞吐和 TPOT 不变。诊断没有
  找到原因。
- **打开图片时 prefill 显存余量小**：每个逻辑核 24 GiB 里用掉 23.03–23.36 GiB，比我们要求的 1 GiB 余量少。所有测试（包括
  两小时浸泡和 300 个请求的压力测试）都没有出现显存不足。原因是 9 个批量读图程序（打开图片时 prefill 编译缓存里有 115
  个程序）；它们只在打开图片时编译。
- **打开图片时启动时间长**：空编译缓存时 26–36 分钟；需要 `SGLANG_WARMUP_TIMEOUT=3600`（`set_vision.sh on` 会写入），
  否则 SGLang 1800 秒的预热时限会停掉 prefill。
- **首 token 采样时 logits 含 NaN/inf**，原因不明：测试中出现过两次（一次在 300 秒的带图吞吐测试的文本对照轮里，出事的是
  文本请求；一次在关掉图片的一小时 AgentX 里）；按同样的流量回放都没有复现。有了检查后只有出事的请求失败（批量调用里
  两个成员都失败；配对成员在 decode 上的报错是 SGLang 的 `Failed due to an unknown reason from another rank`），服务
  继续运行。客户端遇到 5xx 应重试。保存的现场没有记下缓存前缀从哪里来。
- **流式请求的失败通知可能丢失**：prefill 经 SGLang 的 KV 状态通道逐个端点发给 decode，不阻塞，最多重试 0.5 秒。状态
  通道整体不通，或消息被收下却没送到 decode 时，客户端的流要等到 decode 的等待超时才结束（插件 `serve_pd.sh` 里是 3600
  秒）。prefill 侧的其他失败（准入时拒绝的图片、引擎不变量）也不通知 decode；这些在打补丁之前就是这样。
- **超大请求体上的错误清理**：节点清理校验错误文字的耗时随长度线性增长，在 2–8 MiB 的请求体上约每 MiB 0.2 秒；按此推算，
  接近 192 MiB 上限、专门构造的请求体可以让节点的事件循环占用约 40 秒。
- **1 个 token 的回答可能为空**（用 parser 参数时）：如果只生成了 1 个 token，而它是 `</think>`、多字节字符的前半个或
  `\n\n`，回答里没有 `content`，也没有 `reasoning_content`（`finish_reason` 为 `length`），开不开思考、流式与否都一样。
  GPU 上的 SGLang 也是这样回答。压测客户端会把它记为错误（每小时 AgentX 有 0–3 个 warm-up 请求）。
- **新版 SDK 的严格校验会报错**：openai SDK 3.76.1 解析非流式 chat 回答时（`metadata.weight_versions` 是列表），anthropic
  SDK 2.25.0 解析开思考的非流式 Messages 回答时（`thinking` 块没有 `signature`）。常规调用不受影响，也不丢字段。
- 第 0 层的 prefill 重启循环照样适用；重启时也会重新做图片预热。

## 代码说明

- 公开的文件与测过的文件只差两处：注释和 docstring 里去掉了内部路径和内部编号，一个测试工具（`vlcommon.py`）的缺省结果
  目录改成了当前目录。产品代码的行为与测过的版本相同：每个 Python 文件去掉 docstring 后的语法树与测过的文件相同
  （`vlcommon.py` 只差那个缺省值），每个文件的行数相同，shell 脚本只有注释行不同。下面这些内部引用保留了下来，因为去掉
  它们要改的不只是注释行或 docstring：
  - 我们设计说明的章节号和验收条目号（两者都不在本仓库里）：`launch.py` 里两条启动报错（`DESIGN 4.1`、`DESIGN 4.5`），
    `fresh_pd.sh` 里两处行尾注释（`(DESIGN 9)`、`(C-2)`），`perf_seeds.json` 的 `note` 字段（`DESIGN 13.1`）；
  - 补丁 0006 的测量脚本把结果写成我们验收条目的记录：`vl_perf.py` 在代码里写着条目号（`write_part("R-2", ...)`、
    `write_part("R-3", ...)`、`write_part("R-4", ...)`、`item_dir("R-2")`、`item_dir("R-3")`）；`vlcommon.py`
    （`write_part`、`item_dir`）保留了我们测试环境的目录 `/mnt/nvme/dsv41_vision`：这个目录存在时结果写到它的 `results`，
    否则写到 `DSV41_CTL_RESULTS` 或 `WORK`（缺省为当前目录）下的 `results/P2`，`DSV41_VRESULTS` 优先于这几处；测试图片
    从它的 `testdata` 读，除非设了 `DSV41_TESTDATA`。`fresh_pd.sh` 的启动检查不用这两个目录。
- ViT 的残差流是 fp32（attention 和 MLP 的输出按 fp32 相加；写进编码缓存的图片 embedding 是 bf16）。官方参考实现的残差
  是 bf16。用 fp32 时 ViT 的输出比参考实现自己的 bf16 路径更接近 fp32 计算。
- `--enable-multimodal` 会让 SGLang 给 tokenizer 设 `TOKENIZERS_PARALLELISM=false`；DeepSeek-V4.1 的对话编码器于是单线程
  编码长 prompt（505k token 用 0.585 秒而不是 0.083 秒，两台节点都是）。补丁在 tokenizer 创建之后把这个变量恢复成原来的
  值，这一点与上游 SGLang 不同。HF tokenizers 在 fork 出的进程里会自己关掉并行；我们的压力测试和浸泡都没有发现问题。
- 钩子按源码的 md5 锁定它们包装的 SGLang 函数（`43881a7`）；换了别的 SGLang 构建会拒绝启动，而不是运行没核对过的代码。
