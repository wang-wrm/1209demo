# 对话日志模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12.3、§九-6 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：生产对话的持久化——对话列表/详情、逐轮消息与执行轨迹（trace）落库、满意度标注、导出。**Agent 测试对话不落本模块**（agent 计划书 R7-2），本模块只记录通过 Agent 对外服务的生产会话；写入方在 P1 为 Agent 服务入口（V3 完整 Agent 运行引擎），P0 提供表结构与读侧全链路 + 一条管理端补录接口。

**涉及页面/路由**：`/conversations`、`/conversations/:id`。

**依赖**：agent（`agent_id`、`agent_name` 快照）、model（费用计算 `total_cost`）。被 analytics / dashboard 计划书依赖（统计口径 = 本模块表）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| C1 对话列表 | 分页 + 搜索（agent 名/会话标识）+ 时间筛选 | `conversation:view` |
| C2 对话详情 | 逐轮消息 + 各轮 trace 步骤 | `conversation:view` |
| C3 轨迹查询 | 指定消息的 `TurnTrace` 步骤列表 | `conversation:view` |
| C4 对话写入（生产） | Agent 运行引擎按会话写 conversation/messages/trace | 内部（服务侧） |
| C5 满意度标注 | 用户打分 1-5 / 标签 | `conversation:view` |
| C6 导出 | 单对话 JSON/CSV 导出 | `conversation:export` |

## 2. 详细设计

### C1 对话列表

- 接口：`GET /api/v1/conversations/search`，query：page, page_size, keyword, agent_id?, start?, end?, satisfaction?
- 响应：`PageResult<ConversationRead>`：`id, agent_id, agent_name, session_key, turn_count, total_tokens, total_cost, satisfaction, started_at, created_at`
- 规则：
  - R1-1 keyword 匹配 `agent_name`/`session_key`；时间范围 `start`/`end` 按 `started_at` 闭区间；
  - R1-2 默认排序 `started_at` 倒序；
  - R1-3 `total_cost` 单位元（由 model 计划书 M5 价格 × token 计算，写入时落值——统计读侧不重算价格）。

### C2 对话详情

- 接口：`GET /conversations/{id}` → `ConversationDetailRead` = ConversationRead + `messages: ConversationMessageRead[]`（seq, role, content, tokens_in, tokens_out, created_at）
- 规则：R2-1 不存在的 id → `code=70001`；R2-2 消息按 `seq` 升序；`role` ∈ {user, assistant}（P0 不含 tool 角色消息，工具结果内嵌于 assistant trace，V3 扩展）。

### C3 轨迹查询

- 接口：`GET /conversations/{id}/messages/{message_id}/trace` → `TurnTraceRead`：`{ steps: [{seq, step, detail, input_tokens, output_tokens, latency_ms}], total_input_tokens, total_output_tokens }`
- 规则：R3-1 `step` ∈ {receive, retrieval, tool_call, prompt_build, llm_call, response}（与 agent 测试 trace 枚举一致，前端共用渲染组件）；R3-2 该消息无 trace（历史数据/标注会话）→ 返回空 steps，不报错。

### C4 对话写入（生产，服务侧契约）

- 契约：`conversation_service.record_turn(conversation_key, agent_id, user_msg, assistant_msg, trace, tokens, cost)`
- 规则：
  - R4-1：`session_key` 幂等定位会话——同 key 追加轮次（`turn_count+1`、累加 tokens/cost），新 key 建会话；
  - R4-2：`agent_name` 在会话创建时**快照**（Agent 改名/删除不影响历史可读性，agent 计划书 R3-3）；
  - R4-3：trace 步骤在 `llm_call` 完成后**同事务**落库（失败则该轮只落消息不丢 trace 已生成部分，记 warn）；
  - R4-4：P0 提供管理端补录接口 `POST /conversations/{id}/annotate`（C5 覆盖）；P1 Agent 运行引擎接入后走 R4 契约（本模块表结构 P0 建齐，避免二次迁移）。

### C5 满意度标注

- 接口：`PUT /conversations/{id}/satisfaction`，body `{ satisfaction: 1|2|3|4|5, note? }`，`conversation:view`
- 规则：R5-1 幂等覆盖（重复标注更新值）；R5-2 `satisfaction` 越界 → `code=70002`。

### C6 导出

- 接口：`GET /conversations/{id}/export?format=json|csv`，`conversation:export`
- 响应：`application/json` 或 `text/csv` 附件下载（`Content-Disposition: attachment`）；HTTP 200 直出文件（不走 ResponseSchema 包裹，前端 `fetch` blob 处理）
- 规则：
  - R6-1 json：完整结构（对话元信息 + messages + 各轮 trace）；csv：一行一轮（对话 id/agent/角色/内容/时间/token/成本）；
  - R6-2 单次导出上限 200 轮 → 超限 `code=70003`（V2 不做批量列表导出，V3 引入异步导出任务）。

## 3. 序列图

### 3.1 生产会话写入（C4，Agent 运行引擎视角）

```mermaid
sequenceDiagram
  autonumber
  participant RUN as Agent 运行引擎(V3)/测试通道(P1适配)
  participant CS as conversation_service
  participant DB as conversation / message / trace
  RUN->>CS: record_turn(session_key, agent_id, user_msg, assistant_msg, trace, tokens, cost)
  CS->>DB: 按 session_key 查会话
  alt 新会话
    CS->>DB: 插入 conversation(agent_name 快照, started_at=now)
  end
  CS->>DB: 事务：user/assistant 两条 message(seq 递增)
  CS->>DB: 写 trace 步骤(receive→retrieval→tool_call→prompt_build→llm_call→response)
  CS->>DB: turn_count+1；累加 total_tokens/total_cost
  DB-->>CS: ok
  CS-->>RUN: conversation_id
  Note over DB: 测试对话(agent:test)不走此路径——统计口径隔离
```

### 3.2 对话查看与标注、导出（C1/C2/C5/C6）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户
  participant FE as 对话日志页
  participant API as Conversation API
  participant DB as 对话三表
  U->>FE: 打开 /conversations，搜索 agent=客服助手
  FE->>API: GET /conversations/search?keyword=客服助手
  API->>API: require_permission("conversation:view")
  API->>DB: 分页查询(started_at 倒序)
  DB-->>API: PageResult
  API-->>FE: 列表(含轮次/token/成本/满意度)
  U->>FE: 点击某对话
  FE->>API: GET /conversations/{id}
  DB-->>FE: 元信息 + 逐轮消息
  FE->>API: GET /conversations/{id}/messages/{mid}/trace(按需展开)
  FE-->>U: 展示逐轮对话 + trace 步骤时间线
  U->>FE: 打 4 星 + 备注
  FE->>API: PUT /conversations/{id}/satisfaction { satisfaction: 4 }
  API-->>FE: ok(幂等)
  U->>FE: 点击「导出 CSV」(持 conversation:export)
  FE->>API: GET /conversations/{id}/export?format=csv
  API-->>FE: text/csv 附件(blob)
  FE-->>U: 浏览器下载
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 70001 | 对话不存在 |
| 70002 | 满意度越界 |
| 70003 | 导出超轮次上限 |

## 5. 实施要点

- 全新模块（后端五件套 + 前端已 Mock，`api/conversation.ts` 已定义方法名，路径对齐本计划书接口即可）。
- 新增：
  1. 表：`conversation`、`conversation_message`、`conversation_trace_step`（P0 建表，避免 P1 二次迁移）；
  2. 读侧全链路 C1-C3/C5/C6（P0）；
  3. `record_turn` 写入契约（P0 建服务方法 + 单测；P1 由 Agent 运行引擎/测试通道适配层调用，V3 完整引擎接入）；
  4. 全路由 `require_permission` 接线（P1）；
  5. 前端：`api/conversation.ts` 方法签名与本计划书对齐（现有方法已覆盖 getConversations/getConversation/getConversationTurns/getTraceSteps/exportConversation，改动最小）。
- 验收：新会话/追加会话两条路径（R4-1）；测试对话不出现在列表（与 agent 计划书 R7-2 联合回归）；CSV 导出列齐全；analytics/dashboard 计划书统计查询口径以本模块表为准。
