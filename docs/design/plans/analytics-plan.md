# 数据统计模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12.3、§九-7 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：三大统计视图——用量统计、费用分析、效果评估。纯聚合读侧模块：**不新增业务表**，数据口径固定为 conversation 计划书三表 + `model_call_log`（model 计划书 M5）+ `agent` 表。V3 再落 `usage_stat` 日粒度物化表。

**涉及页面/路由**：`/analytics`（用量）、`/analytics/costs`（费用）、`/analytics/evaluation`（评估）。

**依赖**：conversation 计划书（对话/轨迹表）、model 计划书（`model_call_log` 与价格）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| S1 用量统计 | 区间内调用量/token 趋势、按 Agent 维度排行 | `analytics:view` |
| S2 费用分析 | 区间费用总额/按模型拆分/按 Agent 拆分 | `analytics:view` |
| S3 效果评估 | 成功率、平均响应时延、满意度分布、差评会话 Top | `analytics:view` |
| S4 统计导出 | 当前查询结果 CSV 导出 | `analytics:view`（复用，未单设 export 码——PRD §12.3 `analytics` 仅 `analytics:view`） |

## 2. 详细设计

### S1 用量统计

- 接口：`GET /api/v1/analytics/usage`，query：`start, end（默认近7天，上限31天）, agent_id?`
- 响应：

  ```json
  {
    "overview": { "call_count": 1234, "total_tokens": 560000, "total_turns": 980 },
    "daily": [ { "date": "2026-12-08", "call_count": 120, "tokens": 45000 } ],
    "by_agent": [ { "agent_id": 1, "agent_name": "客服助手", "call_count": 600, "share": 0.48 } ]
  }
  ```
- 规则：
  - R1-1 数据源：`conversation`（轮次/token/费用）按 `started_at` 区间；无数据的日期补 0 行（前端图表连续）；
  - R1-2 `share` = 该 Agent 调用量 / 总调用量（保留 4 位小数）；
  - R1-3 区间 > 31 天 → `code=80001`。

### S2 费用分析

- 接口：`GET /api/v1/analytics/costs`，query：`start, end, model_id?`
- 响应：

  ```json
  {
    "total_cost": 12.34,
    "daily": [ { "date": "2026-12-08", "cost": 1.2 } ],
    "by_model": [ { "model_id": 3, "model_name": "qwen-max", "input_tokens": 300000, "output_tokens": 120000, "cost": 8.1 } ]
  }
  ```
- 规则：
  - R2-1 口径统一（conversation 计划书 R1-3）：`cost` 为**写入时按当时模型价格落库**的值，统计读侧直接求和，不回溯重算；
  - R2-2 单位元，展示保留 2 位、计算保留 4 位；
  - R2-3 无 `model_call_log` 记录的历史行成本为 0，不估算。

### S3 效果评估

- 接口：`GET /api/v1/analytics/evaluation`，query：`start, end, agent_id?`
- 响应：

  ```json
  {
    "overview": { "success_rate": 0.97, "avg_first_token_ms": 812, "avg_total_ms": 3200, "satisfaction_avg": 4.2, "sample_size": 156 },
    "satisfaction_dist": [ { "score": 5, "count": 120 }, ... ],
    "low_quality_conversations": [ ConversationRead(satisfaction<=2, 最多10条) ]
  }
  ```
- 规则：
  - R3-1 `success_rate` 口径：对话轮次中 trace 未出现 `llm_call` 失败步骤的比例（轨迹失败以 step.detail.status 判定）；
  - R3-2 `satisfaction_dist` 固定返回 1-5 五行（count 可为 0）；未标注会话不计入 `satisfaction_avg` 分母（`sample_size` 明示口径）；
  - R3-3 `low_quality_conversations` 供点击跳对话详情页（conversation 计划书 C2）。

### S4 统计导出

- 接口：`GET /api/v1/analytics/export`，query：`view=usage|costs|evaluation` + S1-S3 同参，响应 CSV 附件（同 conversation 计划书 C6 下载约定）
- 规则：R4-1 导出内容 = 对应 view 的 `daily`/明细行平铺；R4-2 单次行数 ≤ 5000 → 超限 `code=80002`。

## 3. 序列图

### 3.1 用量/费用统计查询（S1/S2）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 analytics:view)
  participant FE as 数据统计页
  participant API as Analytics API
  participant DB as conversation / model_call_log
  U->>FE: 选择区间 近7天，查看用量 Tab
  FE->>API: GET /analytics/usage?start=&end=
  API->>API: require_permission("analytics:view")；区间>31天校验(80001)
  API->>DB: 聚合查询(turns/tokens/cost by date, by agent)
  DB-->>API: 结果集
  API->>API: 补 0 日；计算 share
  API-->>FE: { overview, daily, by_agent }
  U->>FE: 切费用 Tab
  FE->>API: GET /analytics/costs?start=&end=
  API->>DB: cost 直接求和(写入时落值,不回溯重算)
  API-->>FE: { total_cost, daily, by_model }
  FE-->>U: 图表渲染(补0日期保证连续)
```

### 3.2 效果评估 + 差评下钻（S3）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 analytics:view)
  participant FE as 评估页 /analytics/evaluation
  participant API as Analytics API
  participant CV as 对话模块
  U->>FE: 打开评估 Tab，近7天
  FE->>API: GET /analytics/evaluation?start=&end=
  API->>API: 成功率(trace llm_call 失败判定)、时延、满意度均值(仅已标注)
  API->>API: satisfaction_dist 固定5行；low_quality(satisfaction<=2, Top10)
  API-->>FE: 统计卡片 + 分布 + 差评会话列表
  U->>FE: 点击某差评会话
  FE->>CV: 跳转 /conversations/{id}(conversation:view 校验)
  CV-->>U: 逐轮对话 + trace，定位问题轮次
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 80001 | 统计区间超过 31 天 |
| 80002 | 导出行数超限 |

## 5. 实施要点

- 全新模块（无业务表，仅聚合查询 + CSV 导出）；前端已 Mock（`api/analytics.ts`：getUsageStats/getCostStats/getEvaluationStats/exportReport），路径与参数对齐本计划书即可。
- 新增：
  1. `analytics` 五件套（repository 写聚合 SQL；SQLite 下 `strftime` 按日分组）；
  2. 补 0 日逻辑（R1-1，服务层，单测覆盖）；
  3. 全路由 `require_permission("analytics:view")` 接线（P1）；
  4. V3 预留：`usage_stat` 日粒度物化表 + 定时任务（本计划书不实现，只约定口径字段与 S1-S3 一致）。
- 验收：无数据日期补 0；满意度均值分母仅含已标注（sample_size）；差评下钻可跳对话详情；导出 CSV 行数上限生效。
