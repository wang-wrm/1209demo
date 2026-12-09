# Agent 管理模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §一/§12.3 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：Agent 全生命周期管理——CRUD、启停、版本发布/回滚、测试对话、运行监控。前端页面已实现（List/Create/Detail/Test/Versions/Monitor），后端基础 CRUD + 版本已实现，测试对话与监控为新增。

**涉及页面/路由**：`/agents`、`/agents/create`、`/agents/:id`、`/agents/:id/edit`、`/agents/:id/test`、`/agents/:id/versions`、`/agents/:id/monitor`。

**依赖**：model/provider 计划书（`model_id` 外键，测试需 LLM 通道）、prompt 计划书（`config.prompt` 可引用 Prompt 实体）、knowledge 计划书（`config.rag` 检索注入）、conversation 计划书（测试/生产对话落库 → 统计来源）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| A1 Agent 列表 | 分页 + 关键词搜索 | `agent:view` |
| A2 创建 Agent | 名称/类型/描述 + 配置（模型、提示词、RAG、工具、高级项） | `agent:create`（隐含 `agent:view`） |
| A3 详情 / 更新 / 删除 | 详情读；编辑写；删除二次确认 | `agent:view` / `agent:update` / `agent:delete` |
| A4 启动 / 停止 | status `active` ⇄ `inactive` | `agent:update` |
| A5 版本发布 | 建 `agent_version` 快照，版本号递增 | `agent:publish` |
| A6 版本列表 / 回滚 | 快照列表；回滚 = 快照内容复制为当前值 + 记回滚版本 | `agent:rollback` |
| A7 测试对话 | 在 Agent 配置上发起一轮对话（不走线上会话），流式回传 + 记录执行轨迹 | `agent:test` |
| A8 运行监控 | 调用量趋势、成功率、Token/费用统计（聚合自 conversation 表） | `agent:view` |

## 2. 详细设计

### A1 Agent 列表

- 接口：`GET /api/v1/agents/search`，query：page, page_size, keyword, status?, type?
- 响应：`PageResult<AgentRead>`；`AgentRead` 字段：`id, name, description, type, status, model_id, model_name, config, version, success_rate, call_count_7d, is_default, created_at, updated_at`（snake_case，镜像前端 `AgentRead`）
- 规则：
  - R1-1：keyword 模糊匹配 `name`/`description`（`SEARCH_FIELDS`）；
  - R1-2：`success_rate`/`call_count_7d` 为 7 日聚合值（来源 conversation 计划书 C5，聚合在查询时计算，不存冗余列——P1 可加物化）；
  - R1-3：权限 `agent:view`（P1 接线；P0 阶段仅登录态）。

### A2 创建 Agent

- 接口：`POST /api/v1/agents`，`agent:create`
- 请求体：

  ```json
  {
    "name": "客服助手", "description": "...", "type": "conversation",
    "model_id": 1, "prompt_id": null,
    "config": {
      "system_prompt": "...",
      "model": { "temperature": 0.7, "top_p": 0.9, "max_tokens": 2048 },
      "rag": { "enabled": true, "kb_ids": [1, 2], "top_k": 5, "score_threshold": 0.3 },
      "tools": ["tool_name_a"],
      "advanced": { "welcome_message": "...", "suggested_questions": ["..."], "timeout_seconds": 60 }
    },
    "status": "draft"
  }
  ```
- 规则：
  - R2-1：`type` ∈ {conversation, tool, analysis, creative, workflow}；`name` 唯一 → 重复 `code=20001`；
  - R2-2：`model_id` 必须存在且 `status=active` → 否则 `code=20002`；
  - R2-3：`config.rag.kb_ids` 内每个知识库必须存在 → `code=20003`；
  - R2-4：创建后 `version="v1.0"`，`status=draft`；
  - R2-5：`prompt_id` 可选；若填写且 Prompt 有变量，创建成功仅校验 Prompt 存在，变量默认值在测试对话（A7）时兜底。

### A3 详情 / 更新 / 删除

- 接口：`GET /agents/{id}`（`agent:view`）、`PUT /agents/{id}`（`agent:update`，请求体同 A2 可部分更新）、`DELETE /agents/{id}`（`agent:delete`）
- 规则：
  - R3-1：不存在的 id → `code=20004`（全模块通用「资源不存在」）；
  - R3-2：删除 `is_default=true` 的 Agent 需先取消默认 → `code=20005`；
  - R3-3：删除为硬删除并级联删 `agent_version`；进行中的会话不阻塞删除（conversation 侧保留 agent_name 快照）。

### A4 启动 / 停止

- 接口：`POST /agents/{id}/start`、`POST /agents/{id}/stop`，`agent:update`
- 规则：R4-1 幂等——已 `active` 再 start / 已 `inactive` 再 stop 直接返回当前状态（前端按钮可安全连点）；R4-2 仅改 `status`，draft 不允许 start → `code=20006`（需先编辑为 active 或发布）。

### A5 版本发布

- 接口：`POST /agents/{id}/publish`，body `{ changelog }`，`agent:publish`
- 规则：
  - R5-1：建 `agent_version(agent_id, version, changelog, snapshot=config+名称等全量JSON, is_current=true, created_by)`；原 current 版本 `is_current=false`；
  - R5-2：版本号语义递增（v1.0 → v1.1），由后端计算 `max(version)+0.1`，同 Agent 事务内完成；
  - R5-3：发布同时要求 `status=active`（draft 发布先自动转 active）；
  - R5-4：`agent.version` 字段同步为新版本号。

### A6 版本列表 / 回滚

- 接口：`GET /agents/{id}/versions`（`agent:view`）→ `AgentVersionRead[]`（version, changelog, is_current, created_by, created_at）；`POST /agents/{id}/rollback`，body `{ version: "v1.1" }`，`agent:rollback`
- 规则：
  - R6-1：目标版本不存在 → `code=20007`；
  - R6-2：回滚 = 将目标快照内容写入 Agent 当前值，并**同时生成一条新记录**（新快照 version 递增 + 一条回滚产生的 AgentVersion `changelog="回滚自 vX.Y"`，快照内容同目标），保证版本链可追溯（PRD 版本控制约定：发布创建快照；回滚本身也是一次发布）；
  - R6-3：回滚是高危操作，前端 `PermissionGuard fallback="disabled"`（全局约定 #8）。

### A7 测试对话（新增）

- 接口：`POST /agents/{id}/test/chat`，body `{ message, context? }`，`agent:test`；响应 `data: { reply: string, trace: AgentTestTrace }`（P0 同步一次性返回；SSE 流式留 V3）
- `AgentTestTrace`：`{ steps: [{step: retrieval|tool_call|prompt_build|llm_call|response, detail: object, latency_ms: number}], input_tokens, output_tokens }`
- 规则：
  - R7-1：Agent 必须存在（状态不限，测试环境允许 draft）；执行管道：`[RAG 检索(config.rag 启用时，走 knowledge 计划书 K6 服务)] → [工具调用(config.tools 非空时走 tool 计划书 T5 服务)] → [Prompt 组装(系统提示词 + 变量 + 检索片段)] → [LLM 调用(model 计划书 M5 服务)]`；
  - R7-2：**测试对话不落 conversation 表、不计入统计**（与生产会话隔离，统计口径干净）；
  - R7-3：LLM 供应商不可达 → `code=20008`（带供应商名），trace 保留已完成步骤；
  - R7-4：单轮消息长度 ≤ 8000 字符 → 超限 `code=20009`。
- 前端：`/agents/:id/test` 页「开始测试」按钮 `agent:test`（PRD §12.3）。

### A8 运行监控

- 接口：`GET /agents/{id}/monitor`，query `days=7`，`agent:view`；响应：

  ```json
  { "trend": [{ "date": "2026-12-08", "call_count": 120, "tokens": 45000, "cost": 0.5 }],
    "success_rate": 0.97, "avg_first_token_ms": 812, "recent_conversations": [ConversationRead(前5条)] }
  ```
- 规则：R8-1 数据源 = conversation 表按 `agent_id` + 时间范围聚合（conversation 计划书 C4 写入）；无数据返回空 trend 而非报错。

## 3. 序列图

### 3.1 测试对话（A7，RAG + 工具 + LLM 管道）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 agent:test)
  participant FE as 测试页 /agents/:id/test
  participant API as Agent API
  participant RB as 知识库服务(K6)
  participant TL as 工具服务(T5)
  participant LLM as LLM 通道(M5)
  U->>FE: 点击「开始测试」，输入消息
  FE->>FE: PermissionGuard hasPermission("agent:test")
  FE->>API: POST /agents/{id}/test/chat { message }
  API->>API: require_permission("agent:test")；加载 Agent + config
  alt config.rag.enabled
    API->>RB: 检索(kb_ids, message, top_k, score_threshold)
    RB-->>API: 片段[]（命中 0 条则跳过注入）
  end
  opt config.tools 非空
    API->>TL: 执行工具(名称+参数)
    TL-->>API: 结果（写 tool_call_log）
  end
  API->>API: 组装 Prompt(系统提示词 + 变量 + 片段 + 工具结果)
  API->>LLM: chat(model_id, messages)
  LLM-->>API: 回复 + token 用量
  API-->>FE: { reply, trace: steps[], input_tokens, output_tokens }
  FE-->>U: 展示回复与执行轨迹(每步耗时)
  Note over API: 测试对话不落 conversation 表(R7-2)
```

### 3.2 发布与回滚（A5/A6）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 agent:publish/rollback)
  participant FE as 版本页 /agents/:id/versions
  participant API as Agent API
  participant DB as agent / agent_version
  U->>FE: 点击「发布」，填写 changelog
  FE->>API: POST /agents/{id}/publish { changelog }
  API->>API: require_permission("agent:publish")
  API->>DB: 事务：旧版本 is_current=false；插入新版本(v1.1, 快照, is_current=true)；agent.version=v1.1；status→active
  DB-->>API: ok
  API-->>FE: AgentVersionRead
  U->>FE: 选择 v1.0 点击「回滚」(disabled 模式按钮)
  FE->>API: POST /agents/{id}/rollback { version: "v1.0" }
  API->>API: require_permission("agent:rollback")；目标版本存在性校验
  API->>DB: 事务：v1.0 快照内容写回 Agent 当前值；插入回滚版本(v1.2, changelog="回滚自 v1.0")
  API-->>FE: AgentVersionRead(v1.2)
  FE-->>U: 版本列表刷新，v1.2 为 current
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 20001 | Agent 名称已存在 |
| 20002 | 引用的模型不存在或已停用 |
| 20003 | 引用的知识库不存在 |
| 20004 | 资源不存在（通用） |
| 20005 | 默认 Agent 不可直接删除 |
| 20006 | draft 状态不可启动 |
| 20007 | 目标版本不存在 |
| 20008 | LLM 供应商不可达 |
| 20009 | 消息超长 |

## 5. 实施要点

- 已实现：CRUD + 启停 + 发布/版本/回滚基础接口（`src/modules/agent/`）。
- 新增（P0→P1）：
  1. `agent_service.test_chat(agent_id, message, context)` 管道（A7，依赖 model 计划书 M5、knowledge 计划书 K6、tool 计划书 T5 的服务层接口——跨模块只经 Service 调用）；
  2. `agent_service.get_monitor(agent_id, days)` 聚合（A8，依赖 conversation 表，模块间数据只读、经 conversation repository）；
  3. 列表页 7 日统计列（A1 R1-2）；
  4. 全路由 `require_permission` 接线（P1，system 计划书 C6）；
  5. 迁移：`agent` 表补 `prompt_id`、`config` JSON 列（如现有结构缺失）；`agent_version` 无变更。
- 验收：PRD DoD #3/#5/#6 在 Agent 模块的表现；测试对话返回 trace 且不出现在对话日志列表（R7-2 反向验证）。
