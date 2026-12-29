# 第 1 层：图片输入（`patches/01-vision`）

[English](README.md)

在本教程的 1P1D 部署上给 DeepSeek-V4.1-Flash-1214 加上图片输入，分工与 GPU 部署相同：图片预处理在 CPU 上做（SGLang
的 DeepSeek-V4.1 图片处理器，PIL 后端，运行在两台节点的 tokenizer 进程里）；视觉编码器（ViT，32 层）和 aligner 在
prefill 节点的 64 个 NeuronCore 上运行，与语言模型在同一个引擎里。decode 节点只在主机侧处理 prompt ids。

这些补丁是我们在 qingzwang/sglang-neuron `6b157ec`（第 0 层）之上做的改动，不属于那个仓库。

- [改了什么](#改了什么)
- [应用和打开](#应用和打开)
- [关掉或回退](#关掉或回退)
- [请求限制](#请求限制)
- [验证结果](#验证结果)
- [实测影响](#实测影响)
- [已知限制](#已知限制)
- [代码说明](#代码说明)

## 改了什么

[series](series) 里的 4 个补丁用 `git am` 应用到 qingzwang/sglang-neuron `6b157ec` 上。应用后插件的 git tree 是
`5291d48f...`（[layer.env](layer.env)），它就是我们测试的代码，只有注释、docstring
和一个测试工具的默认值不同（见[代码说明](#代码说明)）。

| 补丁 | 文件 | 内容 |
|---|---|---|
| 0001 `dsv41vl` | `sglang_neuron/models/dsv41/dsv41vl/`（新增：`vit.py`、`vlprog.py`、`encache.py`、`plan.py`、`admit.py`、`__init__.py`） | ViT + aligner 跑在 prefill 的 64 个 rank 上（TP4 × CP16，编译 2048 / 4608 / 9216 patch 三个桶）；每个 rank 一份设备上的编码缓存（18,431 行，见过的图不再重算）；每个请求的图片计划和准入规则；两台节点 tokenizer 里的图片准入钩子（字节数、像素数、base64、每节点的解码预算）；编码器和尾段程序的带图（VL）版本：embedding 的图片行、图片行用 `bias_vl` 选专家、Engram 的图片掩码 |
| 0002 `dsv41` | `general_plugin.py`、`dsv41cp/{batch,engine,mlp}.py`、`dsv41pf/layer.py`、`dsv41serve/{launch,model,prefill_host_cp,worker}.py` | `DSV41_VL=1` 时：注册 tokenizer 钩子，把每个请求的图片交给 prefill 引擎，启动时多一个带图 warm-up 阶段，带图请求不参与首 token 的两两配对，prompt ids 保持 int64（图片位置带图片身份值）并在 decode 主机侧换成 pad id，检查启动参数 |
| 0003 `balancer` | `disaggregation/{balancer,body_limit,vl_fetch}.py` | balancer 上的请求体上限（默认 192 MiB），`DSV41_VL=1` 时节点上也有；`DSV41_BAL_FETCH_IMAGES=1` 时 balancer 把 `http(s)` 图片 URL 下载一次、改成内联数据，两台节点都不对外下载 |
| 0004 `pd tools` | `tools/dsv41/pd/{fresh_pd,pd_remote}.sh`、`tools/dsv41/vision/{vl_tokcheck,vl_perf,vlcommon}.py`、`tools/dsv41/vision/testdata/perf_seeds.json` | `DSV41_VL=1` 时 `fresh_pd.sh` 在启动服务前比较两台节点 tokenizer 的图片预处理结果（`vl_tokcheck.py`），文本 warm-up 之后发 1 个不计时、3 个计时的带图请求（`vl_perf.py --startup`）；`pd_remote.sh` 在远端登录文件之后再导出一次 driver 的 `DSV41_PD_ENV` |

`DSV41_VL` 不设或为 `0` 时，不导入任何图片模块，服务路径与第 0 层相同（实测见下）。只有 balancer 的请求体上限（192 MiB）
一直生效。

## 应用和打开

在[第 3 步](../../README.zh-CN.md#第-3-步安装软件)和[第 4 步](../../README.zh-CN.md#第-4-步节点间-ssh-和-pdenv)之后做（已经在跑
第 0 层的部署也可以）。**decode 节点**：如果服务在跑，先停掉：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && bash scripts/stop_pd.sh
```

**两台节点**：

```bash
cd ~/deepseek-v4.1-flash-sglang-neuron && git pull    # 取到带 patches/01-vision 的本仓库
bash scripts/apply_patches.sh 01-vision    # APPLY_OK 01-vision (tree 5291d48f...)
bash scripts/set_vision.sh on              # VISION_ON ... (md5 ...)：两台节点的 md5 必须相同
```

**decode 节点**：按第 6 步启动，等到 `START_OK`：

```bash
nohup bash scripts/start_pd.sh serve > /dev/null 2>&1 &
tail -f /mnt/nvme/dsv41/logs/start_serve.log
```

- [scripts/apply_patches.sh](../../scripts/apply_patches.sh) 检查 checkout 在第 0 层且没有改动，建本地分支
  `tutorial/01-vision`，用 `git am` 应用补丁，再核对应用后的 tree。
- [scripts/set_vision.sh](../../scripts/set_vision.sh) `on` 在 `pd.env` 里写三项：`DSV41_VL=1`、`DSV41_BAL_FETCH_IMAGES=1` 和

  ```bash
  EXTRA='--enable-multimodal --image-processor-backend pil --limit-mm-data-per-request {"image":64} --tool-call-parser deepseekv41 --reasoning-parser deepseek-v41'
  ```

  （插件的 `serve_pd.sh` 按空白拆分 `EXTRA`，所以 JSON 里不能有空格）。
- 启动日志里先有 `VL_TOKCHECK prefill <摘要>` 和 `VL_TOKCHECK decode <摘要>`（两者相同），`FRESH_PD_READY` 之前有
  `VL_STARTUP_TTFT large|medium|small <秒>`。
- 应用补丁后的第一次启动会重新编译程序（至少是图片程序）。打开图片时实测：编译缓存为空时 22.0 分钟到 `FRESH_PD_READY`，
  有缓存时重启 14.0 分钟（第 0 层 10.3–12.5 分钟），多出的时间是带图 warm-up。

**发一张图**（decode 节点，`U`、`M` 同第 7 步）。本地文件转成 data URL：

```bash
IMG=$(base64 -w0 /path/to/picture.jpg)
curl -s $U/v1/chat/completions -H 'Content-Type: application/json' -d '{"model": "'$M'", "max_tokens": 256,
  "messages": [{"role": "user", "content": [
    {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,'$IMG'"}},
    {"type": "text", "text": "What is in this picture? Answer in one sentence."}]}]}'
```

- 经 balancer（`:8000`）时 `image_url.url` 也可以是 `https://` 地址，由 balancer 下载。
- 一条消息里多张图、历史轮次里的图、thinking（`chat_template_kwargs.thinking`）和工具调用都可以和图片一起用。
- 原生 `/generate`：`"image_data": ["<data URL 或 base64>"]`，prompt 文本里每张图一个 `<｜deepseek_image｜>` 占位符
  （模型自带的 `encoding/encoding.py` 渲染 `image_url` 时生成的就是它）；图片会被使用，不再被丢掉。占位符个数与图片数
  不一致时返回 400。
- Python 的 `openai` 包传同样的 `content` 列表即可。

## 关掉或回退

| 目的 | 两台节点 | 然后 |
|---|---|---|
| 只用文本，保留第 1 层代码 | `bash scripts/set_vision.sh off` | 重启服务 |
| 回到第 0 层 | `bash scripts/set_vision.sh off && bash scripts/apply_patches.sh --revert` | 重启服务（程序会重新编译） |
| 查看当前层 | `bash scripts/apply_patches.sh --status` | |

关掉图片后，带图请求的行为与第 0 层相同：chat 消息带 `image_url` 返回 400，`/generate` 忽略 `image_data`。

## 请求限制

| 限制 | 值 | 超出时 |
|---|---|---|
| 每个请求的图片数 | 64（`--limit-mm-data-per-request {"image":64}`） | 400 "65 images in one request; at most 64" |
| 单张图 | 20 MiB；89,478,485 像素（Pillow 默认值）；边长不超过 32,768 | 400 |
| 一个请求的全部图片 | 128 MiB（`DSV41_VL_MAX_REQ_IMAGE_BYTES`）；128,000,000 像素（`DSV41_VL_MAX_REQ_PIXELS`） | 400 |
| 请求体 | balancer 和节点都是 192 MiB（`DSV41_BAL_MAX_BODY_BYTES`、`DSV41_VL_MAX_BODY_BYTES`） | 413 |
| 同时解码的图片 | 每节点 256,000,000 像素（`DSV41_VL_MAX_INFLIGHT_PIXELS`） | 请求排队等待，不报错 |
| 图片格式 | Pillow 能打开的格式（PNG、JPEG、GIF、WebP、BMP 等） | 400 "image bytes cannot be decoded" |
| 节点接受的图片来源 | 只接受内联图片：`data:image/...;base64,` URL 或 base64 | 400 "only inline images are accepted ..." |
| balancer 下载的 URL | `http`/`https`，端口 80、443（`DSV41_BAL_FETCH_PORTS` 可加端口），只允许公网地址（不允许回环、私网、链路本地和元数据地址），最多 3 次跳转，10 秒，20 MiB | 400 "image fetch refused: <原因>" |
| 视频、音频、调用方提供的 `mm_hashes` | 不支持 | 400 |

## 验证结果

在两台 trn2.48xlarge 上测试，软件与第 0 层相同（SDK 2.34.0、SGLang `43881a7`、1214 权重），对照设备运行之前登记的
47 条验收标准，由脚本判定。摘要（详见 [results/README.md 第 9 节](../../results/README.md#9-image-input-layer-1)）：

- **纯文本路径不变**：单节点上 16 条文本 prompt 与第 0 层逐位相同；文本程序和数量不变（全新缓存上 prefill 69 个、
  decode 18 个 NEFF，与第 0 层相同）；PD 上文本的首 token 和 prompt ids 与第 0 层相同。
- **视觉编码器对照官方参考实现**：30 张图的预处理与官方参考（模型自带的 `inference/`）逐位相同；12 种尺寸的 ViT 输出
  误差在参考实现自己的 bf16 误差之内；14 条带图 prompt 的首 token 与 CPU 参考模型相同，KL 中位数 1.9e-5。
- **功能**：多图、图片跨 chunk 和子块边界、两张不同的图配相同文字（不串图）、前缀缓存命中、中途取消、编码缓存淘汰、
  图片与工具调用和 thinking 同时使用、`/generate` 带图、上面的各项限制。
- **精度**（200 题子集，不开思考，贪心）：DocVQA ANLS 0.966（去掉图片 0.037）；MMMU-Pro（standard，10 选项）0.585
  （去掉图片 0.355），开思考 0.78；GSM8K 1280/1319（97.04%）。

## 实测影响

AgentX c16，3600 秒，压测模式（同第 9 步），只有文本请求：

| 配置 | 输出 tok/s | TPOT p50（ms） | 交互 p50 | TTFT 均值（s） | TTFT p90（s） |
|---|---:|---:|---:|---:|---:|
| 第 0 层，不加 parser 参数（第 9 步的表） | 567.70 | 9.89 | 101.13 | 0.856 | 1.501 |
| 第 0 层，加 parser 参数 | 568.75 | 9.83 | 101.70 | 0.879 | 1.575 |
| 第 1 层，关掉图片（`set_vision.sh off`） | 567.90 | 9.83 | 101.71 | 0.886 | 1.529 |
| 第 1 层，打开图片，只有文本请求 | 567.22 | 9.83 | 101.64 | 0.896 | 1.536 |
| 第 1 层，打开图片，另外每 5 秒 1 个带图请求（共 955 个） | 567.25 | 9.89 | 101.06 | 0.948 | 1.754 |

带图请求（一张没见过的图配一个短问题，经 balancer）：

| | 大图 1302×1302（994 个图片 token） | 中图 1024×768（496） | 小图 544×544（184） |
|---|---:|---:|---:|
| 并发 1 的 TTFT p50，带图 / 同长度文本（s） | 0.499 / 0.301 | 0.436 / 0.291 | 0.389 / 0.283 |
| 并发 16 的每秒请求数，带图 / 文本（输出 64 token） | 3.12 / 4.68（0.67） | 3.38 / 4.82（0.70） | 3.56 / 5.11（0.70） |
| 并发 16 的 TPOT p50，带图 / 文本（ms） | 14.6 / 12.4 | 14.9 / 12.1 | 15.0 / 12.3 |
| 并发 16 的 TTFT p90，带图 / 文本（s） | 4.16 / 2.76 | 3.87 / 2.71 | 3.63 / 2.51 |
| 所用桶的 ViT 设备时间（9216 / 4608 / 2048 patch，ms） | 39.4 | 34.5 | 28.2 |

- 同一张图再问一次（命中编码缓存）：TTFT 0.498 秒；历史里有 10 张图的第 11 轮：1.14 秒。
- prefill 设备内存：每个逻辑核最多 22.67 GiB / 24 GiB（第 0 层 21.2–21.4）；decode 不变。

## 已知限制

- **高并发时带图请求的处理量约为文本的 0.7。** 并发 16、每个请求都带图时，每秒请求数是同长度文本请求的 0.67–0.70，
  TPOT 高 18–23%，TTFT p90 多 1.1–1.4 秒。原因有两个：首 token 那一步文本请求两个一起算、带图请求一个一个算（两个文本
  请求 0.388 秒，一个带图请求 0.287 秒；图片本身只多约 0.03–0.04 秒）；带图回答的投机接受长度更低（2.53–2.55，文本
  2.94–3.18；草稿层看不到图片，这是模型本身的特性）。
- **混合负载下最慢的那批请求偏慢**：AgentX c16 加每 5 秒 1 个带图请求时，TTFT p90 1.754 秒，没有带图请求时 1.536 秒
  （+14%）；吞吐和 TPOT 不变。
- **开 reasoning parser 和思考时，只生成 1 个 token 的回答可能为空或是"�"**：唯一的 token 是 `</think>` 时被解析器去掉，
  回答为空；是多字节字符的前半个时，回答是"�"。AgentX 运行里压测客户端的 1–2 个 warm-up 请求遇到过（客户端记为错误），
  关掉图片时也出现过，不加 parser 参数时没有出现过；这来自 SGLang 的 reasoning parser 和 detokenizer。
- **一次原因不明的 prefill 重启**：一次 300 秒的吞吐测试里，prefill 首 token 采样遇到含 NaN/inf 的 logits，scheduler
  重启（约 3 分钟），期间在途和新到的 5,079 个请求返回 HTTP 502。之后打开图片的 58,067 个请求里没有再出现（包括 2 小时
  29,637 个请求的浸泡和那次运行的针对性重放；在第 0 层上重放也没有复现）。出错的那一步是文本请求的首 token 采样，补丁
  没有改它；原因未查明。客户端遇到 502 应重试。
- 第 0 层的 prefill 自动重启照常生效；重启也会重做带图 warm-up。
- 经 balancer 访问 `/v1/messages`、`/v1/responses` 仍返回 404。

## 代码说明

- 公开版本只去掉了注释和 docstring（以及 `perf_seeds.json` 的 `note` 字段）里的内部路径和编号，并把一个测试工具
  （`vlcommon.py`）的默认路径改为中性值（当前目录），产品代码与测过的版本行为等价：每个 Python 文件去掉 docstring 后的
  语法树与测试时的文件相同（`vlcommon.py` 只差那个默认值），每个文件行数相同，shell 脚本只有注释不同。`launch.py`
  里有两条启动报错信息仍引用设计笔记的章节号（`DESIGN 4.1`、`DESIGN 4.5`），这些文档不在本仓库里。
- ViT 的残差流用 fp32（attention 和 MLP 的输出按 fp32 相加；写进编码缓存的图片 embedding 是 bf16）。官方参考实现的
  残差是 bf16。用 fp32 时 ViT 输出比参考自己的 bf16 路径更接近 fp32 计算（12 种尺寸上误差是参考的 0.44–0.76 倍）；
  用 bf16 时有一种尺寸（1024×768）超出了我们定的上限（1.22，上限 1.2）。
- 加 `--enable-multimodal` 时 SGLang 会给 tokenizer 设置 `TOKENIZERS_PARALLELISM=false`，DeepSeek-V4.1 的聊天编码器
  因此单线程编码长 prompt（505k token 时 0.585 秒，原来 0.083 秒，两台节点都受影响）。补丁在 tokenizer 创建之后把这个
  变量恢复成原来的值，这一点与上游 SGLang 不同。HF tokenizers 在 fork 出的进程里会自己关掉并行；压力测试和 2 小时
  浸泡没有发现问题。
- 补丁 0004 的辅助脚本里带有我们测试环境的路径（节点上的结果目录），启动检查用不到它们。
