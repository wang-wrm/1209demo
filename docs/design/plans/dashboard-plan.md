# 数据大盘模块 — 模块计划书

> 概要设计 + 详细设计 ｜ 基线：[PROJECT_SPEC_V2](../../prd/PROJECT_SPEC_V2.md) §12.3、§九-1/§一（工作台）｜ 全局约定见 [index-overview.md](./index-overview.md)

## 1. 概要设计

**模块职责**：登录后首屏工作台——全局统计卡片、近 7 日趋势、Agent 排行、最近告警。纯聚合读侧模块，数据口径与 analytics 计划书一致（conversation 表 + agent 表 + alert_rule 事件），**不新增业务表**。

**涉及页面/路由**：`/`（Dashboard，挂 `dashboard:view`，PRD §12.3；无该权限码用户菜单隐藏，直访 URL 重定向 `/`——由 system 计划书 R5-8 兜底）。

**依赖**：analytics 计划书（口径对齐）、conversation 计划书（数据源）、system 计划书 C8（`alert_rule` 及其事件记录）。

**用例清单**：

| 用例 | 说明 | 权限码 |
|------|------|-------|
| D1 全局统计 | Agent/模型/知识库/Prompt/工具 数量 + 7 日调用/费用卡片 | `dashboard:view` |
| D2 趋势图 | 近 7 日调用量 + token 双指标 | `dashboard:view` |
| D3 Agent 排行 | 调用量 Top5 | `dashboard:view` |
| D4 最近告警 | 告警事件最近 10 条（含 alert_rule 未配置时的空态） | `dashboard:view` |

## 2. 详细设计

### D1 全局统计

- 接口：`GET /api/v1/dashboard/stats`
- 响应：

  ```json
  {
    "resources": { "agent_count": 12, "model_count": 8, "kb_count": 5, "prompt_count": 10, "tool_count": 6 },
    "recent_7d": { "call_count": 1234, "total_tokens": 560000, "total_cost": 12.34 }
  }
  ```
- 规则：
  - R1-1 资源计数 = 各表 `status` 有效记录数（Agent 计 `active+draft`，停用不计）；
  - R1-2 `recent_7d` 口径与 analytics 计划书 S1/S2 完全一致（同一 service 方法，不重复写 SQL——`analytics_service.summarize(days=7)` 直接复用）；
  - R1-3 全部可空为 0，永不出错（首装空库首屏正常渲染）。

### D2 趋势图

- 接口：`GET /api/v1/dashboard/trend?days=7`（days ∈ {7, 14, 30}，越界按 7 处理，不报错——首屏体验优先）
- 响应：`data: { daily: [{ date, call_count, tokens }] }`
- 规则：R2-1 固定补 0 日（同 analytics R1-1）；R2-2 前端图表组件在 dashboard 计划书范围外——图表库（Recharts）集成属前端任务，接口形状先行约定（前端 `api/dashboard.ts` 的 `getTrendData` 对齐此响应）。

### D3 Agent 排行

- 接口：`GET /api/v1/dashboard/top-agents?limit=5`（limit 上限 10）
- 响应：`data: { items: [{ agent_id, agent_name, call_count, success_rate, trend: "up|down|flat" }] }`
- 规则：
  - R3-1 按近 7 日调用量降序；调用量 0 的 Agent 不入榜；
  - R3-2 `success_rate` 口径 = analytics 计划书 R3-1；`trend` = 近 3 日 vs 前 4 日调用量比较（>+10% up，<-10% down，否则 flat）。

### D4 最近告警

- 接口：`GET /api/v1/dashboard/alerts?limit=10`
- 响应：`data: { items: AlertItem[], has_rules: boolean }`；`AlertItem = { id, rule_name, metric, message, level, triggered_at }`
- 规则：
  - R4-1 事件来源 = `alert_event(id, rule_id, rule_name, metric, message, level, triggered_at)` 表（随 system 计划书 C8 的 `alert_rule` 同批迁移创建）；评估器在应用 lifespan 内启动的周期任务（默认 5 分钟，settings 可配）跑：error_rate（model_call_log 失败率）/ kb_build_fail（kb 文档 failed 数）/ usage_quota（日调用量超阈值），命中写事件；
  - R4-2 `has_rules=false`（零规则）→ `items=[]`，前端渲染空态「未配置告警规则」+ 跳转系统管理入口；
  - R4-3 同一规则同指标 30 分钟内不重复触发（去重窗口，事件表 `last_triggered_at` 列判断）；
  - R4-4 事件保留 90 天（P1 定时清理任务；P0 不清理，注释标记）。

## 3. 序列图

### 3.1 登录进入工作台（D1-D4 首屏）

```mermaid
sequenceDiagram
  autonumber
  actor U as 用户(持 dashboard:view)
  participant FE as 工作台 /
  participant API as Dashboard API
  participant DB as conversation / 各资源表 / alert_event
  U->>FE: 登录成功进入 /
  FE->>FE: hasPermission("dashboard:view") 通过（否则菜单隐藏且重定向，system 计划书 R5-8）
  par 首屏并行请求
    FE->>API: GET /dashboard/stats
    API->>DB: 资源计数 + 7日聚合(复用 analytics 口径)
    DB-->>API: { resources, recent_7d }
    API-->>FE: 统计卡片
  and
    FE->>API: GET /dashboard/trend?days=7
    API-->>FE: daily[](补0日)
  and
    FE->>API: GET /dashboard/top-agents
    API-->>FE: Top5(含 trend 标记)
  and
    FE->>API: GET /dashboard/alerts
    API-->>FE: 最近10条 / has_rules 空态
  end
  FE-->>U: 卡片 + 趋势图 + 排行 + 告警列表
```

### 3.2 告警产生与展示（D4，周期任务视角）

```mermaid
sequenceDiagram
  autonumber
  participant W as 告警评估器(lifespan 周期任务, 5min)
  participant DB as alert_rule / 数据表
  participant EV as alert_event
  participant FE as 工作台
  W->>DB: 读取全部 status=active 规则
  alt error_rate 规则: 近15min model_call_log 失败率 2.1% > 阈值2%
    W->>EV: 写事件(rule_name, message, level, triggered_at)
    Note over W: 去重：该规则30min内已有事件 → 跳过(R4-3)
  else 未命中/无规则
    W->>W: 不写事件
  end
  FE->>DB: (用户刷新) GET /dashboard/alerts
  DB-->>FE: 最近10条事件
  FE-->>FE: 渲染告警列表(无规则时 has_rules=false 空态)
```

## 4. 错误码表

| code | 场景 |
|------|------|
| 10401 | 无 `dashboard:view` 权限（全局 40301 之外的模块语义码，P1 接线后统一 40301） |

> 本模块为纯读侧，除权限错误外无业务错误码；越界参数一律容错收敛（R2-1、R4 空态）。

## 5. 实施要点

- 全新模块（前端已 Mock：`api/dashboard.ts` 的 getDashboardStats/getTrendData/getTopAgents/getRecentAlerts/getResourceUsage，路径对齐即可）。
- 新增：
  1. `dashboard` 五件套（聚合查询，D1-D4）；`analytics_service.summarize` 复用（R1-2，避免口径漂移）；
  2. `alert_event` 表 + 周期评估器（D4，随 system 计划书 C8 迁移；评估器挂 `lifespan`，本地单进程即可，多实例部署时 V3 加分布式锁）；
  3. 全路由 `require_permission("dashboard:view")` 接线（P1）；
  4. 前端：Recharts 趋势图接入（前端任务，接口形状已约定）。
- 验收：空库首屏全 0 无报错；无告警规则时 `has_rules=false` 空态；统计卡片与 analytics 页同一区间数字一致（口径回归）；30 分钟去重窗口生效。
