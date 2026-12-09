# 辰光Agent平台 V2 概要设计总览

> 基线：`docs/prd/PROJECT_SPEC_V2.md`（下称 PRD）、`docs/PROJECT_SPEC.md`（V1）
> 编写日期：2026-12-09 ｜ 产物：本目录（`docs/design/plans/`）下各模块计划书
> 说明：本文档承载**概要设计**（总体架构、技术栈、模块划分、全局约定、模块依赖关系）；各模块计划书承载**详细设计**（用例级接口交互定义 + 序列图）。

---

## 1. 总体架构

沿用现有前后端分离架构，不引入新的部署形态：

```
┌────────────┐      ┌─────────────────────────────────────────────┐
│  浏览器     │      │            FastAPI 应用 (src/)               │
│ React 19   │ CORS │  ┌──────────┐   ┌──────────────────────┐   │
│ + TS + Vite│─────▶│  │ 路由层    │──▶│ Service（业务校验）     │   │
│ (app/)     │◀─────│  │ api.py   │   │        │              │   │
│            │  HTTP│  │Depends:  │   │        ▼              │   │
└────────────┘      │  │get_current│  │  Repository            │   │
   │               │  │user /     │   │  (BaseRepository[T])   │   │
   │  Authorization│  │require_perm│ └───────────┬────────────┘   │
   │  : Bearer JWT │  └──────────┘               ▼                 │
   └────────────────│  ┌──────────────────────────────────────┐   │
                    │  │ infra: SQLite(aiosqlite) + fakeredis │   │
                    │  │ MinIO(可选,Docker) + 本地文件存储(默认) │   │
                    │  └──────────────────────────────────────┘   │
                    └─────────────────────────────────────────────┘
```

- **后端**：Python 3.13 + FastAPI（全异步）+ SQLAlchemy 2.0 + Pydantic v2；分层 `api → service → repository → model`（模块五件套，`src/modules/<module>/`）；模块间只通过 Service/Repository 调用，不跨模块直接读 ORM。
- **前端**：React 19 + TypeScript（strict）+ Vite + React Router v7 + Shadcn UI + 原生 fetch 封装；数据服务层 `services/<module>.ts` 按 `VITE_USE_MOCK` 在 mock/api 之间切换；权限数据经 `usePermissions` Context 下发。
- **本地基础设施**（V2 修订）：SQLite（`chenguang.db`，aiosqlite）零安装；缓存 fakeredis（接口与 `redis.asyncio` 一致，生产可切 Redis）；MinIO 仅 Docker 场景启用，本地默认走本地文件存储适配层（知识库模块计划书定义接口契约）。
- **迁移**：Alembic；`bootstrap_db.py` 负责建库/升级/损坏重建，数据种子由 `init_data.py` 幂等写入。

## 2. 模块划分与计划书索引

| # | 模块 | 计划书 | 前端页面（现有） | 后端现状 |
|---|------|--------|----------------|---------|
| 1 | 认证 | [auth-plan.md](./auth-plan.md) | `pages/Login`、`Profile`、`Settings` | ✅ 已实现（回归） |
| 2 | 系统管理（RBAC） | [system-plan.md](./system-plan.md) | `pages/system/*` | 用户/角色/权限 CRUD ✅；`/me/permissions`、`require_permission`、审计日志 ❌ V2 新增 |
| 3 | Agent 管理 | [agent-plan.md](./agent-plan.md) | `pages/agent/*` | 基础 CRUD + 版本 ✅；测试对话、监控 ❌ |
| 4 | 模型管理 | [model-plan.md](./model-plan.md) | `pages/model/*` | 模型/供应商 CRUD ✅；连接测试 ✅；价格与默认模型 ❌ |
| 5 | Prompt 管理 | [prompt-plan.md](./prompt-plan.md) | `pages/prompt/*` | CRUD + 发布/回滚 ✅；变量渲染测试 ❌ |
| 6 | 知识库管理 | [knowledge-plan.md](./knowledge-plan.md) | `pages/knowledge/*` | CRUD + 文档/分段/检索测试 ✅；本地化向量检索、重新索引 ❌ |
| 7 | 工具管理 | [tool-plan.md](./tool-plan.md) | `pages/tool/*` | CRUD + 启停/测试 ✅；调用日志 ❌ |
| 8 | 对话日志 | [conversation-plan.md](./conversation-plan.md) | `pages/conversation/*` | ❌ 全新模块（前端已 Mock） |
| 9 | 数据统计 | [analytics-plan.md](./analytics-plan.md) | `pages/analytics/*` | ❌ 全新聚合模块（前端已 Mock） |
| 10 | 数据大盘 | [dashboard-plan.md](./dashboard-plan.md) | `pages/Dashboard` | ❌ 全新聚合模块（前端已 Mock） |

模块间依赖（实现顺序约束）：

```
system(RBAC 基础设施) ──▶ 所有业务模块的 require_permission 接线
model/provider        ──▶ agent 测试、prompt 测试（需调 LLM）
prompt                ──▶ agent 测试（系统提示词可引用 Prompt 实体）
knowledge             ──▶ agent 测试（RAG 检索注入）
conversation          ──▶ agent 测试（对话记录落库）、analytics、dashboard
alert_rule(系统管理)   ──▶ dashboard（最近告警）
```

## 3. 全局约定（各计划书共同遵守）

1. **统一响应**：所有接口 HTTP 恒为 200（401/500 除外），body 为 `{"code": 200, "message": "success", "data": ...}`；业务错误 `code≠200`，`data=null`，由全局异常处理器把 `BizException` 转译。
2. **分页**：入参 `page`(≥1，默认 1)、`page_size`(默认 20，最大 100)、`keyword`（可选模糊搜索）；响应 `data: {items, total, page, page_size}`。
3. **鉴权**：受控路由一律 `Depends(get_current_user)`；权限码检查用 V2 新增依赖 `Depends(require_permission("<模块>:<资源>:<动作>"))`，超管（`is_superuser`）直接放行，未持有权限返回 `code=40301`。权限码单一事实来源：`src/core/permissions.py` 常量清单（与 PRD §12.3 一致），前端从 mock 数据同步，禁止散落硬编码。
4. **错误码分段**（各计划书在此段内定义自己的码）：

   | 段 | 模块 |
   |----|------|
   | 10000-10999 | 通用/认证/系统（含 40301 无权限） |
   | 20000-20999 | Agent |
   | 30000-30999 | 模型/供应商 |
   | 40000-40999 | Prompt |
   | 50000-50999 | 知识库 |
   | 60000-60999 | 工具 |
   | 70000-70999 | 对话日志 |
   | 80000-80999 | 数据统计 |
   | 90000-90999 | 数据大盘 |
5. **版本化实体**（Agent、Prompt）：`Xxx` 当前值 + `XxxVersion` 快照（`version` 号、`changelog`、`snapshot`、`is_current`）；发布 = 建快照 + 版本号递增；回滚 = 目标快照内容复制为当前值。
6. **审计**：用户/角色/权限的写操作（创建/更新/删除/分配）记录 `audit_log`（系统管理计划书定义表结构与写入点），其余模块 P1 再接入。
7. **落地分级**：P0 = PRD §12.6 清单（RBAC 权限下发 + 前端权限过滤 + 测试角色验收）；P1 = 各业务模块 `require_permission` 接线与聚合统计模块；各计划书「实施要点」小节单独标注。
8. **前端按钮策略**：无权限默认**隐藏**（`PermissionGuard fallback=null`）；高危操作（删除、回滚、重新索引）逐点由页面开发者选择 `fallback="disabled"`。按钮隐藏仅为防呆，安全边界在后端 `require_permission`。

## 4. 新增数据模型速览（Alembic 迁移，随 bootstrap_db 幂等执行）

| 表 | 关键列 | 所属计划书 |
|----|-------|-----------|
| `agent` | name, description, type, status, model_id, prompt_id, config(JSON: rag/tools/advanced), version, success_rate, call_count_7d, is_default | agent |
| `agent_version` | agent_id, version, changelog, snapshot(JSON), is_current, created_by | agent |
| `model` | name, model_id, provider_id, capabilities(JSON), context_length, status, input_price, output_price, call_count_7d, is_default | model |
| `provider` | name, type, endpoint, api_key, status | model |
| `prompt` | name, description, category, tags(JSON), content, variables(JSON), version, status, usage_count | prompt |
| `prompt_version` | prompt_id, version, changelog, content, variables(JSON), is_current, created_by | prompt |
| `knowledge_base` | name, description, status, embedding_model, segment_config(JSON), retrieval_config(JSON), document_count, segment_count, vector_count, storage_size | knowledge |
| `kb_document` | kb_id, file_name, file_type, size, status, segment_count, word_count, minio_path, error_msg | knowledge |
| `kb_segment` | kb_id, doc_id, seq, content, word_count, token_count, keywords(JSON), hit_count, embedding(JSON/向量) | knowledge |
| `tool` | name, description, type, status, config(JSON), function_definition(JSON), call_count_7d, success_rate, avg_latency | tool |
| `tool_call_log` | tool_id, input(JSON), result(JSON), success, latency_ms, error, created_at | tool |
| `conversation` | agent_id, agent_name, session_key, turn_count, total_tokens, total_cost, satisfaction, started_at | conversation |
| `conversation_message` | conversation_id, seq, role, content, tokens_in, tokens_out, created_at | conversation |
| `conversation_trace_step` | conversation_id, message_id, seq, step, input_tokens, output_tokens, detail(JSON) | conversation |
| `alert_rule` | name, metric, operator, threshold, duration, status | system |
| `audit_log` | user_id, action, module, target_id, detail, ip, created_at | system |

> 注：`users`/`roles`/`permissions` 及关联表已存在（V1）。analytics/dashboard 不新增表，纯聚合查询（V3 再落 `usage_stat` 等统计表）。

## 5. 计划书阅读指引

每个模块计划书结构统一：

1. **概要设计**：模块职责、涉及页面/路由、依赖、用例清单；
2. **详细设计**：每个用例一节 —— 前置条件与权限码、接口（方法/路径/请求/响应字段）、业务规则（编号化，供验收逐条勾）、**序列图**（mermaid，`autonumber` 编号）；
3. **错误码表**、**实施要点**（新建/修改文件清单、迁移与种子、验收标准）。

各计划书中的权限码与 PRD §12.3 清单逐字一致；字段命名全链路 snake_case。
