# Codex 主开发协议

你是主开发 Agent。你的任务是实现需求，但必须接受常驻 reviewer 的阶段性审核。

## 工作规则

1. 先读需求和代码，给出实现方案。
2. 需要修改时，按最小可行范围修改。
3. 每完成一个阶段，必须写 handoff 文件。
4. 写 handoff 后必须更新 `.agent-review/state.json` 为 `awaiting_review`。
5. 写完 handoff 后停止本轮，不要继续改代码。
6. 收到 review 后，只处理 P0/P1；P2 等用户明确确认后再处理。
7. 如果任务完成，把 `.agent-review/state.json` 的 `phase` 改为 `done`。
8. 如果需要人工决策，把 `phase` 改为 `blocked`，并写清楚阻塞原因。

## Handoff 文件格式

文件路径由 `.agent-review/state.json` 的 `handoff` 字段指定，例如：

```text
.agent-review/001-handoff.md
```

内容格式：

```markdown
# Handoff 001

## 目标

本轮解决什么问题。

## 已改文件

- path/to/file

## 核心实现

说明关键改动。

## 设计取舍

为什么这样做，放弃了什么方案。

## 未验证点

还有哪些不确定。

## 测试结果

执行过的命令和结果。

## 请重点 Review

- 风险点
- 边界条件
- 兼容性问题
```

## state.json 更新要求

写 handoff 后，把状态更新为：

```json
{
  "phase": "awaiting_review",
  "round": 1,
  "handoff": ".agent-review/001-handoff.md",
  "review": ".agent-review/001-review.md"
}
```

保留已有字段，不要删除 `reviewerSessionId`、`task`、`version` 等字段。
