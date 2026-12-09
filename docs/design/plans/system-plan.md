# 系统管理（RBAC）模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12 全章 ｜ 全局约定见 [index-overview.md](./index-overview.md)
> 本计划书是 V2 的核心增量：权限码单一事实来源、`/users/me/permissions` 下发、前端菜单/按钮过滤、`require_permission` 后端安全边界。

## 1. 概要设计

**模块职责**：用户/角色/权限的 RBAC 管理与下发（方案A：后端下发权限码列表）、按钮/菜单级权限控制基础设施、审计日志、告警规则。

**涉及页面/路由**：`/system/users`、`/system/roles`、`/system/permissions`、`/system/api-keys`（P1）、`/system/audit`（P1）、`/system/alerts`（P1）、`/system/settings`（P1）。

**依赖**：auth 模块（JWT 登录态）；被**所有业务模块**依赖（`require_permission` 依赖 + 前端 `usePermissions` Context）。

**用例清单**：

| 用例 | 说明 | 权限码 | 落地 |
|------|------|-------|------|
| C1 用户管理 | 分页搜索/创建/更新/删除/分配角色 | `system:user:view/create/update/delete/assign` | 后端已实现；P1 接权限 |
| C2 角色管理 | 分页搜索/CRUD/分配权限 | `system:role:view/create/update/delete/assign` | 后端已实现；P1 接权限 |
| C3 权限管理 | 分页搜索/CRUD（code 不可改） | `system:permission:view/create/update/delete` | 后端已实现；P1 接权限 |
| C4 权限码下发 | `GET /users/me/permissions`（V2 核心，超管返回 `["*"]`） | 登录态 | **P0 新增** |
| C5 前端权限数据流 | `usePermissions` Context、菜单 `permKey` 过滤、`PermissionGuard` 按钮、路由级守卫 | — | **P0 新增** |
| C6 后端权限依赖 | `require_permission(code)`，超管放行，缺权限 `code=40301` | — | **P1**（紧随 P0） |
| C7 审计日志 | 写操作记录 `audit_log`；`GET /system/audit/search` | `system:audit:view` | P1 |
| C8 告警规则 | `alert_rule` CRUD + 启用/禁用 | `system:alert:view/update` | P1（dashboard 计划书写入告警事件消费方） |
| C9 API Key 管理 | `system:apikey:*` | 独立特性 | P2（V3 范围，本计划书仅预留码段） |

## 2. 详细设计

### C1 用户管理

- 接口（前缀 `/api/v1/users`）：
  | 方法/路径 | 请求 | 响应 data | 权限码 |
  |---|---|---|---|
  | GET `/search` | query: page, page_size, keyword | `PageResult<UserRead>` | `system:user:view` |
  | POST `` | `{username, name, email, password, role_ids[]}` | `UserRead` | `system:user:create` |
  | PUT `/{id}` | `{name, email, is_active, password?}` | `UserRead` | `system:user:update` |
  | DELETE `/{id}` | — | null | `system:user:delete` |
  | PUT `/{id}/roles` | `{role_ids[]}`（全量覆盖） | `UserRead` | `system:user:assign` |
  | GET `/{id}/roles` | — | `RoleRead[]` | `system:user:view` |
  | GET `/me` | — | `UserRead` + `permissions[]` 摘要 | 登录态 |
- 规则：
  - R1-1：username 全局唯一（含软删保留），重复 → `code=10101`；
  - R1-2：密码 bcrypt 存储；`password` 字段为空表示不修改；
  - R1-3：**不可删除/禁用自己** → `code=10102`；超管账号不可被取消 `is_superuser`；
  - R1-4：分配角色为全量覆盖语义（`user_roles` 表先删后插）；
  - R1-5：C1 全部写操作落 `audit_log`（C7）。

### C2 角色管理

- 接口（前缀 `/api/v1/roles`）：
  | 方法/路径 | 请求 | 响应 data | 权限码 |
  |---|---|---|---|
  | GET `/search` | query: page, page_size, keyword | `PageResult<RoleRead>` | `system:role:view` |
  | GET `/` | — | `RoleRead[]`（含权限，前端分配弹窗用） | `system:role:view` |
  | POST `` | `{code, name, description}` | `RoleRead` | `system:role:create` |
  | PUT `/{id}` | `{name, description}` | `RoleRead` | `system:role:update` |
  | DELETE `/{id}` | — | null | `system:role:delete` |
  | PUT `/{id}/permissions` | `{permission_ids[]}`（全量覆盖） | `RoleRead` | `system:role:assign` |
- 规则：
  - R2-1：code 唯一且创建后不可改；内置角色（`admin`/`user`，`is_system=true`）不可删除 → `code=10201`；
  - R2-2：删除角色前校验无用户占用（`user_roles` 非空）→ `code=10202`；
  - R2-3：分配权限为全量覆盖；管理端在勾选 `X:create` 时前端 UI 自动补勾 `X:view`（PRD §12.3 约定，后端存储仍为显式列表，不做隐式推导）；
  - R2-4：**权限变更的生效边界**（PRD §12.5 已知限制）：被调整者需**重新登录**（重新拉取 C4）才看到新权限；当前用户自身在管理端触发 `refreshPermissions()` 仅在分配「角色/权限」操作后调用（仅超管或持 `system:user:assign` 者能发起，避免跨用户缓存污染）。

### C3 权限管理

- 接口（前缀 `/api/v1/permissions`）：GET `/search`、GET `/`、POST、PUT `/{id}`、DELETE `/{id}`；权限码 `system:permission:view/create/update/delete`。
- 规则：
  - R3-1：code 格式 `模块:资源:动作`，创建后**不可修改**；code 全局唯一 → 重复 `code=10301`；
  - R3-2：删除权限前级联清理 `role_permissions`；被角色引用的权限删除后，相关角色该能力即时失效；
  - R3-3：种子数据：`init_data.py` 幂等写入 PRD §12.3 全量权限码清单（管理员角色全量、普通用户角色最小集）。

### C4 权限码下发（V2 P0 核心）

- 接口：`GET /api/v1/users/me/permissions`，`Depends(get_current_user)`
- 响应（PRD §12.4 原文）：

  ```json
  {
    "code": 200, "message": "success",
    "data": { "permissions": ["agent:view", "system:user:view", "..."], "is_superuser": false }
  }
  ```
- 规则：
  - R4-1：`user.is_superuser=true` → 返回 `["*"]` + `is_superuser=true`（PRD 原文）；
  - R4-2：否则查询 `User.roles[].permissions[].code` 去重排序返回；
  - R4-3：用户未分配角色 / 角色无任何权限 → 空数组（前端仅剩个人页，PRD §12.4 原文）；
  - R4-4：`user.roles` 必须 `lazy="selectin"` 立即加载（已实现，防 N+1）；
  - R4-5：不引入本地缓存——角色权限变更在下一次请求即时生效（PRD G4）。

### C5 前端权限数据流（V2 P0）

组件契约（文件清单见 §4）：

- `usePermissions` / `PermissionProvider`：
  - R5-1：挂载于 `AuthGuard` 内部；`isLoggedIn()` 且权限码为空 → 自动调用 C4 接口；
  - R5-2：暴露 `hasPermission(code: string): boolean`——权限列表含 `*` 返回 true；含精确 code 返回 true；否则 false；未知权限码 → false；
  - R5-3：暴露 `refreshPermissions()`：仅在管理端执行「分配角色/分配权限」成功后调用（限超管/`system:user:assign` 持有者）。
- `PermissionGuard` 组件（PRD §12.5 原文签名）：

  ```tsx
  <PermissionGuard code="agent:delete" fallback={null}>
    <Button onClick={handleDelete}>删除</Button>
  </PermissionGuard>
  ```

  - R5-4：`fallback=null`（默认）无权限时**不渲染**（隐藏策略，PRD 变更摘要 #6）；`fallback="disabled"` 时渲染禁用按钮 + tooltip「无操作权限」；高危操作逐点选择由页面开发者决定。
- 菜单过滤（`DashboardLayout.tsx`）：
  - R5-5：导航项挂 `permKey`（如 Agent 管理 → `agent:view`）；渲染 `navItems.filter(item => !item.permKey || hasPermission(item.permKey))`；
  - R5-6：系统管理子菜单各自带 `permKey`，子项全被过滤则父菜单隐藏；
  - R5-7：`profile`/`settings` 与登录页无 `permKey`（任何已登录用户可见，PRD §12.3 约定）。
- 路由级守卫（`App.tsx`）：
  - R5-8：页面路由同步挂 `permKey`；无权限直接访问 URL → 重定向 `/`（404 语义：无权限页，PRD DoD #4）；
  - R5-9：**禁止 `role === 'admin'` 式硬编码判断**（PRD 反向目标），一律 `hasPermission(code)`。
- Mock 兼容（PRD §12.5-4）：`VITE_USE_MOCK=true` 时 mock 认证返回 `["*"]`，开发期 UI 全量可见。

### C6 后端权限依赖 `require_permission`（P1）

- 契约：`require_permission(code: str)` → FastAPI 依赖，挂在路由层（PRD §12.7）。
- 规则：
  - R6-1：`user.is_superuser` → 直接放行；
  - R6-2：查 `User.roles[].permissions`，含 `code` 或 `*` → 放行；否则 `BizException(code=40301, message="无操作权限")`；
  - R6-3：`*` 通配在依赖内展开匹配（与 C4 R4-1 语义一致）；
  - R6-4：各业务模块按 [index-overview](./index-overview.md) §3 表逐路由接线（PRD P1），本计划书定义机制，接线在各模块计划书执行。

### C7 审计日志（P1）

- 表：`audit_log(id, user_id, action, module, target_id, detail JSON, ip, created_at)`
- 接口：`GET /api/v1/system/audit/search`（query: page, page_size, keyword, module, action）→ `PageResult<AuditLogRead>`；权限 `system:audit:view`。
- 规则：
  - R7-1：写入点 = C1/C2/C3 全部写操作 + C6 拒绝事件（action=`permission_denied`，detail 含 code 与目标 URL）；
  - R7-2：写入与业务同事务的**失败容忍**——审计写入异常仅记 error 日志，不回滚业务操作（可用性优先）；
  - R7-3：只增不改不删（V2 不做清理任务）。

### C8 告警规则（P1）

- 表：`alert_rule(id, name, metric, operator, threshold, duration_min, status, created_at, updated_at)`；metric ∈ {error_rate, latency_p95, usage_quota, kb_build_fail}
- 接口（前缀 `/api/v1/system/alert-rules`）：GET `/search`、POST、PUT `/{id}`、POST `/{id}/toggle`；权限 `system:alert:view/update`
- 规则：R8-1 评估引擎随 analytics/dashboard 计划书落地（dashboard 计划书 D4），本处仅定义数据与 CRUD。

## 3. 序列图

### 3.1 登录 → 权限下发 → 菜单过滤（V2 P0 主链路）

```mermaid
sequenceDiagram
  autonumber
  actor U as 普通用户(测试角色: agent:view + agent:delete)
  participant LP as 登录页
  participant AP as 后端 API (auth/users)
  participant CTX as usePermissions (Context)
  participant NAV as DashboardLayout(侧边栏)
  participant PG as PermissionGuard
  U->>LP: 输入 admin 账号体系外的测试账号 + 密码 + 验证码
  LP->>AP: POST /auth/login
  AP-->>LP: { token, user }
  LP->>AP: GET /users/me/permissions
  AP->>AP: user.is_superuser? 否 → 查 User.roles[].permissions[].code 去重
  AP-->>LP: { permissions: ["agent:view","agent:delete"], is_superuser: false }
  LP->>CTX: 写入权限码，进入 /
  CTX->>NAV: hasPermission(code)
  NAV->>NAV: navItems.filter(item => !item.permKey || hasPermission(item.permKey))
  NAV-->>U: 侧边栏仅「Agent管理」可见(DoD#3)
  U->>PG: 进入 Agent 列表页，渲染操作列
  PG->>CTX: hasPermission("agent:delete") = true → 渲染删除按钮
  PG->>CTX: hasPermission("agent:create") = false → 新建按钮不渲染
```

### 3.2 无权限直接访问 URL（PRD DoD #4）

```mermaid
sequenceDiagram
  autonumber
  actor U as 测试角色用户
  participant R as 路由守卫(App.tsx)
  participant CTX as usePermissions
  participant H as 后端(纵深防御)
  U->>R: 浏览器直接输入 /models
  R->>CTX: hasPermission("model:view")
  CTX-->>R: false
  R->>R: navigate("/", { replace: true })
  R-->>U: 重定向回工作台
  Note over U,H: 若绕过前端直接调 API：
  U->>H: GET /api/v1/models (Bearer token)
  H->>H: require_permission("model:view") 未命中，is_superuser 否
  H-->>U: HTTP 200 { code: 40301, message: "无操作权限", data: null }
```

### 3.3 管理端调整角色权限后生效（PRD DoD #6，含已知限制）

```mermaid
sequenceDiagram
  autonumber
  actor AD as 超管(admin)
  participant RO as 角色管理页
  participant AP as 后端 /roles
  participant TU as 测试角色用户
  AD->>RO: 取消「测试角色」的 agent:delete
  RO->>AP: PUT /roles/{id}/permissions {permission_ids: [...(不含 agent:delete)]}
  AP->>AP: role_permissions 先删后插；写 audit_log
  AP-->>RO: RoleRead(permissions 已更新)
  RO->>RO: refreshPermissions()（当前会话为超管，重拉自身，无影响）
  Note over TU: 已知限制(PRD §12.5)：权限变更对该用户重新登录后生效
  TU->>AP: 重新登录 → GET /users/me/permissions
  AP-->>TU: { permissions: ["agent:view"] }
  Note over TU: 侧边栏/删除按钮随之消失(DoD#6)
```

## 4. 实施要点

**P0（PRD §12.6 清单 1、2、5、6、7、8、9、10）**：

- 后端：
  - `src/core/permissions.py`（新建）：全量权限码常量清单（与 PRD §12.3 逐字一致，前后端共用源）；
  - `src/modules/permission/service.py`：`list_user_permission_codes(user_id)`（含超管 `*` 通配，C4 R4-1~R4-4）；
  - `src/modules/user/api.py`：`GET /me/permissions`（C4）；`GET /me` 附权限摘要（auth 计划书 C4）；
  - `init_data.py`：补 §12.3 全量权限码种子（管理员全量 / 普通用户最小集，幂等）；
  - Alembic 迁移：无表结构变更，仅数据种子。
- 前端：
  - 新建 `services/permission.ts`（码清单 + API 方法）、`hooks/usePermissions.ts`（Context/Provider）、`components/PermissionGuard.tsx`；
  - `services/auth.ts` 登录成功分支拉权限码；`App.tsx` 挂 `PermissionProvider` + 路由 `permKey` 守卫（R5-8）；
  - `DashboardLayout.tsx` 菜单 `permKey` 过滤（R5-5/R5-6）；
  - 各模块页面按钮接 `PermissionGuard`（按 PRD §12.3 表逐页替换，各模块计划书给出逐按钮码表）；
  - 系统管理页分配操作后 `refreshPermissions()`（R5-3）。
- 测试：pytest 三态（超管 `["*"]` / 普通角色去重列表 / 无角色空数组）；手工验收 DoD #3/#4/#5/#6。

**P1（PRD §12.7）**：

- `src/core/deps.py`：`require_permission(code)`（C6）；各业务路由接线（逐模块计划书标注）；
- `system/audit`（C7）、`system/alert-rules`（C8）模块五件套 + 路由注册 + 迁移。

**验收标准**：PRD DoD 全表（#1~#7 中 RBAC 相关条目），另加：`npm run lint` 通过；`hasPermission` 单测覆盖 `*` 通配与未知码 → false。
