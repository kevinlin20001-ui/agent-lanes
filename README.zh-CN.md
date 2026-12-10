# agent-lanes

[![tests](https://github.com/kevinlin20001-ui/agent-lanes/actions/workflows/tests.yml/badge.svg)](https://github.com/kevinlin20001-ui/agent-lanes/actions/workflows/tests.yml)

**并行跑 Agent 很容易，把它们的改动合到一起很难。**

给每个 Agent 一个独立 git worktree 只解决了“不互相改文件”。真正出事的是后面三步：从旧基线上开工、在错误的 commit 上说“测试通过”、以及合并时才发现没人验证过。agent-lanes 把这三件事变成可执行的检查。

English: [README.md](README.md)

## 它管什么

| 失败场景 | 常见做法 | agent-lanes |
| --- | --- | --- |
| 两个 Agent 动同一个工作区 | 无 | 每条 lane 一把锁，带 owner / pid / 心跳 |
| Agent 从落后基线开工 | 无 | 落后 `origin/main` 直接拒绝，除非显式记录原因 |
| 测试在另一个 commit 上通过 | 无 | 证据绑定 HEAD，验证期间 HEAD 变了就作废（退出码 3） |
| 改个 README 也跑全量 | 全量 | 按改动路径分 文档 / 域 / 全量 三档 |
| 合并前没人检查 | 人工 review | 合并守卫：脏工作区 / 分支不符 / 落后基线 / 证据不匹配 |

## 一条 lane 的生命周期

```
acquire ──▶ work ──▶ verify ──▶ merge-guard ──▶ merge
   │                   │              │
 基线新鲜度         分级验证 +       证据必须
 单一 owner         证据落盘         匹配当前 HEAD
```

## 快速开始

环境：git 2.5+，Windows PowerShell 5.1+ 或 PowerShell 7+。

想先看效果，一条命令建一个临时仓库、两个 lane，跑完整流程：

```powershell
./examples/quickstart.ps1
```

接入自己的仓库：

```powershell
# 1. 每条 lane 一个 worktree
git worktree add -b lane/agent-1 ../myrepo-agent-1 main

# 2. 复制配置
copy lanes.example.json lanes.json
copy tiers.example.json tiers.json

# 3. 开工前拿锁（保留输出的 token）
./src/lane.ps1 acquire -Lane agent-1 -Agent claude-code -Task "add export"

# 4. 验证 + 合并守卫
./src/verify.ps1 -Lane agent-1 -Tiers tiers.json
./src/merge-guard.ps1 -Lane agent-1

# 5. 收工释放
./src/lane.ps1 release -Lane agent-1 -Token $env:AGENT_LANE_TOKEN
```

长任务记得定期 `heartbeat`，否则锁会被判定为陈旧并接管。

## 配置

`lanes.json`：

| 字段 | 含义 |
| --- | --- |
| `base` | 基线分支，默认 `origin/main` |
| `lockRoot` / `evidenceDir` | 锁与证据目录，相对配置文件；放在仓库外，所有 lane 共享 |
| `lockTtlMinutes` | 多久没有心跳算陈旧，默认 30 分钟 |
| `lanes[].name` / `path` / `branch` / `port` | lane 标识、worktree 路径、期望分支、开发端口 |

`tiers.json`：每个改动文件取“最低命中档”，整条 lane 取所有文件里的最高档。所以最后一档的 `**` 只兜住前面没有任何档位认领的文件。

```json
{
  "tiers": [
    { "tier": 1, "name": "docs",   "patterns": ["**/*.md"], "commands": ["..."] },
    { "tier": 2, "name": "domain", "patterns": ["src/**"],  "commands": ["..."] },
    { "tier": 3, "name": "full",   "patterns": ["**"],      "commands": ["..."] }
  ]
}
```

`commands` 在 lane 的工作区里执行：Windows 走 `cmd /c`，其它平台走 `/bin/sh -c`。这个文件等同于代码，改之前当作代码 review。

## 退出码

| 码 | 含义 |
| --- | --- |
| 0 | 通过 |
| 1 | 用法或配置错误 |
| 2 | 验证命令失败 |
| 3 | 验证期间 HEAD 或分支变化，证据作废 |

## 三条不变量

1. **一条 lane 一个写者**：锁记录 owner、pid、host、token、心跳；进程死了或心跳过期，下一次 acquire 归档旧锁并接管。
2. **不在没有的基线上开工**：`acquire` 统计 `HEAD..origin/main`，落后就拒绝；`-AllowStale -StaleReason` 才放行，原因写进锁文件。
3. **证据属于某个 commit，而不是某个时刻**：验证前后各取一次 HEAD 和分支，变了就判无效。

更多细节见 [docs/design.md](docs/design.md) 与 [docs/evidence.md](docs/evidence.md)。

## 和现有工具的关系

截至 2026-12，Conductor、Claude Squad、Vibe Kanban 等解决的是“怎么并行跑、怎么看 diff”；`claude-code-merge-queue`、`git-mq` 开始做本地合并队列。agent-lanes 只做最后一道门：**合并前的基线、验证范围与证据可信度**。

## 测试

`tests/run-tests.ps1` 会建临时仓库、bare origin 和两个 worktree，跑 11 条端到端用例（锁、陈旧接管、基线门禁、分档、失败命令、证据失效、合并守卫）。CI 在 Windows PowerShell 5.1、Windows PowerShell 7、Linux PowerShell 7 三个环境跑同一套。

## 许可

MIT。
