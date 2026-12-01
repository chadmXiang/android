---
title: "XX 系统架构设计"
version: v0.1
author: 我
date: 2025-01-01
status: 草稿          # 草稿 / 评审中 / 已定稿 / 已废弃
summary: 一句话说明这个系统做什么、解决什么问题
---

# 背景与目标

::: {.callout .info}
**核心目标：** 例如支撑日均 1000 万订单，P99 < 200ms
:::

- 业务背景：
- 非目标（明确不做什么）：

# 约束与假设

| 类型 | 内容 |
|---|---|
| 技术约束 | 必须使用公司内部 K8s |
| 假设 | 峰值 QPS 不超过 5000 |

# 系统上下文

::: {.diagram caption="系统上下文图"}
```mermaid
flowchart LR
  user([用户]) --> sys[XX 系统]
  sys --> ext1[外部系统 A]
  sys --> ext2[(外部系统 B)]
```
:::

# 整体架构

## 逻辑架构

::: {.diagram caption="逻辑架构图"}
```mermaid
flowchart TB
  subgraph 接入层
    LB[负载均衡] --> GW[API 网关]
  end
  subgraph 服务层
    GW --> S1[服务 A]
    GW --> S2[服务 B]
  end
  subgraph 数据层
    S1 --> DB[(MySQL)]
    S2 --> MQ{{Kafka}}
  end
```
:::

## 模块职责

| 模块 | 职责 | 技术栈 |
|---|---|---|
| 服务 A | | |

# 核心流程

## 流程一

::: {.diagram caption="XX 时序图"}
```mermaid
sequenceDiagram
  autonumber
  participant C as 客户端
  participant S as 服务
  C->>S: 请求
  S-->>C: 响应
```
:::

# 数据设计

::: {.diagram caption="核心 ER 图"}
```mermaid
erDiagram
  USER ||--o{ ORDER : places
  ORDER ||--|{ ORDER_ITEM : contains
```
:::

# 部署架构

<!-- 复杂的图用 draw.io 绘制，导出 SVG 放进 docs/assets/（或 docs/<子目录>/assets/），再按相对路径引用： -->
<!-- ![部署拓扑（draw.io 导出）](assets/deploy.svg) -->

# 关键设计决策

| 编号 | 决策 | 备选方案 | 理由 |
|---|---|---|---|
| D1 | | | |

# 风险与待办

::: {.callout .warn}
风险项写在这里
:::

- [ ] 待办 1

# 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2025-01-01 | v0.1 | 初稿 |
