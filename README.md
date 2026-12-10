# agent-lanes

[![tests](https://github.com/kevinlin20001-ui/agent-lanes/actions/workflows/tests.yml/badge.svg)](https://github.com/kevinlin20001-ui/agent-lanes/actions/workflows/tests.yml)

**Parallel coding agents are easy to start and hard to merge.**

agent-lanes gives every agent its own git worktree, then enforces the part most tools skip: a fresh base, verification scoped to what actually changed, and evidence that still matches the commit you are about to merge.

```powershell
./src/lane.ps1 acquire -Lane agent-1 -Agent claude-code -Task "add order export"
./src/verify.ps1 -Lane agent-1 -Tiers tiers.json
./src/merge-guard.ps1 -Lane agent-1
```

## Why

Running four agents in parallel is a solved problem. Merging their work is not.

| Failure mode | What usually happens | What agent-lanes does |
| --- | --- | --- |
| Two agents touch the same lane | silent interleaved edits | one lock per lane, with owner + heartbeat |
| Agent starts from a stale base | hours of work against old code | refuses to start when the lane is behind `origin/main` |
| "Tests passed" on a different commit | green run, red merge | evidence records HEAD/branch and is invalidated if either moves |
| Full suite on every change | slow, so people skip it | tier 1 docs / tier 2 domain / tier 3 full, chosen by changed paths |
| Merge brings a surprise | manual archaeology | merge guard: dirty / wrong branch / behind / stale evidence |

## The loop

```
acquire ──▶ work ──▶ verify ──▶ merge-guard ──▶ merge
   │                   │              │
 fresh base        tier 1/2/3     evidence must
 one owner         + evidence     match HEAD
```

## Quickstart

Requirements: git 2.5+, PowerShell 5.1+ (Windows) or PowerShell 7+ (macOS/Linux).

Want to see the whole loop first? It builds a throwaway repo with two lanes and runs acquire -> verify -> merge guard -> release:

```powershell
./examples/quickstart.ps1
```

Or wire it into your own repository:

1. Create one worktree per lane:

```bash
git worktree add -b lane/agent-1 ../myrepo-agent-1 main
git worktree add -b lane/agent-2 ../myrepo-agent-2 main
```

2. Copy the examples and point them at your worktrees:

```bash
cp lanes.example.json lanes.json
cp tiers.example.json tiers.json
```

3. Take a lane before an agent starts:

```powershell
./src/lane.ps1 acquire -Lane agent-1 -Agent claude-code -Task "add order export"
```

4. Verify, then check the merge:

```powershell
./src/verify.ps1 -Lane agent-1 -Tiers tiers.json
./src/merge-guard.ps1 -Lane agent-1
```

5. Release the lane:

```powershell
./src/lane.ps1 release -Lane agent-1 -Token $env:AGENT_LANE_TOKEN
```

Long sessions should call `heartbeat` periodically, or another session will treat the lock as stale.

## What each control buys you

| Control | Prevents | Cost |
| --- | --- | --- |
| Lane lock | two agents writing the same worktree | one lock file per lane |
| Fresh-base gate | working on a base you do not have | `git fetch` before starting |
| Changed-surface tiers | running a 20-minute suite for a README edit | a `tiers.json` mapping |
| Evidence snapshot | green tests on the wrong commit | one JSON file per run |
| Merge guard | merging dirty / stale / unverified work | a handful of git calls |

## Configuration

`lanes.json`:

| Field | Meaning |
| --- | --- |
| `base` | branch the lanes must be fresh against (default `origin/main`) |
| `lockRoot` | where lock files live, relative to the config file; keep it outside the worktree so all lanes share it |
| `evidenceDir` | where evidence JSON is written, same rule |
| `lockTtlMinutes` | a lock without a heartbeat for this long is stale (default 30) |
| `lanes[].name` | lane id used on the command line |
| `lanes[].path` | worktree path, relative to the config file |
| `lanes[].branch` | expected branch; `acquire` and `merge-guard` refuse a mismatch |
| `lanes[].port` | informational, for per-lane dev servers |

`tiers.json`: an ordered list. Each changed file takes the lowest tier that matches it; the run uses the highest tier across all changed files. A catch-all `**` in the last tier therefore only applies to files no earlier tier claims.

```json
{
  "tiers": [
    { "tier": 1, "name": "docs",   "patterns": ["**/*.md"],  "commands": ["..."] },
    { "tier": 2, "name": "domain", "patterns": ["src/**"],   "commands": ["..."] },
    { "tier": 3, "name": "full",   "patterns": ["**"],       "commands": ["..."] }
  ]
}
```

`commands` are executed in the lane worktree, so they see that lane's code and environment. Treat `tiers.json` as code: it runs shell commands.

Patterns are git-style globs: `**` matches any depth, `*` stays inside one path segment.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | ok |
| 1 | usage or configuration error |
| 2 | a verification command failed |
| 3 | HEAD or branch moved during verification: evidence invalid |

## Design notes

1. **One writer per lane.** A lock is a file with owner, pid, host, token and heartbeat. A dead pid or an expired heartbeat makes it stale; the next `acquire` archives it and takes over.
2. **A lane never builds on a base it does not have.** `acquire` counts `HEAD..origin/main` and refuses to start when it is behind, unless you pass `-AllowStale -StaleReason`, which is recorded in the lock.
3. **Evidence belongs to a commit, not to a moment.** `verify` snapshots HEAD and branch before the run and re-reads them after. If either moved, the result is marked invalid and the exit code is 3, because a green run on another commit proves nothing about this one.

More detail: [docs/design.md](docs/design.md) and [docs/evidence.md](docs/evidence.md).

## How it compares

As of December 2026. This table is about merging agent work, not about running or watching agents.

| Tool | Isolation | Lane lock | Fresh-base gate | Tiered verification | Evidence bound to commit | Merge guard |
| --- | --- | --- | --- | --- | --- | --- |
| Conductor | worktree | - | - | - | - | - |
| Claude Squad | worktree + tmux | - | - | - | - | - |
| Vibe Kanban | worktree | - | - | - | - | - |
| claude-code-merge-queue | worktree + lane ports | build lock | - | - | - | check command |
| git-mq | worktree + refs | - | - | - | - | queue |
| rstack | worktree | - | branch from origin | evidence-driven (manual) | partial | - |
| agent-lanes | worktree | yes | yes | yes | yes | yes |

If you want a UI to watch agents, use one of the tools above. This one is the gate in front of `git merge`.

## Tests

`tests/run-tests.ps1` builds a temporary repository, a bare origin and two worktrees, then runs 11 end-to-end cases: lock acquire/heartbeat/release, live and stale locks, the freshness gate, tier selection, failing commands, evidence invalidation, and the merge guard. No Pester, no network, no external services.

```powershell
./tests/run-tests.ps1        # add -Keep to inspect the temp workspace
```

CI runs the same suite on Windows PowerShell 5.1, PowerShell 7 on Windows, and PowerShell 7 on Linux.

## Limitations

- PowerShell only for now. The core is portable PowerShell 7; the shell invocation uses `cmd /c` on Windows and `/bin/sh -c` elsewhere.
- No UI, no model routing, no sandboxing. Those are different problems.
- Locks are advisory: they stop cooperating agents, not a rogue process.
- Verification commands come from your own `tiers.json`; review that file like code.

## License

MIT. See [LICENSE](LICENSE).

中文说明：[README.zh-CN.md](README.zh-CN.md)
