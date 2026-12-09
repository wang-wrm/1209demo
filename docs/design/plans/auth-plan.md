# 认证模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §3.5、§12.4 ｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：登录认证（账号 + 密码 + 图形验证码三要素）、JWT 会话、验证码生成与一次性校验。PRD 判定本模块**已实现，V2 无结构变更**；本计划书是回归基线 + V2 登录链路（登录后拉取权限码）的定义。

**涉及页面/路由**：`/login`（Login）、`/profile`（Profile，无需权限码）、`/settings`（Settings，无需权限码）。

**依赖**：user 模块（`users` 表）、缓存（fakeredis/Redis，验证码存储，TTL 5 分钟）。被依赖方：全平台所有受控页面（`AuthGuard` + JWT）。

**用例清单**：

| 用例 | 说明 | 权限 |
|------|------|------|
| C1 获取图形验证码 | 生成 4 位随机码 + base64 图片 + key，存缓存 5 分钟 | 匿名 |
| C2 用户登录 | 验证码 + 账号 + 密码三要素校验，签发 JWT（HS256，30 分钟） | 匿名 |
| C3 校验验证码（内部） | 校验并**立即删除** key（一次性消费） | 内部调用 |
| C4 拉取当前用户 | `GET /users/me`（含权限摘要，见 system 计划书） | 已登录 |
| C5 退出登录 | 前端清除本地 token（JWT 30 分钟自然过期） | 已登录 |
| C6 会话守卫（前端） | 未登录/401 → `/login`；登录成功 → 拉权限码 → 进入 `/` | — |

## 2. 详细设计

### C1 获取图形验证码

- 接口：`GET /api/v1/captcha`（匿名）
- 响应：`data: { key: string, image: string(base64 data-uri), expires_in: 300 }`
- 规则：
  - R1-1：4 位随机字符（字母数字混合，避开易混淆字符 `0O1lI`）；
  - R1-2：缓存 key `captcha:{uuid}`，value 为验证码，TTL 300s；同一 key 未消费前重复请求返回同一图片；
  - R1-3：Pillow 生成 200×80 图片，带随机干扰线/点。

### C2 用户登录（V2 完整链路核心）

- 接口：`POST /api/v1/auth/login`（匿名）
- 请求体：`{ username, password, captcha_key, captcha_code }`
- 响应：`data: { token: string, expires_in: 1800, user: UserRead }`
- 规则：
  - R2-1：**先验证验证码**——不存在/已过期/已消费 → `code=10001`；正确则立即删除（一次性，旧码不可复用，对应 PRD DoD #2）；
  - R2-2：bcrypt 校验密码；失败 → `code=10002`（不区分「用户不存在/密码错误」）；
  - R2-3：`is_active=false` → `code=10003` 账号已被禁用；
  - R2-4：成功签发 JWT（payload `sub=user_id`，`exp=now+30min`，HS256），更新 `users.last_login`；
  - R2-5：验证码校验失败不引入业务重试次数限制（防爆破 + 告警联动留待 V3）。

### C3 校验验证码（内部服务）

- 接口：`captcha_service.verify(key: str, code: str) -> bool`
- 规则：
  - R3-1：读取后**立即** `delete(key)`，无论匹配与否（防重放）；
  - R3-2：大小写不敏感比较（图片展示大写时允许小写输入）。

### C4 拉取当前用户

- 接口：`GET /api/v1/users/me`，`Depends(get_current_user)`
- 响应：`data: UserRead`（username、email、is_superuser、roles[]）
- V2 增强：附带 `permissions: string[]` 摘要（PRD §12.4「可选增强」），减少登录态刷新时的一次往返；与 system 计划书 `GET /users/me/permissions` 同源，取值一致。

### C5 退出登录

- 前端：`authService.logout()` → `tokenStorage.remove()` → 跳 `/login`。
- 无后端注销接口：JWT 无状态，30 分钟自然失效（V2 已知限制；V3 可引入 token 黑名单 + 审计）。

### C6 会话守卫（前端链路）

- 规则：
  - R6-1：`AuthGuard` 未登录 → `/login`（V1 已实现，回归）；
  - R6-2：任意受控接口返回 401 → `tokenStorage.remove()` + 跳 `/login`，重新登录后自动重拉权限码；
  - R6-3：登录成功后**必须**调用 `GET /users/me/permissions` 并写入 `usePermissions` Context（见 system 计划书 C2），再进入 `/`。

**登录时序（V2 完整链路，对应 PRD §12.4）**：

```mermaid
sequenceDiagram
  autonumber
  participant U as 用户
  participant L as 登录页
  participant B as 后端 /auth /captcha
  participant P as 权限服务 /users/me/permissions
  U->>L: 输入账号/密码
  L->>B: GET /captcha
  B-->>L: { key, image(base64) }
  U->>L: 输入验证码 + 提交
  L->>B: POST /auth/login {username,password,captcha_key,captcha_code}
  B->>B: 校验验证码(删除key) → bcrypt 校验密码
  B-->>L: { token, user }
  L->>L: tokenStorage.set(token)
  L->>P: GET /users/me/permissions (Bearer token)
  P-->>L: { permissions[], is_superuser }
  L->>L: 写 usePermissions Context，进入 /
  Note over L: 菜单已按权限码过滤
```

## 3. 错误码表

| code | 场景 |
|------|------|
| 10001 | 验证码不存在/已过期/已消费 |
| 10002 | 用户名或密码错误 |
| 10003 | 账号已被禁用 |
| 401 | JWT 缺失/无效/过期（HTTP 401） |

## 4. 实施要点

- **新建/修改文件**：本模块后端已实现（`src/modules/auth/`、`src/modules/captcha/`、`src/utils/jwt_utils.py`、`src/utils/password_utils.py`）；V2 仅两处改动：
  1. `src/modules/user/api.py` 的 `GET /me` 响应 schema 增加 `permissions` 摘要（与 C2 接口同源，system 计划书落地）；
  2. 前端 `services/auth.ts` 登录成功分支追加权限拉取（system 计划书 C6 落地，本处只约定触发点）。
- **迁移/种子**：无表结构变更。
- **验收标准**（PRD DoD #1、#2 回归）：未登录访问任意页跳 `/login`；登录必须通过验证码，旧验证码不可复用，5 分钟过期；超管 `admin` 登录后全菜单可见（与 V1 UI 无差异）。
