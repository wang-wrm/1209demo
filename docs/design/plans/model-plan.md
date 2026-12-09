# 模型管理模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12.3 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：模型（Model）与供应商（Provider）管理、连接测试、LLM 统一调用通道（供 Agent 测试、Prompt 测试、知识库 embedding 消费）。后端模型/供应商 CRUD 与连接测试已实现，价格/默认模型/调用统计为新增。

**涉及页面/路由**：`/models`、`/models/providers`。

**依赖**：无前置；被 agent / prompt / knowledge 计划书依赖（LLM 通道 M5 是跨模块基础设施）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| M1 模型列表 | 分页 + 搜索，按供应商筛选 | `model:view` |
| M2 创建模型 | 归属供应商、能力标签、上下文长度、价格 | `model:create` |
| M3 更新 / 删除 | 编辑；删除校验引用 | `model:update` / `model:delete` |
| M4 供应商 CRUD | `/models/providers` 分页 + CRUD | `provider:view/create/update/delete` |
| M5 LLM 统一通道 | `chat(model_id, messages, options)` 内部服务 + 供应商协议适配 | 内部（被 agent/prompt 消费） |
| M6 供应商连接测试 | 用供应商凭证调最轻量接口验连通 | `provider:view` |
| M7 设为默认模型 | `is_default` 唯一 | `model:update` |
| M8 调用统计 | 7 日调用量/成功率（聚合自 M5 调用记录） | `model:view` |

## 2. 详细设计

### M1 模型列表

- 接口：`GET /api/v1/models/search`，query：page, page_size, keyword, provider_id?
- 响应：`PageResult<ModelRead>`；`ModelRead`：`id, name, model_id, provider_id, provider_name, capabilities[], context_length, status, input_price, output_price, call_count_7d, is_default, created_at`
- 规则：R1-1 keyword 匹配 `name`/`model_id`；R1-2 `model_id`（供应商侧模型标识，如 `gpt-4o`）在同一 provider 内唯一 → 重复 `code=30001`。

### M2 创建模型

- 接口：`POST /api/v1/models`，body：`{ name, model_id, provider_id, capabilities[], context_length, input_price, output_price, status }`
- 规则：
  - R2-1：`provider_id` 必须存在 → `code=30002`；`capabilities` ∈ {chat, embedding, vision, code, rag}；
  - R2-2：价格单位 = 元/百万 token（input_price/output_price，`number`）；
  - R2-3：`status` ∈ {active, inactive, error}，新建默认 `active`。

### M3 更新 / 删除

- 接口：`PUT /models/{id}`（可部分更新）、`DELETE /models/{id}`
- 规则：
  - R3-1：删除前校验 `agent` 表无 `model_id` 引用 → 有引用 `code=30003`（跨模块经 agent repository 查询，只读）；
  - R3-2：删除 `is_default` 模型需先取消默认 → `code=30004`。

### M4 供应商 CRUD

- 接口（前缀 `/api/v1/models/providers`）：GET `/search`、POST、PUT `/{id}`、DELETE `/{id}`
- `ProviderRead`：`id, name, type, endpoint, api_key_masked, status, model_count, created_at`
- 规则：
  - R4-1：`type` ∈ {openai, anthropic, aliyun, azure, local, custom}；`local`/`custom` 需 `endpoint`；
  - R4-2：`api_key` 入库加密（对称加密，密钥来自配置），响应仅返回 `api_key_masked`（`sk-****abcd`）；更新时 `api_key` 为空表示不改；
  - R4-3：删除校验无模型归属 → 有 `code=30005`。

### M5 LLM 统一通道（内部服务，跨模块基础设施）

- 契约：`llm_client.chat(provider: Provider, model_id: str, messages: list[ChatMessage], options: LlmOptions) -> LlmResult`
  - `LlmOptions`：`temperature, top_p, max_tokens, response_format?`
  - `LlmResult`：`content, input_tokens, output_tokens, latency_ms, provider_raw_id`
- 规则：
  - R5-1：按 `provider.type` 分发协议适配器（openai 兼容/anthropic 原生/aliyun dashscope/local 自托管），**本地默认实现 openai 兼容 + 自定义两种适配器**（零外部依赖可跑通），其余适配器随 .env 启用；
  - R5-2：超时 120s；失败重试 1 次（429/5xx）；最终失败抛 `BizException(code=30006, message="LLM 调用失败: <供应商名> <原因>")`；
  - R5-3：每次调用异步写 `model_call_log(model_id, provider_id, tokens_in, tokens_out, cost, success, latency_ms, created_at)`（追加表，供 M8 与 analytics 费用口径共用，`cost = tokens × M2 价格`）。

### M6 供应商连接测试

- 接口：`POST /models/providers/{id}/test-connection`（P0 已实现骨架，本处补规则）
- 响应：`data: { success: boolean, latency_ms, error? }`
- 规则：R6-1 用该供应商凭证调最轻量 chat 请求（`max_tokens=1`）；凭证无效 → `success=false` 带原因，不改状态；R6-2 连续 3 次失败自动置供应商 `status=error`（供 dashboard 告警规则消费，system 计划书 C8）。

### M7 设为默认模型

- 接口：`POST /models/{id}/set-default`，`model:update`
- 规则：R7-1 `is_default` 全局唯一：新设默认事务内清除其他模型默认位；重复设同一模型幂等返回。

### M8 调用统计

- 接口：`GET /models/{id}/stats`，query `days=7`；响应 `{ call_count_7d, success_rate, total_tokens, total_cost, daily: [{date, call_count, cost}] }`
- 规则：R8-1 数据源 `model_call_log`；无记录返回全 0（不报错）。

## 3. 序列图

### 3.1 供应商连接测试（M6）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 provider:view)
  participant FE as 供应商页
  participant API as Provider API
  participant PC as llm_client(协议适配器)
  participant EXT as 供应商外部 API
  U->>FE: 点击「测试连接」
  FE->>API: POST /models/providers/{id}/test-connection
  API->>API: require_permission("provider:view")；加载 Provider(解密 api_key)
  API->>PC: chat(provider, 默认模型, max_tokens=1)
  PC->>EXT: 最轻量请求(超时120s, 重试1次)
  alt 连通
    EXT-->>PC: ok
    PC-->>API: LlmResult(latency_ms)
    API-->>FE: { success: true, latency_ms }
  else 失败
    EXT-->>PC: 401/超时
    PC-->>API: 抛 BizException(30006)
    API-->>FE: { success: false, error }
    Note over API: 连续3次失败 → provider.status=error
  end
```

### 3.2 创建模型 + 设为默认 + 下游引用（M2/M7，跨模块时序）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 model:create/update)
  participant FE as 模型管理页
  participant API as Model API
  participant DB as model 表
  participant AG as Agent 模块
  U->>FE: 新建模型(qwen-max, 价格 0.02/0.06 元/百万token)
  FE->>API: POST /models { model_id:"qwen-max", provider_id, input_price, output_price }
  API->>DB: provider 存在性校验 → 插入(status=active)
  DB-->>API: ModelRead
  U->>FE: 点击「设为默认」
  FE->>API: POST /models/{id}/set-default
  API->>DB: 事务：其他模型 is_default=false；本模型=true
  API-->>FE: ok(幂等)
  Note over AG: 新建 Agent 时默认选中该模型(R2：agent 创建校验 model status=active)
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 30001 | 同供应商下 model_id 重复 |
| 30002 | 供应商不存在 |
| 30003 | 模型被 Agent 引用，不可删除 |
| 30004 | 默认模型需先取消默认 |
| 30005 | 供应商下仍有模型 |
| 30006 | LLM 调用失败（M5 抛出） |

## 5. 实施要点

- 已实现：model/provider 五件套 CRUD、连接测试骨架。
- 新增：
  1. `model_call_log` 表 + `llm_client` 统一通道（M5，P0——agent/prompt 测试依赖它）；
  2. 价格/默认/统计字段与接口（M2/M7/M8）；
  3. `api_key` 加密存储 + 脱敏响应（M4 R4-2，P1 安全项）；
  4. 全路由 `require_permission` 接线（P1）。
- 验收：连接测试成功/失败双路径；默认模型唯一性（两模型同时操作默认，后写者胜 + 事务保证）；M5 通道被 agent 计划书 A7 端到端调用通过。
