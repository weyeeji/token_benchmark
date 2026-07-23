# Token Factory Benchmark

面向 Dynamo 入口的集群容量与服务质量压测套件。压测机在集群外发起请求；后端 PD / 引擎配置对脚本透明，仅通过实验标签记录。

设计决策记录（非日常使用）：[`docs/2026-07-24-token-factory-benchmark-design.md`](docs/2026-07-24-token-factory-benchmark-design.md)。

## 设计理念

采用「合成定界 → 真实 trace 验收」两段法：

1. 用可控的合成负载扫并发与序列长度，得到 SLA（默认 TTFT / TPOT）下的容量边界。  
2. 用公开生产 trace 按时间戳回放，并在合成定界附近做速率缩放，验证突发与真实分布是否外推得住。

定界时优先看 **goodput**（满足 SLA 的请求速率）和 `summary.md` 的 `PASS/FAIL`，不要只看裸 RPS。阈值在 `config.env` 里改（见下）。合成阶段默认用 concurrency 摸上限，不做 poisson/gamma（突发交给 `03`）。

## 脚本做什么

| 脚本 | 一句话 | 测什么 / 看什么 |
|------|--------|----------------|
| `00_smoke.sh` | 通路冒烟：入口、模型名、流式、鉴权是否可用 | 发极少合成请求（默认 ISL/OSL 很小、1 并发 1 请求）。看能否跑通、有无鉴权/超时错误；不用于定界。 |
| `01_capacity.sh` | 普通对话容量扫参，找 SLA 内并发与 goodput 上限 | 对 `ISL×OSL×concurrency` 网格各跑约 `2×concurrency` 条单轮合成请求（streaming），汇总 TTFT/TPOT/**goodput**/吞吐与 SLA，出图并尽量给 `03` 的 speedup 建议。看各长度组合下 **goodput 仍高且 SLA PASS** 的最大并发（C_max）；档间默认冷却 10s。 |
| `02_agentic.sh` | 多轮 + 前缀复用画像，重点看 KV 命中 | 在接近 `01` C_max 的少量并发上，扫 `REUSE_LIST`，构造长前缀（默认 ~32k）+ 多轮会话。看 `cached_tokens` / kv hit%、首轮 vs 后续轮，以及相对 `01` 是否掉得多（亲和/前缀 cache）；字段缺失会标 `client_kv: unavailable`。 |
| `03_trace.sh` | 真实 trace 缩放回放，验收合成结论能否外推 | 本地优先加载 Mooncake（对话）与 Bailian qwen_coder（agentic），按时间戳 + `SPEEDUP_LIST` 回放，默认约 `REPLAY_DURATION_S=600` 墙钟。看 1.0× / 加压后延迟与 goodput 是否仍接近 `01` 定界；突发与真实长度分布是否打穿。 |

## 快速开始

```bash
# 0. 安装 AIPerf（仓库根目录）
python3 -m venv .venv && source .venv/bin/activate && pip install aiperf

# 1. 编辑公共配置（API_KEY 可选，空则不传鉴权头）
cp config.env.example config.env
# 填入 DYNAMO_URL / MODEL / API_KEY（可选）/ 实验标签等

# 2. 建议顺序
./00_smoke.sh
./01_capacity.sh          # 记下各 ISL×OSL 的 C_max
# 把 01 建议的并发写入 02 顶部 CONCURRENCY_LIST（或用环境变量覆盖）后：
./02_agentic.sh
./03_trace.sh             # 本地 traces/ 优先；缺失则下载

# 3. 看结果（每次运行结束终端会打印 [done] results: <路径>）
# 优先打开该目录下的 summary.md —— SLA/goodput 对比表 + 嵌入的可视化图
#   例: outputs/01_capacity/20260724_120000/summary.md
# 同目录还有: metrics.csv, image/, logs/console.log, raw/
ls -lt outputs/01_capacity/*/summary.md | head
```

脚本顶部参数均可用同名环境变量临时覆盖（不必改文件），例如：`ISL_LIST=1024 CONCURRENCY_LIST=1 ./01_capacity.sh`。

结果目录：`outputs/<脚本名>/<YYYYMMDD_HHMMSS>/`。其中 **`summary.md` 是给人读的主报告**（SLA PASS/FAIL、goodput、分面对比）；另有 `metrics.csv` / `summary.json`、`image/`、`logs/console.log`、`raw/`。

## 公共配置 `config.env`

从 `config.env.example` 复制后按需修改。各字段含义如下。

| 变量 | 含义 |
|------|------|
| `XPYD_LABEL` | 实验标签：当前 xPyD 拓扑（如 `1P3D`），只写入结果，不改集群 |
| `ENGINE_LABEL` | 实验标签：引擎名（如 `vllm`），仅作记录 |
| `CLUSTER_NOTE` | 实验标签：硬件/备注（如 Prefill/Decode 卡型） |
| `DYNAMO_URL` | 推理入口 Base URL（OpenAI 兼容，可含 `/api/v1`） |
| `MODEL` | 请求里的模型名 |
| `API_KEY` | 可选鉴权；**空则不传** `--api-key` |
| `ENDPOINT_TYPE` | AIPerf 端点类型，本套件默认 `chat` |
| `TTFT_P99_MS` | TTFT p99 上限（ms，默认 500）。同时用作 AIPerf `--goodput` 的 TTFT SLO，以及 `summary.md` 里 SLA `PASS/FAIL` |
| `TPOT_P99_MS` | TPOT（ITL）p99 上限（ms，默认 50）。同上，对应 goodput 的 TPOT SLO |
| `RESULTS_ROOT` | 结果根目录（默认 `./outputs`） |
| `TRACES_DIR` | 真实 trace 目录（默认 `./traces`） |
| `REQUEST_TIMEOUT_S` | 单请求超时（秒） |
| `TOKENIZER` | 客户端分词器（默认 `builtin`；也可填 HF id / 本地路径） |
| `USE_LEGACY_MAX_TOKENS` | `1` 时请求用 `max_tokens`（兼容部分旧入口）；`0` 用 `max_completion_tokens` |
| `USE_SERVER_TOKEN_COUNT` | `1` 时指标用服务端 usage 计数，少做客户端 tokenize |
| `RANDOM_SEED` | 合成数据随机种子，便于复现 |
| `UI_TYPE` | AIPerf UI：`none` / `simple` / `dashboard`（脚本默认倾向 `none`） |

**SLA / goodput：** 只改 `TTFT_P99_MS`、`TPOT_P99_MS` 即可；脚本会据此传 `--goodput`，并在 `summary.md` 按同阈值判定。定界时看各档 **goodput 仍高且 SLA PASS** 的最大并发（C_max），不要只盯 RPS。

各脚本顶部另有本实验参数（`ISL_LIST` 等），均带注释，也可用同名环境变量临时覆盖。

## 默认参数与理由

### `01_capacity`：普通对话

| 维度 | 默认 | 理由 |
|------|------|------|
| ISL | `1024` / `8192` | 短：约 ChatGPT 级 system（~1k）+ 短问；长：长输入/多轮历史量级 |
| OSL | `256` / `1024` | 短答常见数百 token 内；长答对齐近年 completion 偏长（公开均值约数百、长答可到千级） |
| 并发 | `1 16 32 64 128 256 512` | 中间档加密便于抓 SLA 拐点 |
| 停档 | 请求数 ≈ `2 × concurrency` | 保证每档有足够完成样本；不用固定 60s 窗（高并发长输出时样本更稳） |
| 档间冷却 | `SLEEP_BETWEEN_S=10` | 减轻上一档队列/KV 对下一档的干扰 |

需要更细网格时，直接改脚本顶部列表即可。

### `02_agentic`：多轮与前缀

| 维度 | 默认 | 理由 |
|------|------|------|
| `PREFIX_TOKENS` | `32768` | 接近 Claude Code 冷启动常见开销（约 27k–33k，含 system + tools） |
| `APPEND_TOKENS` | `768` | 稳态每轮新增多为数百～1k 量级 |
| `REUSE_LIST` | `0 0.5 0.9` | 主扫前缀复用率 |
| 并发 | 使用 `01` 得到的 C_max 附近少量点 | 不重扫全并发网格 |

**本脚本重点指标**：响应里的 `usage.prompt_tokens_details.cached_tokens`（或等价字段）及 `kv_hit_ratio = cached_tokens / prompt_tokens`。终端与报告会突出展示；若入口不返回该字段，结果中标注 `client_kv: unavailable`。

### `03_trace`：真实回放

| 维度 | 默认 | 说明 |
|------|------|------|
| 对话 trace | Mooncake FAST25 arxiv-trace | `mooncake_trace` |
| Agentic trace | Bailian `qwen_coder_blksz_16` | `bailian_trace`（coding agent 负载） |
| `SPEEDUP_LIST` | `0.5 1.0 1.2` | 到达速率缩放，可改；可参考 `01` 输出建议 |
| `REPLAY_DURATION_S` | `600` | 默认约 **10 分钟**墙钟；可改 |
| `MAX_REQUESTS` | `0`（默认不按条数截断，优先时长） | 需要时可设正整数 |

## 数据集说明

| 用途 | 路径 | 格式 |
|------|------|------|
| 对话 | `traces/chat/mooncake_trace.jsonl` | Mooncake JSONL |
| Agentic | `traces/agentic/qwen_coder_blksz_16.jsonl` | Bailian JSONL |

来源见 AIPerf 官方教程（Mooncake FAST25 arxiv-trace；Bailian `qwen_coder`）。本地优先；缺失时由 `03_trace.sh` / `lib/fetch_trace.sh` 下载。完整 JSONL 默认不入库（见根目录 `.gitignore`）；画像 JSON 与负载图可提交。

### Mooncake FAST25 arxiv-trace（对话）

| 项 | 值 |
|----|-----|
| 请求数 | 23608 |
| 墙钟跨度 | ≈ 3600 s（约 1 h） |
| 平均到达率 | ≈ 6.56 req/s |
| 峰值（按 1 分钟桶） | ≈ 7.63 req/s |
| ISL mean / p50 / p95 | 8590 / 6345 / 26079 |
| OSL mean / p50 / p95 | 182 / 30 / 600 |
| 理论 cache hit rate（analyze-trace） | ≈ 0.630 |
| 前缀复用比 prefix_reuse_ratio | ≈ 0.649 |

负载曲线（按分钟桶的到达率）：

![Mooncake arrival rate](traces/analysis/image/mooncake_arrival_rate.png)

更细字段见 `traces/analysis/mooncake_analysis.json`（`aiperf analyze-trace`）与 `traces/analysis/extended_stats.json`（p95 / 到达率序列）。

### Bailian `qwen_coder_blksz_16`（Agentic / Coding）

| 项 | 值 |
|----|-----|
| 请求数 | 43011 |
| 墙钟跨度 | ≈ 7199 s（约 2 h） |
| 平均到达率 | ≈ 5.98 req/s |
| 峰值（按 1 分钟桶） | ≈ 7.68 req/s |
| ISL mean / p50 / p95 | 5748 / 4540 / 13407 |
| OSL mean / p50 / p95 | 808 / 469 / 2699 |
| 理论 cache hit rate（analyze-trace） | ≈ 0.524 |
| 前缀复用比 prefix_reuse_ratio | ≈ 0.795 |

负载曲线：

![qwen_coder arrival rate](traces/analysis/image/qwen_coder_arrival_rate.png)

更细字段见 `traces/analysis/qwen_coder_analysis.json` 与 `extended_stats.json`。

> 说明：`analyze-trace` 的 hit rate / context 统计依赖 trace 内 `hash_ids` 与 block size 假设，用于理解复用画像；线上真实 `cached_tokens` 以 `02` / `03` 响应侧字段为准。

## 可视化

脚本跑完自动出图到当次 `image/`，并**嵌入同目录 `summary.md`**（出图后会 refresh 一次）：

| 脚本 | 图文件 | 内容 |
|------|--------|------|
| `01_capacity` | `image/capacity_isl*_osl*.png` | TTFT p99 / TPOT p99 / RPS vs 并发（按 ISL×OSL） |
| `02_agentic` | `image/agentic_kv.png` | KV hit% / cached_tokens / TTFT vs 复用率×并发 |
| `03_trace` | `image/trace_*.png` | TTFT / TPOT / RPS vs speedup |

另有：`traces/analysis/image/*_arrival_rate.png`（trace 到达率画像）；可选对 `raw/<档>/` 再跑 `aiperf plot`（需 Chrome/Chromium）。本套件默认 `--no-auto-plot`。

---

## 附录 A：NVIDIA AIPerf 简介

AIPerf 是 NVIDIA（ai-dynamo）开源的**客户端**生成式 AI 压测工具，对 OpenAI 兼容推理服务发负载，统计 TTFT、ITL/TPOT、吞吐、goodput 等，并导出 JSON/CSV。本套件通过 AIPerf 打 Dynamo 入口。

安装示例：

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install aiperf
```

常用子命令：`aiperf profile`（压测）、`aiperf analyze-trace`（trace 画像）、`aiperf plot`（绘图）。

### 合成数据是什么

| 类型 | 内容 |
|------|------|
| 文本 | 从预分词 **Shakespeare** 语料按目标 token 长度切片拼接；可读英文碎片，**无任务语义**，可用 `--random-seed` 复现 |
| 前缀复用 | `--prefix-prompt-*` 或 trace 的 `hash_ids`，构造共享 KV 前缀 |
| 多轮 | `--conversation-num` / `--session-turns-*`；可将真实回复拼进下一轮，或用预置 messages 保证长度可控 |
| 图像 / 音频 / 视频 | noise 或程序生成（本套件默认不用） |

因此本套件测的是**长度、并发、前缀、会话结构**下的服务能力，不是模型答题质量。

### 本套件会用到的主要 AIPerf 参数

| 参数 | 用途 |
|------|------|
| `--url` / `--model` / `--endpoint-type chat` / `--streaming` | 入口与流式（测 TTFT/TPOT） |
| `--goodput 'time_to_first_token:… inter_token_latency:…'` | 按 SLA 统计 goodput（本套件默认开启） |
| `--concurrency` | 并发会话/请求上限 |
| `--request-count` | 按完成请求数停档（`01` 主用） |
| `--synthetic-input-tokens-mean` / `--output-tokens-mean` | 合成 ISL/OSL |
| `--extra-inputs ignore_eos:true` / `min_tokens:...` | 尽量稳住输出长度（服务端需支持） |
| `--prefix-prompt-length` / pool 相关 | `02` 前缀复用 |
| `--conversation-num` / `--session-turns-mean` / turn delay | `02` 多轮 |
| `--input-file` / `--custom-dataset-type` | `mooncake_trace` / `bailian_trace` |
| `--fixed-schedule` / synthesis speedup 等 | `03` 时间戳回放与缩放 |
| `--benchmark-duration` | `03` 控制回放墙钟时长（默认 600s） |
| `--tokenizer` | 本地或 HF tokenizer（按模型配置） |
| `--random-seed` | 合成可复现 |
| `--profile-export-file` / 导出目录 | 结果落盘供汇总与出图 |

更完整的官方说明见 [AIPerf 文档](https://docs.nvidia.com/aiperf/llms.txt) 与 [ai-dynamo/aiperf](https://github.com/ai-dynamo/aiperf)。
