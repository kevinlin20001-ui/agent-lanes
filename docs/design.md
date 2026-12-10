# Design

## The problem

A single coding agent has one writer, one working tree and one commit stream, so
"tests pass" means "tests passed on the code in front of me".

Run agents in parallel and all three assumptions break:

1. **Two writers.** Two sessions edit the same worktree, or the same file, and
   interleave changes that no one reviewed.
2. **Two bases.** One lane starts from `main` at commit A, another at commit B.
   Both are green, but neither result says anything about the merge of A and B.
3. **Two commits.** A test run takes minutes. If the agent commits in the middle
   of the run, the green result now describes a commit that no longer exists.

Worktrees solve the first one when they are actually used. The other two are
verification problems, and they are the reason a parallel setup can look healthy
right up to the merge.

## Three invariants

### I1. One writer per lane

A lane is a worktree plus a branch. Before an agent touches it, it takes a lock:

```json
{
  "lane": "agent-1",
  "agent": "claude-code",
  "owner": "rui",
  "host": "workstation",
  "pid": 23104,
  "token": "6b1f...",
  "branch": "lane/agent-1",
  "head": "110dd2c1",
  "behind": 0,
  "acquiredAt": "2026-12-10T08:31:04.712Z",
  "heartbeatAt": "2026-12-10T08:41:22.190Z"
}
```

Liveness is `pid` on the same host, or `heartbeatAt` within `lockTtlMinutes`
across hosts. A lock that is not live is stale: the next `acquire` archives it
under `lockRoot/archive/` and takes over. Archiving matters because it leaves a
record of who was working on what when the handover happened.

The lock is advisory. It stops cooperating agents, not a process that ignores it.

### I2. A lane never builds on a base it does not have

`acquire` compares `HEAD` with the configured base:

```
git rev-list --count HEAD..origin/main
```

A non-zero count means the lane's view of the world is older than the base.
Building on it produces a branch that cannot be merged without a rebase, and a
rebase invalidates every test result produced before it. So the default is to
refuse, and `-AllowStale -StaleReason "<why>"` is the explicit, recorded escape
hatch.

### I3. Evidence belongs to a commit, not to a moment

`verify` writes an evidence file containing the commit it started from and the
commit it ended on:

```json
{
  "commit": "a1b2c3d",
  "commitAfter": "a1b2c3d",
  "branch": "lane/agent-1",
  "branchAfter": "lane/agent-1",
  "tier": 2,
  "passed": true,
  "valid": true
}
```

If `commit` and `commitAfter` differ, the run is marked invalid and the exit code
is 3. This is the one place where the tool refuses to be helpful: a green run on
commit A is not evidence for commit B, and pretending otherwise is how parallel
setups ship regressions.

## The lifecycle

```
acquire ──▶ work ──▶ verify ──▶ merge-guard ──▶ merge
   │          │         │             │
   │          │         │             └─ refuses dirty / behind / stale evidence
   │          │         └─ writes evidence bound to HEAD
   │          └─ heartbeat keeps the lock live
   └─ archives stale locks, refuses stale bases
```

## Failure modes and what happens

| Scenario | Without agent-lanes | With agent-lanes |
| --- | --- | --- |
| Agent crashes mid-task | lock stays forever | stale after TTL, archived on next acquire |
| Two agents start the same lane | silent conflict | second acquire fails with the owner |
| Agent rebases after verifying | green evidence for an old commit | evidence invalid, exit 3 |
| Base moves during a long task | merge-time surprise | merge guard blocks until the lane syncs |
| README-only change | full suite, or no tests | tier 1 from `tiers.json` |

## Non-goals

- Running agents, streaming tokens, or rendering diffs.
- Sandboxing or permission models inside the agent.
- Deciding whether a change is good. It only decides whether the claim
  "verified" is currently true.
