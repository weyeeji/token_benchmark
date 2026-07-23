# Token Factory Benchmark

面向 Dynamo 入口的集群容量与服务质量压测套件。压测机在集群外发起请求；后端 PD / 引擎配置对脚本透明，仅通过实验标签记录。

设计决策记录（非日常使用）：[`docs/2026-07-24-token-factory-benchmark-design.md`](docs/2026-07-24-token-factory-benchmark-design.md)。

## 设计理念

采用「合成定界 → 真实 trace 验收」两段法：

1. 用可控的合成负载扫并发与序列长度，得到 SLA（默认 TTFT p99 &lt; 500ms、TPOT p99 &lt; 50ms）下的容量边界。  
2. 用公开生产 trace 按时间戳回放，并在合成定界附近做速率缩放，验证突发与真实分布是否外推得住。

**定界时优先看 goodput，而不是裸 RPS。** goodput（DistServe 口径）= 单位时间内**同时满足**配置 SLA 的请求速率；本套件默认 SLO 为 TTFT / TPOT（`config.env` 里的 `TTFT_P99_MS` / `TPOT_P99_MS`），运行时传给 AIPerf `--goodput`。裸吞吐可能在延迟已炸时仍继续涨，goodput 才会在 SLA 边界附近拐头——读 `01` / `03` 时以 goodput 与 `summary.md` 里的 `SLA PASS/FAIL` 为准。

四个脚本各回答一个问题，避免重复扫同一维度：

| 脚本 | 问题 |
|------|------|
| `00_smoke.sh` | 入口与鉴权是否可用 |
| `01_capacity.sh` | 普通对话下 SLA 内并发 / **goodput** 上限 |
| `02_agentic.sh` | 多轮 + 前缀复用下的表现，**重点看 KV cache 命中（cached_tokens）** |
| `03_trace.sh` | 真实 trace 下结论是否站得住 |

合成阶段默认用 concurrency 摸上限，不做 poisson/gamma 到达过程（突发交给 `03`）。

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
# 优先打开该目录下的 summary.md —— SLA 对比表 / goodput / 建议 C_max
#   例: outputs/01_capacity/20260724_120000/summary.md
# 同目录还有: metrics.csv, image/, logs/console.log, raw/
ls -lt outputs/01_capacity/*/summary.md | head
```

脚本顶部参数均可用同名环境变量临时覆盖（不必改文件），例如：`ISL_LIST=1024 CONCURRENCY_LIST=1 ./01_capacity.sh`。

结果目录：`outputs/<脚本名>/<YYYYMMDD_HHMMSS>/`。其中 **`summary.md` 是给人读的主报告**（SLA PASS/FAIL、goodput、分面对比）；另有 `metrics.csv` / `summary.json`、`image/`、`logs/console.log`、`raw/`。

## 指标：SLA 与 goodput

| 项 | 说明 |
|----|------|
| SLA 阈值 | `TTFT_P99_MS`（默认 500）、`TPOT_P99_MS`（默认 50），写在 `config.env` |
| AIPerf 采集 | 每次 `profile` 带 `--goodput 'time_to_first_token:<TTFT> inter_token_latency:<TPOT>'` |
| 套件判定 | `lib/summarize.py` 用同阈值标每档 `sla_pass`；终端与 `summary.md` 打印 `PASS`/`FAIL` |
| 怎么用 | 找 `01` 各 ISL×OSL 下 **goodput 仍高且 SLA 仍 PASS** 的最大并发，当作 C_max；不要只看 RPS/TPS 峰值 |

改 SLA 只需改 `config.env` 两行，无需改脚本逻辑。

## 可视化

脚本跑完会自动出图（`lib/plot_metrics.py` → 当次结果目录的 `image/`），无需另开命令：

| 脚本 | 图放哪 | 画什么 |
|------|--------|--------|
| `01_capacity` | `outputs/01_capacity/<ts>/image/capacity_isl*_osl*.png` | 按 ISL×OSL 分面：TTFT p99 / TPOT p99 / RPS **vs 并发** |
| `02_agentic` | `outputs/02_agentic/<ts>/image/agentic_kv.png` | KV hit% / `cached_tokens` / TTFT **vs 复用率×并发** |
| `03_trace` | `outputs/03_trace/<ts>/image/trace_*.png` | TTFT / TPOT / RPS **vs speedup**（按 chat / agentic） |

读图时：`01` 看延迟拐点与吞吐是否同向；结合 `summary.md` 的 SLA 列判断 goodput 是否已掉。`02` 首看命中率是否随 `REUSE_LIST` 上升。`03` 看放大到达率后延迟是否相对合成定界恶化。

另有两类图：

- **Trace 画像**（一次性）：`traces/analysis/image/*_arrival_rate.png`，到达率随时间（见下文「数据集说明」）。  
- **AIPerf 官方图**（可选深挖）：对某次 `raw/<档>/` 可再跑 `aiperf plot --paths <该目录> --output <outdir>`（需本机 Chrome/Chromium 供 PNG 导出）。本套件默认 `--no-auto-plot`，避免依赖浏览器；汇总曲线以套件 `image/` 为准。

## 公共配置 `config.env`

**实验标签放在最前**（写入结果，不修改集群）：

- `XPYD_LABEL` / `ENGINE_LABEL` / `CLUSTER_NOTE`  
- `DYNAMO_URL` / `MODEL` / `API_KEY` / `ENDPOINT_TYPE`  
- `TTFT_P99_MS` / `TPOT_P99_MS`（可改；同时驱动 **goodput SLO** 与套件 SLA 判定）  
- `RESULTS_ROOT` / `TRACES_DIR` / `REQUEST_TIMEOUT_S`  

各脚本顶部另有本实验参数，均带注释；逻辑内不硬编码魔法数。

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

## 脚本说明

### `00_smoke.sh`

最小请求验证 URL、模型名、流式与鉴权。

### `01_capacity.sh`

对每个 `(ISL, OSL, concurrency)`：warmup 后发送约 `2×concurrency` 条合成单轮请求，汇总 TTFT/TPOT/**goodput**/吞吐与 SLA，自动出图，并尽量给出 `03` 的 speedup 建议。档与档之间默认冷却 10s。定界时以 **goodput + SLA PASS** 为准。

### `02_agentic.sh`

在接近容量上限的并发下，扫前缀复用率（及多轮结构），**优先解读 cached_tokens / 命中率**，并对比首轮与后续轮。

### `03_trace.sh`

检测 `traces/` 本地文件；缺失则下载（优先镜像）。对 chat / agentic 两条 trace 按 `SPEEDUP_LIST` 与 `REPLAY_DURATION_S` 回放。

## 调优解读（简表）

| 现象 | 优先怀疑 |
|------|----------|
| 短 ISL 即破 TTFT | 入口排队 / Prefill |
| 仅长 ISL 破 TTFT | Prefill 不足或 xPyD 偏 Decode |
| TTFT 好、TPOT 破 | Decode 侧不足 |
| `02` 命中率低且相对 `01` 掉得多 | 会话亲和 / 前缀 cache 未生效 |
| 合成达标、trace 1.0× 不达标 | 突发或真实长度分布差异 |

变更 xPyD 后更新 `XPYD_LABEL`，优先重跑 `01`（必要时 `02`）。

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
