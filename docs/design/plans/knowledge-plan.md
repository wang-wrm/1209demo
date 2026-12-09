# 知识库管理模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12.3 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：RAG 知识库全流程——知识库 CRUD、文档上传/异步处理/分段、分段管理、检索测试、重新索引。后端 CRUD + 文档/分段/检索测试接口已实现（含 MinIO 上传，Docker 场景）；本计划书新增**本地化存储适配层**与**零外部依赖的向量检索**（embedding 默认用可切换的本地模型/哈希兜底实现，保证 SQLite 零安装可跑）。

**涉及页面/路由**：`/knowledge`、`/knowledge/create`、`/knowledge/:id`、`/knowledge/:id/documents`、`/knowledge/:id/segments`、`/knowledge/:id/test`。

**依赖**：缓存（任务状态）、model 计划书 M5（embedding 能力，`capabilities` 含 `embedding` 的模型走 LLM 通道，未配置时用本地哈希 embedding 兜底）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| K1 知识库列表 | 分页 + 搜索 + 状态筛选 | `knowledge:view` |
| K2 创建知识库 | 基本信息 + embedding 模型 + 分段策略 + 检索策略 | `knowledge:create` |
| K3 详情 / 更新 / 删除 | 配置可编辑（分段/检索策略） | `knowledge:view` / `knowledge:update`* / `knowledge:delete` |
| K4 文档上传 | 多文件 → 存储适配层落盘 → 异步处理管线 | `knowledge:create` |
| K5 文档处理管线 | 解析 → 分段 → embedding → 就绪；失败可重试 | 内部（异步任务） |
| K6 检索服务 | `search(kb_ids, query, top_k, score)`（同步接口 + 供 agent 计划书 A7 调用的内部服务） | `knowledge:view` |
| K7 分段管理 | 分页查询 / 按文档查询 / 编辑 / 删除 | `knowledge:view` / `knowledge:update`* |
| K8 检索测试 | `/knowledge-bases/{id}/retrieval-test` | `knowledge:view` |
| K9 重新索引 | 全库重建 embedding（高危） | `knowledge:reindex` |

> \* PRD §12.3 `knowledge:*` 清单为 `view/create/delete/reindex`，未含 `knowledge:update`；配置/分段编辑按本计划书裁量挂 `knowledge:create`（持有创建权即可维护），如需独立管控可后续在 `init_data` 增补码（同 prompt 计划书 R7-1 模式）。

## 2. 详细设计

### K1 知识库列表

- 接口：`GET /api/v1/knowledge-bases/search`，query：page, page_size, keyword, status?
- 响应：`PageResult<KnowledgeBaseRead>`：`id, name, description, status, embedding_model, document_count, segment_count, vector_count, storage_size, segment_config, retrieval_config, created_at`
- 规则：R1-1 `status` ∈ {ready, indexing, error, empty}；`document_count` 等计数列在管线完成事务内维护（冗余列 + 事务一致性）。

### K2 创建知识库

- 接口：`POST /api/v1/knowledge-bases`，`knowledge:create`
- 请求体：`{ name, description, embedding_model, segment_config: {strategy: fixed|semantic, chunk_size: 500, chunk_overlap: 50}, retrieval_config: {mode: vector|hybrid, top_k: 5, score_threshold: 0.3} }`
- 规则：
  - R2-1：`name` 唯一 → 重复 `code=50001`；
  - R2-2：新建即 `status=empty`；`embedding_model` 为空时用**本地哈希 embedding**（维度 384，确定性，零依赖——本地开发默认；配置了 embedding 模型后走 M5 通道）；
  - R2-3：`segment_config` 校验范围：`chunk_size ∈ [50, 2000]`、`chunk_overlap ∈ [0, 200]` 且 `overlap < chunk_size` → 非法 `code=50002`。

### K3 详情 / 更新 / 删除

- 接口：`GET /knowledge-bases/{id}`、`PUT /knowledge-bases/{id}`（基本信息，挂 `knowledge:create`）、`PUT /knowledge-bases/{id}/config`（分段/检索策略，挂 `knowledge:create`）、`DELETE /knowledge-bases/{id}`（`knowledge:delete`）
- 规则：
  - R3-1：改 `segment_config` 不立即生效，标记 `status=indexing` 待重建（需 K9 或下次文档处理生效）——避免策略与已建向量不一致；
  - R3-2：删除级联：文档、分段、向量、存储文件（适配层），硬删除；
  - R3-3：存在 `agent.config.rag.kb_ids` 引用的库删除不阻塞（agent 侧检索时按「库不存在跳过」容错，agent 计划书 R7-1）。

### K4 文档上传

- 接口：`POST /knowledge-bases/{kb_id}/documents`（`multipart/form-data`，多文件），`knowledge:create`
- 响应：`data: DocumentRead[]`（status=`pending`）
- 规则：
  - R4-1：支持 pdf/docx/md/txt/html/csv；单文件 ≤ 50MB → 超限 `code=50003`；
  - R4-2：**存储适配层** `FileStorage` 接口（`save(kb_id, filename, stream) -> object_key` / `delete(object_key)`）：本地默认实现 `LocalFileStorage`（`./uploads/`，与 SQLite 零安装一致）；Docker 场景实现 `MinIOStorage`（现有 MinIO 客户端），按 `settings.STORAGE_BACKEND` 切换——既有 MinIO 上传代码归位到该实现；
  - R4-3：同库同文件名 → 覆盖旧文档（旧的分段级联重建）；
  - R4-4：上传成功即返回 `pending` 列表，处理走 K5 异步管线，前端轮询文档状态（P1 升级 WebSocket 推送）。

### K5 文档处理管线（异步任务）

- 管线：`pending → processing → completed | failed`
- 规则：
  - R5-1：管线步骤：解析（pdf/docx 用 python-docx/pypdf，md/txt/html/csv 直接解析）→ 按 `segment_config` 分段（fixed：按 chunk_size 滑动窗口 + overlap；semantic：段落边界优先，超限再切）→ embedding（K2 R2-2 策略）→ 写 `kb_segment`（含 `embedding` 列）→ 更新库计数 + `status=ready`；
  - R5-2：本地执行模型：后台任务队列（进程内 `asyncio` worker + SQLite `kb_document.status` 为任务事实源，重启后 `processing` 超 10 分钟的文档自动重新入队——幂等重建）；**不引入 Celery/消息中间件**（零安装约束）；
  - R5-3：失败写 `error_msg`，`status=failed`；`kb.status` 若全失败置 `error`；
  - R5-4：重试（K8 之外）：`POST /knowledge-bases/{kb_id}/documents/{doc_id}/retry`（`knowledge:create`）——重置 `pending` 重新入队，仅 `failed` 状态可重试 → 否则 `code=50004`。

### K6 检索服务（本模块核心接口 + 内部服务）

- 内部契约（agent 计划书 A7 消费）：`kb_service.search(kb_ids: list[int], query: str, top_k: int = 5, score_threshold: float = 0.3) -> list[RetrievalResult]`；`RetrievalResult = { kb_id, segment_id, content, score, source_file }`
- 规则：
  - R6-1：向量模式——query embedding 与 `kb_segment.embedding` 余弦相似度 top_k（本地库规模下全量扫描 + 内存排序即可，无需 pgvector）；
  - R6-2：hybrid 模式——向量分 0.7 + 关键词命中分 0.3（分段 `keywords` 列 + `INSTR(content, keyword)`）线性加权；
  - R6-3：`score < score_threshold` 过滤；命中 0 条返回空列表（上游容错，agent 计划书 R7-1）；
  - R6-4：命中分段 `hit_count + 1`（异步批写，不阻塞检索响应）。

### K7 分段管理

- 接口：`GET /knowledge-bases/{kb_id}/segments`（query: document_id?, page, page_size）、`GET /knowledge-bases/{kb_id}/documents/{doc_id}/segments`、`PUT .../segments/{seg_id}`（编辑 content，标记需重 embedding）、`DELETE .../segments/{seg_id}`
- 规则：R7-1 编辑分段内容后该分段 embedding 置空，`status=indexing` 待 K9/K5 重建；R7-2 删除分段级联清向量。

### K8 检索测试

- 接口：`POST /knowledge-bases/{kb_id}/retrieval-test`，body `{ query, top_k?, score_threshold? }`，`knowledge:view`
- 响应：`data: { results: RetrievalResult[], latency_ms }`（覆盖 K6 全部模式）
- 规则：R8-1 库 `status=error` → `code=50005` 提示先修复/重建。

### K9 重新索引（高危）

- 接口：`POST /knowledge-bases/{kb_id}/reindex`，`knowledge:reindex`
- 规则：
  - R9-1：`kb.status` 置 `indexing`；全部文档重新走 K5 管线（全量重建 embedding + 计数清零重算）；
  - R9-2：进行中再触发 → `code=50006`（幂等拒绝）；
  - R9-3：完成回 `ready`，失败回 `error`；前端按钮 `PermissionGuard fallback="disabled"`（全局约定 #8）。

## 3. 序列图

### 3.1 文档上传与异步处理（K4/K5）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 knowledge:create)
  participant FE as 文档管理页
  participant API as Knowledge API
  participant FS as FileStorage(本地/MinIO)
  participant DB as kb_document
  participant W as 后台 worker
  participant EMB as embedding(本地哈希 或 M5)
  U->>FE: 选择 3 个文件上传
  FE->>API: POST /knowledge-bases/{kb_id}/documents (multipart)
  API->>FS: save(kb_id, 文件流) × 3
  FS-->>API: object_key × 3
  API->>DB: 插入 3 条 pending；入队(顺序执行)
  API-->>FE: DocumentRead[status=pending]
  loop 每个文档
    W->>DB: pending→processing
    W->>FS: 读回文件
    W->>W: 解析 → 按 segment_config 分段
    W->>EMB: 批量 embedding
    EMB-->>W: 向量
    W->>DB: 写 kb_segment(含 embedding)；processing→completed；库计数+1
  end
  W->>DB: kb.status=ready
  FE->>API: 轮询 GET /documents(状态刷新)
  API-->>FE: 展示 completed/failed
  Note over W: 崩溃恢复：重启后 processing 超10min 自动重新入队(R5-2)
```

### 3.2 检索测试与被 Agent 测试复用（K8/K6）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户
  participant FE as 检索测试页
  participant API as Knowledge API
  participant KB as kb_service.search
  participant SEG as kb_segment
  U->>FE: 输入 query，top_k=5，阈值0.3
  FE->>API: POST /knowledge-bases/{id}/retrieval-test
  API->>API: require_permission("knowledge:view")
  API->>KB: search([kb_id], query, top_k, 0.3, mode=retrieval_config.mode)
  KB->>SEG: 全量取该库分段 embedding + 关键词列
  KB->>KB: 余弦相似度(或向量0.7+关键词0.3) → top_k → 阈值过滤
  KB-->>API: RetrievalResult[]
  API-->>FE: { results, latency_ms }
  FE-->>U: 命中片段列表(来源文件+得分)
  Note over KB: 同一 search() 被 Agent 测试对话(A7)直接调用，命中片段注入 Prompt
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 50001 | 知识库名称已存在 |
| 50002 | 分段策略参数非法 |
| 50003 | 文件超限/类型不支持 |
| 50004 | 文档非 failed 状态不可重试 |
| 50005 | 库处于 error 状态不可检索 |
| 50006 | 重新索引进行中 |

## 5. 实施要点

- 已实现：知识库/文档/分段 CRUD + 检索测试骨架（含 MinIO 上传，归位为 `MinIOStorage` 实现）。
- 新增：
  1. `FileStorage` 适配层 + `LocalFileStorage` 默认实现（P0，本地零安装可跑通上传/检索全链路）；
  2. 异步处理 worker（进程内 + 崩溃恢复规则 R5-2，P0）；
  3. 本地哈希 embedding 兜底 + 向量/hybrid 检索（K6，P0——agent 测试对话依赖）；
  4. 重新索引（K9，P1）；分段编辑触发重建（K7 R7-1）；
  5. 全路由 `require_permission` 接线（P1）；
  6. 迁移：`kb_segment.embedding`（JSON 向量）、`kb_document.error_msg`、`kb_document.minio_path` 归一为 `object_key`。
- 验收：本地（无 Docker）完成 上传 → 处理 → 检索测试 → Agent 测试对话注入片段 全链路；hybrid 模式权重可调；重新索引幂等拒绝。
