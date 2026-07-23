# Token Factory Benchmark 设计文档

| 字段 | 内容 |
|------|------|
| 日期 | 2026-07-24 |
| 状态 | Implemented（操作说明以根目录 README 为准） |
| 目标集群 | 6×8 RTX Pro 6000D（Prefill）+ 6×8 H20（Decode），Dynamo 管理，PD 分离 |
| 模型 | GLM5.2-NVFP4（入口 OpenAI 兼容） |
| 压测位置 | 集群外节点打 Dynamo 流量入口 |
| 客户端 | NVIDIA AIPerf |

---

## 1. 背景与目标

建设 Token 工厂容量与服务质量 Benchmark，要求：

1. **全面**：覆盖通路、单轮容量上限、Agentic（多轮+前缀）、真实 trace 验收  
2. **简单**：每种测试一个脚本；公共参数独立文件；实验参数置顶且带注释  
3. **可调优**：结果能指导 xPyD / 负载边界；合成定界 → 真实 trace 缩放验收  
4. **不重叠**：每个脚本只回答一个主问题  

### 1.1 业务约束（已对齐）

| 项 | 选择 |
|----|------|
| 场景 | 在线交互优先；Agentic 以 Coding / Tool-calling 画像为主（一个 `02_agentic` 脚本） |
| SLA（可配置） | TTFT p99 &lt; 500ms；TPOT p99 &lt; 50ms |
| PD 基线 | Prefill = Pro6000D；Decode = H20；xPyD 可调，脚本只打标签不改拓扑 |
| 引擎 | 不对比引擎；统一打 Dynamo；引擎名仅作结果标签 |
| 流量 | 合成摸上限 + 真实 trace 单独验收 |
| 指标范围 | **仅请求/响应可得字段**（不含 GPU/DCGM/集群 Prometheus） |
| 合成到达过程 | 默认不做 poisson/gamma（突发交给真实 trace） |
| `01` 停档方式 | **按请求数**：每档 ≈ `REQUEST_COUNT_FACTOR × concurrency`，默认 factor=**2**（不用固定 60s 时长窗） |

---

## 2. 设计理念

### 2.1 两段法

```text
合成容量扫参（可复现、找 SLA 边界）
    → 产出 C_max / 可持续 RPS / goodput（分 ISL×OSL）
真实 Trace 缩放回放
    → 落在合成定界附近验证突发与真实分布
```

### 2.2 正交脚本（一脚本一问题）

| 脚本 | 只回答 |
|------|--------|
| `00_smoke` | 通路是否通 |
| `01_capacity` | 普通对话负载下，SLA 内并发/吞吐上限 |
| `02_agentic` | 多轮 + 前缀复用下的容量与 **KV cache 命中（cached_tokens）** |
| `03_trace` | 真实到达/分布下，合成结论是否外推得住 |

`01` 的并发列表已从 C=1 起扫，不再单独设 baseline 脚本。

### 2.3 默认参数理念（写入 README）

**普通对话 ISL（两档）** — 参考 ChatGPT 量级系统提示（约 0.9k–1.3k）+ 短/长用户输入：

| 档 | 默认 ISL | 理念 |
|----|----------|------|
| 短 | **1024** | ~1k system + 短问 |
| 长 | **8192** | system + 长输入 / 多轮历史量级 |

**普通对话 OSL（两档）** — 参考 OpenRouter 等公开负载：completion 均值约从 ~150 增至 ~400；短答常见数十～数百，长答可达千级：

| 档 | 默认 OSL | 理念 |
|----|----------|------|
| 短输出 | **256** | 简洁问答 |
| 长输出 | **1024** | 较完整说明 / 偏长回复（非重 reasoning） |

`01` 对 `ISL_LIST × OSL_LIST × CONCURRENCY_LIST` 扫参（默认 2×2×7=28 档）。

**并发列表** — `1 16 32 64 128 256 512`；无早停；全部参数化。

**档间冷却** — `SLEEP_BETWEEN_S=10`（可改）。

**每档请求数** — `REQUEST_COUNT_FACTOR=2` → 约 `2 × concurrency` 条完成请求。

**Agentic PREFIX=32768** — 对齐 Claude Code 冷启动常见开销（约 27k–33k）；脚本注释说明；加深会话自行改参数。

**真实 Trace**

| 类型 | 默认文件 | 类型参数 |
|------|----------|----------|
| 对话 | `traces/chat/mooncake_trace.jsonl` | `mooncake_trace` |
| Agentic | `traces/agentic/qwen_coder_blksz_16.jsonl` | `bailian_trace` |

本地优先；缺失再下载（优先镜像）。Trace 画像统计见 README「数据集说明」（分析完成后补全）。

---

## 3. 仓库结构

```text
AIPerf/
  README.md                          # 使用说明（正式文档）
  .gitignore
  config.env                         # 本地配置（gitignore）
  00_smoke.sh … 03_trace.sh
  lib/
  traces/
    chat/mooncake_trace.jsonl        # 大文件 gitignore，可脚本拉取
    agentic/qwen_coder_blksz_16.jsonl
    analysis/                        # analyze-trace 输出（可提交小 JSON）
  outputs/<script>/<timestamp>/
  docs/                              # 设计决策记录
```

### 3.1 输出目录

```text
outputs/<script_id>/<timestamp>/
  summary.json
  summary.md
  metrics.csv
  raw/
  image/
```

终端：每档短表；结束打印路径；`01` 尽量打印 trace 缩放建议。

---

## 4. 公共配置 `config.env`

**实验标签置顶。**

```bash
# ===== 实验标签（结果用，不改集群）=====
XPYD_LABEL="1P3D"
ENGINE_LABEL="vllm"
CLUSTER_NOTE="P=Pro6000D D=H20"

# ===== 入口 =====
DYNAMO_URL="http://<gateway>:8000"
MODEL="glm-5.2-nvfp4"
API_KEY=""
ENDPOINT_TYPE="chat"

# ===== SLA =====
TTFT_P99_MS=500
TPOT_P99_MS=50

# ===== 路径与超时 =====
RESULTS_ROOT="./outputs"
TRACES_DIR="./traces"
REQUEST_TIMEOUT_S=600
```

---

## 5. 脚本规格

### 5.1 `00_smoke.sh`

- 目的：通路验证  
- 默认：`ISL=128`，`OSL=32`，单请求  
- 耗时：&lt; 1 min  

### 5.2 `01_capacity.sh`

- 目的：普通对话容量曲线 + 为 `03` 提供缩放参考  
- **停档方式：请求数**（非固定 60s）

| 参数 | 默认值 |
|------|--------|
| `ISL_LIST` | `1024 8192` |
| `OSL_LIST` | `256 1024` |
| `CONCURRENCY_LIST` | `1 16 32 64 128 256 512` |
| `REQUEST_COUNT_FACTOR` | `2` |
| `EARLY_STOP` | `0` |
| `WARMUP_REQUESTS` | `16`（可改） |
| `SLEEP_BETWEEN_S` | `10` |
| `ARRIVAL_MODE` | `concurrency` |

实现：每个 `(ISL, OSL, concurrency)` 发约 `2×concurrency` 请求；streaming；尽量 `ignore_eos`/`min_tokens`；出图；缩放建议。

### 5.3 `02_agentic.sh`

- 目的：多轮 + 前缀复用；**重点采集并展示 `cached_tokens` / 命中率**  
- 默认：

| 参数 | 默认值 |
|------|--------|
| `PREFIX_TOKENS` | `32768` |
| `APPEND_TOKENS` | `768` |
| `OSL` | `256` |
| `TURNS` | `8` |
| `MODE` | `warm_prefix` |
| `TURN_DELAY_S` | `0` |
| `REUSE_LIST` | `0 0.5 0.9` |
| `CONCURRENCY_LIST` | 填入 `01` 的 C_max 附近 3 点 |
| `SLEEP_BETWEEN_S` | `10` |

实现要求：

- 汇总与出图以 **`cached_tokens`、`kv_hit_ratio`** 为一等指标（与 TTFT/TPOT/goodput 并列）  
- 终端与 `summary.md` 突出首轮 vs 后续轮命中差异  
- 字段缺失则明确标注 `client_kv: unavailable`，不静默忽略  

### 5.4 `03_trace.sh`

- 目的：Mooncake（对话）+ Bailian `qwen_coder`（agentic）验收  
- **缩放与时长均可配**

| 参数 | 默认值 |
|------|--------|
| `CHAT_TRACE` / `CHAT_TYPE` | `.../mooncake_trace.jsonl` / `mooncake_trace` |
| `AGENTIC_TRACE` / `AGENTIC_TYPE` | `.../qwen_coder_blksz_16.jsonl` / `bailian_trace` |
| `SPEEDUP_LIST` | `0.5 1.0 1.2`（可改；可先用 `01` 建议） |
| `REPLAY_DURATION_S` | **`600`**（默认约 10 分钟墙钟；到点停止发新请求，可改） |
| `MAX_REQUESTS` | `0` 表示不按条数截断优先用时长；若需可设正整数 |
| `FIXED_SCHEDULE` | `1` |
| `SLEEP_BETWEEN_S` | `10` |

下载：本地优先 → 镜像 → 官方源。

---

## 6. 指标与可视化

### 6.1 必采

TTFT/TPOT 分位、E2E、RPS、TPS、goodput、error rate、ISL/OSL。

### 6.2 响应 usage（`02` 重点）

`prompt_tokens` / `completion_tokens` / `cached_tokens` → `kv_hit_ratio`。

### 6.3 不采

GPU / HBM / DCGM / 集群 Prometheus。

### 6.4 出图

`01`：延迟/吞吐/goodput vs 并发（按 ISL×OSL 分面）。  
`02`：**kv_hit_ratio**、cached_tokens、TTFT/TPOT vs 复用率或并发。  
`03`：同上 vs speedup。

---

## 7. Trace 缩放建议（`01` → `03`）

启发式打印建议 `SPEEDUP`；不自动改 `03`。无法计算则跳过。

---

## 8. 调优简表

| 现象 | 优先怀疑 |
|------|----------|
| 短 ISL 即破 TTFT | 入口排队 / Prefill |
| 仅长 ISL 破 TTFT | Prefill 不足或 xPyD 偏 D |
| TTFT 好、TPOT 破 | Decode 不足 |
| `02` 命中率低、相对 `01` 掉得多 | 会话亲和 / 前缀 cache |
| 合成 OK、trace 炸 | 突发或长度分布 |

---

## 9. README 要求

正式根目录 `README.md`：

1. 设计理念与脚本说明（语气中性；不写过程性删改叙述）  
2. 默认值理由（ISL/OSL 两档、并发、factor=2、冷却 10s、PREFIX 32k、trace 选型）  
3. 参数说明（`config.env` + 各脚本顶部）  
4. 输出目录与读结果方式  
5. 调优简表  
6. **文末附录**：AIPerf 简介、合成数据内容、本套件常用 AIPerf 参数  
7. **数据集说明**：两条 trace 的详细统计与负载图（**分析完成后写入**；实现前可留「待补」）  

---

## 10. 非目标

自动改拓扑；专用引擎对比矩阵；准确率评测；多模态；集群硬件遥测。

---

## 11. 验收标准

- [ ] 四脚本 + config + README  
- [ ] `01`：ISL∈{1024,8192}，OSL∈{256,1024}，factor=2，冷却可配  
- [ ] `02`：重点展示 cached_tokens / 命中率  
- [ ] `03`：`SPEEDUP_LIST` 与 `REPLAY_DURATION_S`（默认 600）可配  
- [ ] 仅请求侧指标  

---

**请 review。确认后进入实现；trace 详细画像待下载完整后用 `aiperf analyze-trace` 补进 README。**
