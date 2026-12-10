<#
.SYNOPSIS
    Manage per-lane locks for parallel coding agents.

.DESCRIPTION
    acquire    take the lane lock after checking the base branch is fresh
    heartbeat  prove the session is still alive
    release    drop the lock (requires a clean worktree unless -Force)
    status     show lanes, freshness and lock owners

.EXAMPLE
    ./lane.ps1 acquire -Lane agent-1 -Agent claude-code -Task "order export"

.EXAMPLE
    ./lane.ps1 release -Lane agent-1 -Token $env:AGENT_LANE_TOKEN
#>
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("acquire", "heartbeat", "release", "status")]
    [string]$Action,

    [string]$Lane,
    [string]$Config = "lanes.json",
    [string]$Agent = "agent",
    [string]$Task = "",
    [string]$Owner = "",
    [string]$Token,
    [int]$TtlMinutes = 0,
    [switch]$AllowStale,
    [string]$StaleReason,
    [switch]$Force,
    [switch]$Fetch,
    [switch]$Json
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot "LaneKit.psm1") -Force

function Fail([string]$Message) {
    if ($Json) {
        [pscustomobject]@{ ok = $false; error = $Message } | ConvertTo-Json -Depth 4
    } else {
        [Console]::Error.WriteLine("error: $Message")
    }
    exit 1
}

function Get-HostName {
    if ($env:COMPUTERNAME) { return $env:COMPUTERNAME }
    try { return [System.Net.Dns]::GetHostName() } catch { return "unknown" }
}

function Get-CurrentBranch([string]$Path) {
    $r = Invoke-Git -Path $Path -GitArgs @("rev-parse", "--abbrev-ref", "HEAD")
    if ($r.Code -ne 0) { throw "Not a git worktree: $Path" }
    return (@($r.Output)[0]).Trim()
}

function Get-CurrentHead([string]$Path) {
    $r = Invoke-Git -Path $Path -GitArgs @("rev-parse", "HEAD")
    if ($r.Code -ne 0) { return "" }
    return (@($r.Output)[0]).Trim()
}

try {
    $cfg = Read-LaneConfig -Path $Config

    if ($Action -eq "status") {
        $rows = @()
        foreach ($item in @($cfg.Lanes)) {
            $lock = Read-LaneLock -Config $cfg -LaneName $item.Name
            $live = Test-LockLive -Lock $lock -TtlMinutes $cfg.LockTtlMinutes
            $behind = $null
            if (Test-Path -LiteralPath $item.Path) {
                try { $behind = Get-BehindCount -Config $cfg -Lane $item } catch { $behind = $null }
            }
            $rows += [pscustomobject]@{
                lane       = $item.Name
                branch     = $item.Branch
                behind     = $behind
                locked     = ($null -ne $lock)
                lockLive   = $live
                owner      = $(if ($lock) { $lock.owner } else { $null })
                agent      = $(if ($lock) { $lock.agent } else { $null })
                task       = $(if ($lock) { $lock.task } else { $null })
                heartbeat  = $(if ($lock) { $lock.heartbeatAt } else { $null })
                worktree   = $item.Path
            }
        }
        if ($Json) {
            [pscustomobject]@{ ok = $true; base = $cfg.Base; lanes = $rows } | ConvertTo-Json -Depth 6
        } else {
            $rows | Format-Table lane, branch, behind, locked, lockLive, owner, agent, task -AutoSize
        }
        exit 0
    }

    if (-not $Lane) { Fail "-Lane is required for '$Action'" }
    $laneInfo = Get-Lane -Config $cfg -Name $Lane
    $ttl = $cfg.LockTtlMinutes
    if ($TtlMinutes -gt 0) { $ttl = $TtlMinutes }
    $lockFile = Get-LaneLockFile -Config $cfg -LaneName $laneInfo.Name

    switch ($Action) {
        "acquire" {
            if ($Fetch) {
                $f = Invoke-Git -Path $laneInfo.Path -GitArgs @("fetch", "--prune", "origin")
                if ($f.Code -ne 0) { Fail "git fetch failed: $($f.Text)" }
            }

            if ($laneInfo.Branch) {
                $current = Get-CurrentBranch -Path $laneInfo.Path
                if ($current -ne $laneInfo.Branch) {
                    Fail "Lane '$($laneInfo.Name)' is on '$current' but config expects '$($laneInfo.Branch)'"
                }
            }

            $behind = Get-BehindCount -Config $cfg -Lane $laneInfo
            if ($behind -gt 0) {
                if (-not $AllowStale) {
                    Fail "Lane '$($laneInfo.Name)' is $behind commit(s) behind $($cfg.Base). Sync first, or pass -AllowStale -StaleReason '<why>'."
                }
                if (-not $StaleReason) { Fail "-AllowStale requires -StaleReason" }
            }

            $existing = Read-LaneLock -Config $cfg -LaneName $laneInfo.Name
            if ($existing) {
                $live = Test-LockLive -Lock $existing -TtlMinutes $ttl
                if ($live) {
                    Fail "Lane '$($laneInfo.Name)' is locked by $($existing.owner) ($($existing.agent)) since $($existing.acquiredAt); task: $($existing.task). Heartbeat: $($existing.heartbeatAt)."
                }
                $archived = Move-LaneLockToArchive -Config $cfg -LaneName $laneInfo.Name
                if (-not $Json) { Write-Host "note: took over stale lock (archived to $archived)" -ForegroundColor Yellow }
            }

            if (-not $Token) { $Token = [guid]::NewGuid().ToString("N") }
            if (-not $Owner) { $Owner = $env:USERNAME }

            $now = (Get-Date).ToUniversalTime().ToString("o")
            $lock = [pscustomobject]@{
                lane        = $laneInfo.Name
                agent       = $Agent
                task        = $Task
                owner       = $Owner
                host        = Get-HostName
                pid         = $PID
                token       = $Token
                branch      = (Get-CurrentBranch -Path $laneInfo.Path)
                head        = (Get-CurrentHead -Path $laneInfo.Path)
                behind      = $behind
                staleReason = $StaleReason
                acquiredAt  = $now
                heartbeatAt = $now
            }
            Save-LaneLock -Config $cfg -Lock $lock

            if ($Json) {
                [pscustomobject]@{ ok = $true; lock = $lock; ttlMinutes = $ttl; file = $lockFile } | ConvertTo-Json -Depth 6
            } else {
                Write-Host "locked lane '$($laneInfo.Name)'" -ForegroundColor Green
                Write-Host "  branch : $($lock.branch)"
                Write-Host "  agent  : $($lock.agent)"
                Write-Host "  task   : $($lock.task)"
                Write-Host "  owner  : $($lock.owner) @ $($lock.host) (pid $($lock.pid))"
                Write-Host "  ttl    : $ttl min"
                Write-Host "  token  : $Token"
                if ($behind -gt 0) { Write-Host "  stale  : $behind commit(s) behind base - $StaleReason" -ForegroundColor Yellow }
                Write-Host ""
                Write-Host "keep the token: heartbeat and release need it." -ForegroundColor DarkGray
            }
            exit 0
        }

        "heartbeat" {
            $existing = Read-LaneLock -Config $cfg -LaneName $laneInfo.Name
            if (-not $existing) { Fail "Lane '$($laneInfo.Name)' is not locked" }
            if (-not $Token) { $Token = $env:AGENT_LANE_TOKEN }
            if (-not $Token) { Fail "heartbeat needs -Token (or AGENT_LANE_TOKEN)" }
            if ($existing.token -ne $Token) { Fail "Token does not match the lock owner for lane '$($laneInfo.Name)'" }

            $existing.heartbeatAt = (Get-Date).ToUniversalTime().ToString("o")
            Save-LaneLock -Config $cfg -Lock $existing

            if ($Json) {
                [pscustomobject]@{ ok = $true; lane = $laneInfo.Name; heartbeatAt = $existing.heartbeatAt } | ConvertTo-Json
            } else {
                Write-Host "heartbeat ok for '$($laneInfo.Name)' at $($existing.heartbeatAt)"
            }
            exit 0
        }

        "release" {
            $existing = Read-LaneLock -Config $cfg -LaneName $laneInfo.Name
            if (-not $existing) {
                if (-not $Json) { Write-Host "lane '$($laneInfo.Name)' is not locked" }
                exit 0
            }
            if (-not $Token) { $Token = $env:AGENT_LANE_TOKEN }
            if (-not $Force -and $existing.token -ne $Token) {
                Fail "release needs the lock token (or -Force). Owner: $($existing.owner) ($($existing.agent))"
            }

            if (-not $Force) {
                $status = Invoke-Git -Path $laneInfo.Path -GitArgs @("status", "--porcelain")
                if ($status.Code -ne 0) { Fail "git status failed: $($status.Text)" }
                $dirty = @($status.Output | Where-Object { $_.Trim() })
                if ($dirty.Count -gt 0) {
                    Fail "Worktree is dirty ($($dirty.Count) file(s)). Commit/stash first, or use -Force."
                }
            }

            Remove-LaneLock -Config $cfg -LaneName $laneInfo.Name
            if ($Json) {
                [pscustomobject]@{ ok = $true; lane = $laneInfo.Name; released = $true } | ConvertTo-Json
            } else {
                Write-Host "released lane '$($laneInfo.Name)'" -ForegroundColor Green
            }
            exit 0
        }
    }
} catch {
    Fail $_.Exception.Message
}

