# Evidence

`verify.ps1` writes one JSON file per run into `evidenceDir`:

```
.agent-lanes/evidence/agent-1-20261210-083104.json
```

## Schema

| Field | Meaning |
| --- | --- |
| `lane` | lane name |
| `commit` | HEAD before the first command |
| `commitAfter` | HEAD after the last command |
| `branch` / `branchAfter` | branch before and after |
| `base` | base branch the changes were measured against |
| `tier` / `tierName` | tier chosen from the changed files |
| `files` | changed files used for the tier decision |
| `commands` | `[{ command, exitCode, durationMs }]` |
| `passed` | every command exited 0 |
| `valid` | `commit == commitAfter` and `branch == branchAfter` |
| `startedAt` / `finishedAt` | UTC timestamps |

## Validity rules

A record is usable by `merge-guard.ps1` only when all of these hold:

1. `valid` is true. A run where HEAD or the branch moved is not evidence.
2. `passed` is true. Exit codes are the only signal; output is for humans.
3. `commit` equals the lane's current `HEAD`. Anything else describes a different
   tree.

The guard does not "find the latest evidence and hope". It reads the newest file
for the lane and checks it against the current commit.

## Why not just parse test output?

Test output is a human artifact: it changes with the runner, the reporter and the
locale. Exit codes plus a commit hash are small, unambiguous and survive every
runner. If you need the output, keep it in CI logs; the evidence file is the
claim, not the story.

## Trust boundary

Evidence is written by the same tool that runs the commands, on the same machine.
It is not tamper-proof. It is designed to catch the common accidents:

- a stale run reused for a newer commit,
- a rebase between verify and merge,
- a green run that happened on another branch.

If you need tamper resistance, have CI sign the evidence file and verify the
signature in `merge-guard.ps1`.
