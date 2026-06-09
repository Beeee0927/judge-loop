# Judge Loop

这是一个最小编排骨架，用来跑：

```text
Codex = 主开发 Agent
claude-ds = 常驻 Reviewer
PowerShell 脚本 = 外部编排器
```

核心原则：

- Agent 自己不 sleep 轮询。
- 轮询和唤醒放在外部脚本里。
- Codex 每轮写 handoff，然后停。
- Reviewer 读取 handoff，但必须重新看 `git status`、`git diff` 和相关源码。
- Reviewer 不直接改代码，只输出 review。

## 文件结构

```text
Start-JudgeLoop.ps1
prompts/
  codex-dev-protocol.md
  reviewer-protocol.md
examples/
  state.example.json
```

运行时会在目标仓库创建：

```text
.agent-review/
  state.json
  001-handoff.md
  001-review.md
  logs/
```

## 最小运行

在目标项目目录执行：

```powershell
jl -new "实现 xxx 功能，并按协议交给 reviewer 审核"
```

脚本默认会给 Codex 非交互命令加 `--skip-git-repo-check`，所以临时目录、工具目录和还没初始化 git 的目录也能跑。需要强制只允许 git repo 时：

```powershell
jl `
  -new "实现 xxx 功能" `
  -require-git-repo
```

默认 reviewer 命令是 `claude-ds`。如果你的 `claude-ds` 仍需要指定 DeepSeek 模型别名：

```powershell
jl `
  -new "实现 xxx 功能" `
  -reviewer-model "deepseek"
```

如果你的 `claude-ds` 里 DeepSeek 是一个 agent 名称：

```powershell
jl `
  -new "实现 xxx 功能" `
  -reviewer-agent "deepseek"
```

## 继续已有 Codex 会话

默认用 `codex exec resume --last` 继续当前目录下最新 Codex 会话。需要指定会话时：

```powershell
jl `
  -codex-session-id "00000000-0000-0000-0000-000000000000"
```

## 人工介入

停止脚本后，在目标仓库里执行：

```powershell
codex resume --last
```

处理完后再重新运行脚本即可。脚本会读取 `.agent-review/state.json` 继续当前状态。

## 管理当前运行

```powershell
# 查看当前状态，不触发 Agent
jl -status

# 开新任务。已有 .agent-review 会自动归档到 .agent-review-runs/<yyyyMMdd-HH-mm-ss>/
jl -new "新的任务"

# 已完成或 blocked 后，也可以直接用 -task 开新任务；旧运行会自动归档
jl -task "新的任务"

# 归档当前运行状态
jl -reset

# 直接删除当前运行状态，不归档
jl -reset -force

# 继续当前状态
jl
```

## 状态含义

```text
idle              还没开始
dev_running       脚本正在调用 Codex
awaiting_review   Codex 已写 handoff，等待 reviewer
review_running    脚本正在调用 claude-ds reviewer
review_ready      review 已写好，等待 Codex 处理
done              任务完成
blocked           需要人工介入
```

## 安全约束

Reviewer 默认使用：

```text
--disallowedTools=Edit,Write
```

这避免 reviewer 直接改工作区。它仍然可以读取文件和运行只读检查命令。真正修改只由 Codex 主开发线程做。
