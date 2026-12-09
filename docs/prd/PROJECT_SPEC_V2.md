# 辰光Agent平台 — V2 产品需求文档（PRD）

> 版本：V2 ｜ 基线：`docs/PROJECT_SPEC.md`（下称 V1）
> 编写日期：2026-12-09
> 范围：V1 全量内容 + **RBAC 模块（认证与授权）** 增量。V1 未覆盖的模块保持 V1 原文约定，本文只做必要修订与状态更新。

---

## 〇、V2 相对 V1 的变更摘要

| # | 变更 | 影响文档节 |
|---|------|-----------|
| 1 | 新增 RBAC 模块完整定义：验证码登录认证 + 菜单过滤 + 按钮级权限控制 | 新增 §12 |
| 2 | 数据库从「MySQL/Redis」修订为「SQLite + fakeredis 本地零安装，Docker 可选」 | §1、§3.7、§7 |
| 3 | 后端模块清单更新：agent/model/prompt/knowledge/tool 已实现（V1 标记为待实现） | §1、§3.2 |
| 4 | 新增一键启动脚本 `start.bat` + `wait_ready.py` + 部署说明 | §7、§12 |
| 5 | 权限单一事实来源确定为**后端权限表 + `/users/me/permissions` 接口**（方案A） | §12.4 |
| 6 | 无权限按钮默认策略：**隐藏**（非置灰）；菜单按权限码过滤 | §12.5 |

---

## 一、项目概述（V2 修订）

辰光Agent平台是一个**企业级AI Agent管理平台**，提供 Agent 全生命周期管理、知识库(RAG)管理、Prompt 工程、模型管理、工具编排、对话日志分析、RBAC 权限管理等能力。

架构（V2 修订）：
- 后端：Python 3.13 + FastAPI（异步），`src/`
- 前端：React 19 + TypeScript + Vite，`app/`
- **数据库：SQLite（本地文件 `chenguang.db`，aiosqlite 异步驱动，零安装零部署）**；Docker 提供可选 MySQL/Redis/MinIO
- **缓存：fakeredis（内存实现，接口兼容 Redis 异步客户端）**；生产可切换 Redis
- 迁移：Alembic（`bootstrap_db.py` 负责建库/升级/损坏重建）

开发状态（V2 修订）：

| 层 | 状态 |
|---|---|
| 后端 — RBAC（用户/角色/权限/认证/验证码） | ✅ 已实现（登录认证 + 验证码） |
| 后端 — 权限下发接口 `/users/me/permissions` | ❌ **V2 新增，待实现** |
| 后端 — Agent/模型/Prompt/知识库/工具 | ✅ 基础 CRUD 已实现（含知识库 MinIO 上传） |
| 前端 — 全部页面 UI + Mock | ✅ 已实现 |
| 前端 — RBAC 菜单过滤 + 按钮级控制 | ❌ **V2 新增，待实现**（§12.5） |

---

## 二、目录结构

V1 §二 有效，V2 追加：

```
├── start.bat                    # 一键启动（GBK + CRLF，勿改编码）
├── bootstrap_db.py              # 数据库初始化/迁移/损坏重建（幂等）
├── init_data.py                 # 演示数据（幂等，admin/123456）
├── wait_ready.py                # 前后端就绪轮询（前端按 127.0.0.1→localhost 探测）
├── docs/deployment/项目启动说明书.md
└── docs/prd/PROJECT_SPEC_V2.md  # 本文档
```

前端 V2 追加结构：

```
app/src/
├── components/PermissionGuard.tsx   # 按钮/区块级权限包裹组件（V2 新增）
├── hooks/usePermissions.ts          # 权限码状态 + 刷新（V2 新增）
└── services/
    ├── permission.ts                # 权限服务（菜单/按钮码清单，V2 新增）
    └── auth.ts                      # 扩展：登录后拉取权限码（V2 修订）
```

---

## 三、后端架构（V2 修订点）

### 3.1 API 路由（V2 新增）

| 前缀 | 模块 | 新增接口 |
|------|------|---------|
| `/api/v1/users` | 用户 | **`GET /me/permissions`** → 当前登录用户的全部权限码列表 |
| `/api/v1/permissions` | 权限 | （V1 已有 CRUD，无变更） |

### 3.7 配置管理（V2 修订）

本地开发默认配置（`core/config.py`，已固化，无需 `.env` 即可运行）：
- `DATABASE_URL = sqlite+aiosqlite:///./chenguang.db`
- 缓存：fakeredis 内存实现（接口与 `redis.asyncio` 一致）
- `.env` 仅在生产/Docker 场景覆盖（MySQL + Redis + MinIO）

### 3.5 认证机制（V2 确认，已实现）

- 登录：`POST /api/v1/auth/login`（username + password(bcrypt) + captcha_key + captcha_code）→ JWT（HS256，30 分钟）
- 验证码：`GET /api/v1/captcha` → 4 位随机码 + base64 图片 + key，存储于缓存（fakeredis/Redis），5 分钟过期
- 鉴权：`Depends(get_current_user)` 解析 Bearer token，`user.roles` 经 `lazy="selectin"` 立即加载

---

## 四、前端架构（V2 修订点）

V1 §四 有效。V2 追加：

- **权限数据流**：`usePermissions` hook 在登录成功后调用 `GET /users/me/permissions`，将权限码存入 React Context；页面/组件通过 `usePermission()` 读取。
- **Mock 模式兼容**：`VITE_USE_MOCK=true` 时，Mock 认证服务返回一份全量权限码（`*:*`），保证开发期 UI 完整可见。
- **401 处理沿用 V1**：token 过期自动跳登录，重新登录后自动重拉权限码。

---

## 五～十一、数据模型速查 / 开发约定 / 环境搭建 / 依赖清单 / 待实现功能 / API 接口规范 / 设计文档索引

V1 原文有效，V2 修订如下：

1. **§七 环境搭建**：改为「双击 `start.bat` 一键启动」为默认路径（详见 `docs/deployment/项目启动说明书.md`）；`conda`/手动 `pip`/`npm` 步骤降级为可选。
2. **§八 依赖清单**：新增 `aiosqlite`（SQLite 异步驱动）、`fakeredis`（本地缓存）；`asyncmy`/`redis` 标注为「仅 Docker/生产场景」。
3. **§九 待实现功能清单** 追加 V2 RBAC 专项（§12.6 实现清单）；V1 中 Agent/模型/Prompt/知识库/工具/对话/统计等后端模块保留原状态描述。

---

## 十二、RBAC 模块（V2 新增核心章节）

### 12.1 目标与非目标

**目标**
- G1 登录必须通过「账号 + 密码 + 图形验证码」三要素校验
- G2 登录后，左侧导航菜单按当前用户权限动态过滤（无权限的菜单项不可见）
- G3 页面内操作按钮（新增/编辑/删除/发布/测试等）按权限码做按钮级控制
- G4 权限单一事实来源为后端 `permissions` 表，管理端调整角色权限后，用户下次请求即生效（无需改代码）

**非目标（V2 不做）**
- 数据行级权限（同一列表按用户过滤记录）——留待 V3
- 菜单排序/名称可配置化（采用方案A，菜单结构由前端代码定义，权限码只做显隐控制）
- 多租户 / API Key 级权限（§九 中 API Key 管理保持独立特性）

**反向目标（做成即失败）**
- 超管（`is_superuser`）看到的功能面与现状不一致
- 前端硬编码 if/else 判断角色名（必须走权限码，禁止 `role === 'admin'` 式判断）

### 12.2 数据模型（已实现，无结构变更）

```
Users ──M:N──> Roles ──M:N──> Permissions
        user_roles     role_permissions
```

- `permissions.code` 是授权判定的唯一键，格式 **`模块:资源:动作`**
- 内置动作约定：`view` / `create` / `update` / `delete` / `test` / `publish` / `rollback` / `export` / `assign`（分配角色/权限）/ `reindex`

### 12.3 权限码命名与映射（V2 核心定义）

规则：`<模块>:<资源>:<动作>`，与前端路由/按钮一一对应。完整清单：

| 权限码 | 控制对象 | 前端位置 |
|--------|---------|---------|
| `dashboard:view` | 工作台菜单 | 侧边栏-工作台 |
| `agent:view` | Agent 列表菜单 | 侧边栏-Agent管理 |
| `agent:create` | 创建 Agent 按钮 | 列表页「新建」按钮、创建页提交 |
| `agent:update` | 编辑按钮 | 列表行「编辑」、详情页「编辑」 |
| `agent:delete` | 删除按钮 | 列表行/详情「删除」 |
| `agent:test` | 测试对话按钮 | 详情/测试页「开始测试」 |
| `agent:publish` | 发布按钮 | 版本页「发布」 |
| `agent:rollback` | 回滚按钮 | 版本页「回滚」 |
| `model:view` / `model:create` / `model:update` / `model:delete` | 模型菜单 + CRUD 按钮 | 模型管理页 |
| `provider:view` / `provider:create` / `provider:update` / `provider:delete` | 供应商菜单 + 按钮 | 供应商页 |
| `prompt:view` / `prompt:create` / `prompt:update` / `prompt:delete` / `prompt:publish` | Prompt 菜单 + 按钮 + 版本页发布 | Prompt 管理页 |
| `knowledge:view` / `knowledge:create` / `knowledge:delete` / `knowledge:reindex` | 知识库菜单 + 按钮 + 重新索引 | 知识库页 |
| `tool:view` / `tool:create` / `tool:update` / `tool:delete` / `tool:test` | 工具菜单 + 按钮 + 测试 | 工具管理页 |
| `conversation:view` / `conversation:export` | 对话日志菜单 + 导出 | 对话日志页 |
| `analytics:view` | 数据统计菜单 | 数据大盘 |
| `system:user:view/create/update/delete/assign` | 用户管理菜单 + 行操作 + 分配角色 | 系统管理-用户 |
| `system:role:view/create/update/delete/assign` | 角色管理 + 分配权限 | 系统管理-角色 |
| `system:permission:view/create/update/delete` | 权限管理 | 系统管理-权限 |
| `system:apikey:*` / `system:audit:view` / `system:alert:*` / `system:settings:view/update` | 系统管理其余子页 | 对应页面 |

**约定**
- 每个「`X:create`」隐含「`X:view`」（管理端分配权限时勾选 create 自动带出 view，由前端 UI 引导，后端存储仍为显式列表）。
- `profile` / `settings`（个人页）与登录页无需权限码，任何已登录用户可见。
- **超管**：`is_superuser=True` 的用户在接口层返回全量权限码（含 `*` 通配），前端对 `*` 判定为拥有任意权限。

### 12.4 接口设计（方案A：后端下发权限码列表）

**选型说明（已定稿）**
- **方案A（采用）：后端下发权限码列表**。新增 `GET /api/v1/users/me/permissions`。菜单与按钮由前端代码按码过滤，权限表为唯一事实来源。改动最小、无菜单映射表维护成本。
- 方案B（放弃）：后端下发菜单树。控制力更强但需在代码中重复维护 30+ 路由的菜单映射，管理成本高。
- 方案C（放弃）：角色枚举判断（前端写死 admin/ops 分支）。不可扩展，禁止。

**`GET /api/v1/users/me/permissions`**
```json
// 响应（ResponseSchema 包裹）
{
  "code": 200,
  "message": "success",
  "data": {
    "permissions": ["agent:view", "agent:create", "system:user:view", "..."],
    "is_superuser": false
  }
}
```
- 鉴权：`Depends(get_current_user)`
- 逻辑：`user.is_superuser` → 返回 `["*"]` + `is_superuser=true`；否则查询 `User.roles[].permissions[].code` 去重
- 角色无权限/用户未分配角色 → 空数组（前端仅剩个人页）

**`GET /api/v1/users/me` 修订**：响应中附带 `permissions` 摘要（code 列表），减少登录态刷新时的一次往返（可选增强，不阻塞）。

**登录时序（V2 完整链路）**
```
登录页 → GET /captcha → POST /auth/login
       → 成功: 存 JWT
       → GET /users/me/permissions → 存权限码(Context)
       → 进入 /（菜单已按码过滤）
```

### 12.5 前端实现设计

**1) 权限 Context（`usePermissions`）**
- `PermissionProvider` 挂载于 `AuthGuard` 内部；`isLoggedIn()` 且权限码为空时自动拉取
- 暴露 `hasPermission(code: string): boolean`；`*` 通配；未知权限码 → false
- 管理端执行「分配角色/分配权限」后调用 `refreshPermissions()`（仅超管/`system:user:assign` 持有者触发，避免跨用户缓存污染——**当前用户自己的权限变化只能重新登录生效**，此为 V2 已知限制）

**2) 菜单过滤（`DashboardLayout.tsx`）**
- 侧边栏导航数据源中每项挂载 `permKey`（如 Agent 管理 → `agent:view`）
- 渲染时 `navItems.filter(item => !item.permKey || hasPermission(item.permKey))`
- 子菜单（系统管理）：子项各自带 `permKey`；子项全部被过滤后父菜单隐藏
- 路由层：`/agents` 等页面路由**同步**挂 `permKey`，无权限直接访问 URL 时重定向到 `/`（404 语义：无权限页）

**3) 按钮级控制（`PermissionGuard` 组件）**
```tsx
<PermissionGuard code="agent:delete" fallback={null}>
  <Button onClick={handleDelete}>删除</Button>
</PermissionGuard>
```
- `fallback=null`（默认）：无权限时**不渲染**（隐藏策略）
- `fallback="disabled"`：无权限时渲染禁用按钮 + tooltip「无操作权限」（V2 提供该模式，默认隐藏；高危操作可逐点选择置灰，由页面开发者决定）
- 按钮包裹是**纯前端防呆**；真正的安全边界在后端 API 层（见 §12.7）

**4) Mock 模式**
- `mock/auth.ts` 登录成功返回全量权限码 `["*"]`，Mock 态 UI 无差异
- `VITE_USE_MOCK=false` 时走真实接口，行为与 §12.4 一致

### 12.6 实现清单（供排期）

**后端（P0）**
1. `permission` 服务方法：`list_user_permission_codes(user_id)`（含超管通配逻辑）
2. `user/api.py`：`GET /me/permissions` 路由
3. `init_data.py`：为现有角色（管理员/普通用户）补齐 §12.3 全量权限码种子数据
4. Alembic 迁移：无表结构变更，仅数据种子（随 bootstrap_db 幂等执行）

**前端（P0）**
5. `services/permission.ts` + `hooks/usePermissions.ts` + `components/PermissionGuard.tsx`
6. `auth.ts` 登录成功后拉取权限码；`App.tsx` 挂 `PermissionProvider`
7. `DashboardLayout.tsx` 菜单 `permKey` 过滤 + 子菜单联动
8. `App.tsx` 路由级守卫（无权限重定向 `/`）
9. 各模块页面按钮接入 `PermissionGuard`（按 §12.3 表逐页替换）
10. 系统管理页「分配角色/权限」操作后触发权限刷新（仅限自身影响场景）

**测试（P0）**
11. 后端 pytest：`/me/permissions` 三态（超管 / 普通角色 / 无角色）
12. 前端手工验收：普通用户登录 → 菜单仅剩授权项 → 隐藏按钮不渲染 → 直接敲 URL 被重定向

### 12.7 安全边界声明

- 菜单/按钮隐藏 ≠ 鉴权。所有受控资源对应的 API 端点，V2 起后端在路由层追加 `Depends(require_permission("code"))` 依赖（P1，紧随 P0 落地），未持有权限码返回 `code=403` 业务错误
- 超管绕过：`require_permission` 内先查 `is_superuser` 直接放行
- 权限码常量前后端共用一份清单（后端 `src/core/permissions.py` 为源，前端从 mock 数据同步），禁止散落硬编码

### 12.8 验收标准（DoD）

| # | 标准 |
|---|------|
| 1 | 未登录访问任意页面 → 跳 `/login`（V1 已有，回归） |
| 2 | 登录必须通过验证码（旧验证码不可复用，5 分钟过期，回归） |
| 3 | 新建「测试角色」仅授予 `agent:view` + `agent:delete`，用该角色用户登录：侧边栏仅 Agent 菜单可见；Agent 列表页仅「删除」按钮渲染，无「新建/编辑/测试/发布」 |
| 4 | 该用户直接访问 `http://localhost:5173/models` → 重定向回 `/` |
| 5 | `admin`（超管）登录：全菜单可见、全部按钮渲染，与 V1 UI 无差异 |
| 6 | 管理端把「测试角色」的 `agent:delete` 取消后，该用户**重新登录**，删除按钮消失 |
| 7 | 后端 pytest §12.6-11 通过；`npm run lint` 通过 |

---

## 十三、V2 变更记录

| 日期 | 内容 |
|------|------|
| 2026-12-09 | V2 发布：RBAC 模块（认证 + 菜单过滤 + 按钮级控制）完整定义；本地化基础设施（SQLite/fakeredis/一键启动）修订；权限码命名规范与前后端实现设计定稿 |
