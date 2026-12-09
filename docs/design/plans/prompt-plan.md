# Prompt 管理模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12.3 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：Prompt 工程化管理——CRUD、变量定义、版本发布/回滚、变量渲染预览与 LLM 测试。后端 CRUD + 发布/回滚已实现，变量渲染测试为新增。

**涉及页面/路由**：`/prompts`、`/prompts/create`、`/prompts/:id`（编辑复用 Create）、`/prompts/:id/versions`。

**依赖**：model 计划书 M5（LLM 通道，测试执行）；被 agent 计划书 A2 消费（`config.prompt` 可引用 Prompt 实体，测试时取其 `content + variables`）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| P1 Prompt 列表 | 分页 + 搜索 + 分类筛选 | `prompt:view` |
| P2 创建 Prompt | 内容 + 变量定义（名称/类型/默认值/必填） | `prompt:create` |
| P3 详情 / 更新 / 删除 | 编辑写；删除校验引用 | `prompt:view` / `prompt:update` / `prompt:delete` |
| P4 版本发布 | 建 `prompt_version` 快照，status `draft` → `published` | `prompt:publish` |
| P5 版本列表 / 回滚 | 快照查看；回滚生成新记录 | `prompt:view` / `prompt:update` |
| P6 变量渲染 | 模板 `{{var}}` 替换 → 渲染结果预览（不耗 LLM） | `prompt:view` |
| P7 测试执行 | 渲染后走 M5 LLM 通道取回复 | `prompt:publish`（测试即发布前验证，与 agent 不同：Prompt 无独立 `prompt:test` 码，PRD §12.3 未定义 `prompt:test`，测试动作复用 `prompt:publish` 权限，见 R7-1 说明） |

## 2. 详细设计

### P1 Prompt 列表

- 接口：`GET /api/v1/prompts/search`，query：page, page_size, keyword, category?
- 响应：`PageResult<PromptRead>`；`PromptRead`：`id, name, description, category, tags[], version, status, usage_count, created_at, updated_at`（列表不含 content 全文，减少传输）
- 规则：R1-1 keyword 匹配 `name`/`description`；`usage_count` 为被 Agent `config.prompt_id` 引用的次数（查询时 count，不冗余存）。

### P2 创建 Prompt

- 接口：`POST /api/v1/prompts`，body：

  ```json
  {
    "name": "客服话术模板", "description": "...", "category": "客服",
    "tags": ["客服", "中文"], "content": "你是{{role}}，回答要{{style}}。",
    "variables": [
      { "name": "role", "type": "string", "description": "角色", "default_value": "客服", "required": true },
      { "name": "style", "type": "string", "default_value": "简洁", "required": false }
    ],
    "status": "draft"
  }
  ```
- 规则：
  - R2-1：`name` 唯一 → 重复 `code=40001`；
  - R2-2：`variables[].type` ∈ {string, number, boolean, text}；变量名必须出现在 `content` 的 `{{name}}` 占位中 → 缺失 `code=40002`（编辑态同样校验，P3）；
  - R2-3：`required=true` 的变量必须有 `default_value` 兜底或标记必填（测试时前端强制填写，P7）。

### P3 详情 / 更新 / 删除

- 接口：`GET /prompts/{id}`（含 `content`、`variables` 全文）、`PUT /prompts/{id}`、`DELETE /prompts/{id}`
- 规则：
  - R3-1：`status=published` 的 Prompt 修改内容 → 自动降级 `draft`（改动即未发布态，须重新发布生效；与 Agent 版本语义一致）；
  - R3-2：删除前校验无 Agent 引用（`agent.config.prompt_id`）→ 有 `code=40003`；
  - R3-3：已发布过的 Prompt 删除需二次确认文案「N 个历史版本将一并删除」，接口幂等（`prompt_version` 级联删除）。

### P4 版本发布

- 接口：`POST /prompts/{id}/publish`，body `{ changelog? }`，`prompt:publish`
- 规则：
  - R4-1：快照 `prompt_version(prompt_id, version, changelog, content, variables, is_current=true, created_by)`；
  - R4-2：版本号 `v{N}` 自增（与 agent 的语义化小版本不同，Prompt 用整数版本更简洁——现有前端已按此渲染，保持）；
  - R4-3：发布时 `status` 置 `published`；`version` 字段同步；事务内完成。

### P5 版本列表 / 回滚

- 接口：`GET /prompts/{id}/versions` → `PromptVersionRead[]`（version, changelog, is_current, created_by, created_at）；`POST /prompts/{id}/rollback`，body `{ version }`，`prompt:update`
- 规则：R5-1 回滚语义同 agent（agent 计划书 R6-2）：目标内容写回 `prompt` 当前值 + 生成一条新版本（`changelog="回滚自 v{N}"`），`status` 保持 `published`；R5-2 目标版本不存在 → `code=40004`。

### P6 变量渲染（预览，不耗 LLM）

- 接口：`POST /prompts/{id}/render`，body `{ values: { var_name: value, ... } }`，`prompt:view`
- 响应：`data: { rendered: string, missing: string[] }`
- 规则：
  - R6-1：渲染规则——`{{name}}` 替换为 `values[name]`；未提供且变量有 `default_value` 用默认值；均未提供 → 保留占位原样并计入 `missing`；
  - R6-2：`required=true` 且 missing → `code=40005`（前端据此高亮必填项，不渲染请求）；
  - R6-3：转义——`values` 中的 `{`、`}` 不做二次展开（单次替换，防注入）。

### P7 测试执行

- 接口：`POST /prompts/{id}/test`，body `{ values: {...}, model_id }`，权限码取 `prompt:publish`
- 响应：`data: { reply, input_tokens, output_tokens, latency_ms }`
- 规则：
  - R7-1：**权限码说明**——PRD §12.3 的 `prompt:*` 清单未含 `prompt:test`，测试执行属发布前验证动作，按 `prompt:publish` 控制（持有发布权者才需要测试；纯查看角色不消耗 LLM 额度）。此为本计划书对 PRD 的一处裁量，如团队否决可在 `init_data` 增补 `prompt:test` 码并改挂该码；
  - R7-2：先走 P6 渲染（required 校验生效），再调 M5 `llm_client.chat`；模型不可用 → `code=40006`；
  - R7-3：测试调用同样写 `model_call_log`（费用口径统一，model 计划书 M5 R5-3）。

## 3. 序列图

### 3.1 变量渲染 + 测试执行（P6/P7）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 prompt:publish)
  participant FE as Prompt 编辑页
  participant API as Prompt API
  participant RB as 渲染服务
  participant LLM as llm_client(M5)
  U->>FE: 填写变量值，点击「预览渲染」
  FE->>API: POST /prompts/{id}/render { values }
  API->>RB: 单次替换 {{name}}
  alt required 变量缺失
    RB-->>API: missing 非空
    API-->>FE: code=40005
    FE-->>U: 高亮必填项
  else 正常
    RB-->>API: rendered
    API-->>FE: { rendered }
  end
  U->>FE: 选择模型，点击「测试执行」
  FE->>API: POST /prompts/{id}/test { values, model_id }
  API->>API: require_permission("prompt:publish")
  API->>RB: 渲染(校验必填)
  API->>LLM: chat(model_id, [system=rendered])
  LLM->>LLM: 协议适配 + 超时120s + 重试1次；写 model_call_log
  LLM-->>API: { reply, tokens, latency_ms }
  API-->>FE: 展示回复与用量
  FE-->>U: 满意后点击「发布」→ POST /prompts/{id}/publish(见 P4)
```

### 3.2 发布与回滚（P4/P5）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 prompt:publish)
  participant FE as 版本页 /prompts/:id/versions
  participant API as Prompt API
  participant DB as prompt / prompt_version
  U->>FE: 编辑内容(已发布 Prompt)
  FE->>API: PUT /prompts/{id}
  API->>DB: status published→draft(R3-1)
  U->>FE: 点击「发布」，填 changelog
  FE->>API: POST /prompts/{id}/publish
  API->>API: require_permission("prompt:publish")
  API->>DB: 事务：旧版本 is_current=false；插入 v{N}(快照, is_current=true)；prompt.status=published, version=v{N}
  API-->>FE: PromptVersionRead
  U->>FE: 选择 v2 点击「回滚」
  FE->>API: POST /prompts/{id}/rollback { version: 2 }
  API->>DB: 事务：v2 内容写回 prompt；插入新版本(changelog="回滚自 v2")，status 保持 published
  API-->>FE: 版本列表刷新
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 40001 | Prompt 名称已存在 |
| 40002 | 变量未在内容中声明 |
| 40003 | Prompt 被 Agent 引用，不可删除 |
| 40004 | 目标版本不存在 |
| 40005 | 必填变量缺失 |
| 40006 | 测试执行模型不可用 |

## 5. 实施要点

- 已实现：CRUD + 发布/版本/回滚基础（`src/modules/prompt/`）。
- 新增：
  1. 渲染服务 `prompt_service.render(prompt, values) -> (rendered, missing)`（P6，纯函数，单测覆盖 R6 全部规则）；
  2. `prompt_service.test_exec`（P7，依赖 M5）；
  3. 列表瘦身（不含 content，R1-1）；`usage_count` 实时计算；
  4. 全路由 `require_permission` 接线（P1）；
  5. 迁移：`prompt.variables` JSON 列（如缺失）。
- 验收：required 变量缺失路径（40005）；发布后编辑自动降级 draft（R3-1 回归）；回滚版本链完整（changelog 可追溯）。
