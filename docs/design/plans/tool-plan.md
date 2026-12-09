# 工具管理模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12.3 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：工具注册/CRUD、启用/禁用、测试执行、调用日志与统计。后端基础 CRUD + 启停/测试已实现；调用日志表与统计字段为新增。

**涉及页面/路由**：`/tools`、`/tools/create`、`/tools/:id`。

**依赖**：无前置；被 agent 计划书 A7 消费（`config.tools` 触发工具执行 → 内部契约 T5）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| T1 工具列表 | 分页 + 搜索 + 状态筛选 | `tool:view` |
| T2 注册工具 | 内置 / HTTP API / 自定义函数三种类型 + 自动 function_definition | `tool:create` |
| T3 详情 / 更新 / 删除 | 编辑 config；删除校验 agent 引用 | `tool:update` / `tool:delete` |
| T4 启用 / 禁用 | status 切换 | `tool:update` |
| T5 工具执行（内部契约） | `execute(tool_name, args)`：HTTP 调用/内置逻辑，写调用日志，返回结果或错误 | 内部（agent 计划书 A7 经 `tool:test` 消费） |
| T6 手动测试 | 详情页 JSON 参数输入执行 | `tool:test` |
| T7 调用日志 | 分页查询 `tool_call_log` + 7 日统计 | `tool:view` |

## 2. 详细设计

### T1 工具列表

- 接口：`GET /api/v1/tools/search`，query：page, page_size, keyword, status?
- 响应：`PageResult<ToolRead>`：`id, name, description, type, status, call_count_7d, success_rate, avg_latency, created_at`
- 规则：R1-1 `type` ∈ {builtin, http_api, custom_function}；`call_count_7d`/`success_rate`/`avg_latency` 查询时聚合自 `tool_call_log`（P1 可物化）。

### T2 注册工具

- 接口：`POST /api/v1/tools`，`tool:create`
- 请求体（http_api 示例）：

  ```json
  {
    "name": "天气查询", "type": "http_api", "description": "查询城市天气",
    "config": {
      "http_api": {
        "method": "GET", "url": "https://api.example.com/weather",
        "headers": { "Authorization": "Bearer {{token}}" },
        "timeout_seconds": 30, "auth_type": "none|api_key|bearer"
      }
    },
    "function_definition": {
      "name": "get_weather", "description": "查询指定城市天气",
      "parameters": { "city": { "type": "string", "required": true } }
    }
  }
  ```
- 规则：
  - R2-1：`name`（工具名）唯一 → 重复 `code=60001`；`function_definition.name` 全局唯一（LLM function calling 命名空间）→ 重复 `code=60002`；
  - R2-2：前端创建时按参数定义**自动生成** `function_definition`（现有前端已实现，后端校验 schema 合法性：parameters 每项须有 `type`，`type` ∈ {string, number, boolean, object, array} → 非法 `code=60003`）；
  - R2-3：`builtin` 类型内置函数清单 P0 提供 2 个：`get_current_time`、`random_number`（零外部依赖演示用，可扩展）；
  - R2-4：`custom_function` P0 仅存定义（V3 才接外部函数网关），`config.custom_function.endpoint` 必填。

### T3 详情 / 更新 / 删除

- 接口：`GET /tools/{id}`（返回 `ToolDetailRead` = ToolRead + config + function_definition）、`PUT /tools/{id}`、`DELETE /tools/{id}`
- 规则：
  - R3-1：更新 `function_definition.name` 变更时重新唯一性校验（R2-1/R2-2）；
  - R3-2：删除校验 `agent.config.tools` 无引用 → 有 `code=60004`（跨模块经 agent repository 只读查询）；
  - R3-3：`http_api` 的 url 必须 http/https → 非法 `code=60005`；**SSRF 防护**：禁止 127.0.0.0/8、10.0.0.0/8、172.16.0.0/12、192.168.0.0/16 及 0.0.0.0 直连（P1 收紧，本地开发允许 localhost 白名单开关 `settings.TOOL_ALLOW_LOOPBACK=true`）。

### T4 启用 / 禁用

- 接口：`POST /tools/{id}/enable`、`POST /tools/{id}/disable`，`tool:update`
- 规则：R4-1 幂等（同 T4 agent 计划书模式）；R4-2 禁用不影响 T5 内部执行（agent 测试按 agent 侧 config 控制是否调用；生产执行时禁用工具被跳过并记 trace）。

### T5 工具执行（内部契约）

- 契约：`tool_service.execute(name: str, arguments: dict, caller: str) -> ToolExecResult`
  - `ToolExecResult = { success: bool, result?: any, error?: str, latency_ms: int }`
- 规则：
  - R5-1：工具不存在 → `success=false, error="tool_not_found"`（不上抛 BizException，agent 管道可捕获降级）；
  - R5-2：http_api 执行：`timeout_seconds` 超时（默认 30）→ `success=false, error="timeout"`；非 2xx → 带状态码；响应体截断至 16KB 入结果；
  - R5-3：**每次执行（成功/失败）写 `tool_call_log(tool_id, input JSON, result JSON, success, latency_ms, caller, created_at)`**；
  - R5-4：`caller` ∈ {agent_test（A7）、manual（T6）、agent_run（V3 生产）}，供日志区分口径。

### T6 手动测试

- 接口：`POST /tools/{id}/test`，body `{ arguments: {...} }`，`tool:test`
- 响应：`data: ToolExecResult`
- 规则：
  - R6-1：按 `function_definition.parameters` 校验 arguments——`required` 缺失 → `code=60006`（不发起执行，前端高亮）；
  - R6-2：`type=custom_function` 未接网关 → 直接返回 `success=false, error="custom_function not wired (V3)"`（明确告知，不静默）；
  - R6-3：日志 `caller=manual`。

### T7 调用日志

- 接口：`GET /tools/{id}/logs`，query：page, page_size, success?（true/false/all），`tool:view`
- 响应：`PageResult<ToolCallLogRead>`：`id, input, result, success, latency_ms, caller, created_at`
- 规则：R7-1 日志只增不改不删；R7-2 分页默认按时间倒序。

## 3. 序列图

### 3.1 注册 HTTP API 工具 + 手动测试（T2/T6）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户
  participant FE as 工具创建页/详情页
  participant API as Tool API
  participant DB as tool / tool_call_log
  U->>FE: 填写 HTTP API 工具(URL/方法/超时) + 参数定义
  FE->>FE: 自动生成 function_definition(参数→JSON Schema)
  FE->>API: POST /tools { name, type:"http_api", config, function_definition }
  API->>API: require_permission("tool:create")；名称/schema 合法性校验
  API->>DB: 插入(status=active, version 默认)
  API-->>FE: ToolRead
  U->>FE: 详情页输入 JSON 参数 {"city":"北京"}，点击「测试」
  FE->>API: POST /tools/{id}/test { arguments }
  API->>API: require_permission("tool:test")；required 参数校验
  API->>API: httpx 执行 GET url(headers, 30s 超时, 响应截断16KB)
  API->>DB: 写 tool_call_log(caller=manual, success, latency_ms)
  API-->>FE: ToolExecResult
  FE-->>U: 展示结果/错误 + 耗时
```

### 3.2 Agent 测试对话中的工具调用（T5，与 agent 计划书 3.1 衔接）

```mermaid
sequenceDiagram
  autonumber
  participant A7 as Agent 测试管道(A7)
  participant TL as tool_service.execute
  participant EXT as 外部 HTTP 服务
  participant DB as tool_call_log
  A7->>TL: execute("get_weather", {"city":"北京"}, caller="agent_test")
  alt 工具存在且启用
    TL->>EXT: GET https://api.example.com/weather?city=北京
    EXT-->>TL: 200 {...}
    TL->>DB: 写日志(success=true, latency_ms)
    TL-->>A7: ToolExecResult(成功)
    A7->>A7: 结果注入 Prompt → LLM 生成回复；trace.steps 记 tool_call 步骤
  else 工具不存在/超时
    TL-->>A7: success=false, error="tool_not_found"/"timeout"
    A7->>A7: 降级：将错误文本作为工具结果告知 LLM（不中断对话）；trace 标红该步
  end
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 60001 | 工具名已存在 |
| 60002 | function_definition.name 冲突 |
| 60003 | 参数 schema 非法 |
| 60004 | 工具被 Agent 引用，不可删除 |
| 60005 | http_api URL 非法 |
| 60006 | 必填参数缺失 |

## 5. 实施要点

- 已实现：CRUD + 启停 + 测试骨架（`src/modules/tool/`）。
- 新增：
  1. `tool_call_log` 表 + 执行后写日志（T5 R5-3，P0——agent 测试对话依赖）；
  2. `execute()` 内部契约实现（httpx + 超时/截断规则，P0）；
  3. 内置函数 `get_current_time`/`random_number`（T2 R2-3，P0）；
  4. 列表 7 日统计聚合（T1 R1-1，P1）；SSRF 防护收紧（T3 R3-3，P1）；
  5. 全路由 `require_permission` 接线（P1）；
  6. 迁移：`tool_call_log` 表、`tool.call_count_7d` 等统计列可后加（先查询聚合，不加列）。
- 验收：手动测试 JSON 参数全链路；agent 测试对话中工具失败可降级不中断（与 agent 计划书 A7 R7-3 联合验证）；日志可按 success 筛选。
