<#
.SYNOPSIS
    Decide whether a lane is safe to merge.

.DESCRIPTION
    Fails when the lane is dirty, on the wrong branch, behind the base branch,
    missing evidence, or holding evidence for a different commit.

    This is deliberately boring: it refuses to merge on anything it cannot
    prove. Run verify.ps1 first.

.EXAMPLE
    ./merge-guard.ps1 -Lane agent-1
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$Lane,
    [string]$Config = "lanes.json",
    [string]$Tiers = "tiers.json",
    [switch]$AllowDirty,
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

try {
    $cfg = Read-LaneConfig -Path $Config
    $laneInfo = Get-Lane -Config $cfg -Name $Lane

    $checks = New-Object System.Collections.Generic.List[object]

    function Add-Check([string]$Name, [bool]$Ok, [string]$Detail) {
        $script:checks.Add([pscustomobject]@{ check = $Name; ok = $Ok; detail = $Detail })
    }

    $branch = (Invoke-Git -Path $laneInfo.Path -GitArgs @("rev-parse", "--abbrev-ref", "HEAD")).Output[0]
    $expected = $laneInfo.Branch
    Add-Check "branch" (($branch -eq $expected) -or (-not $expected)) "on '$branch', expected '$expected'"

    $status = Invoke-Git -Path $laneInfo.Path -GitArgs @("status", "--porcelain")
    $dirty = @($status.Output | Where-Object { $_.Trim() })
    Add-Check "clean worktree" (($dirty.Count -eq 0) -or $AllowDirty) "$($dirty.Count) uncommitted file(s)"

    $behind = $null
    try { $behind = Get-BehindCount -Config $cfg -Lane $laneInfo } catch {
        Add-Check "base reachable" $false $_.Exception.Message
    }
    if ($null -ne $behind) {
        Add-Check "up to date with $($cfg.Base)" ($behind -eq 0) "$behind commit(s) behind"
    }

    $head = (Invoke-Git -Path $laneInfo.Path -GitArgs @("rev-parse", "HEAD")).Output[0]
    $evidence = Get-LatestEvidence -Config $cfg -LaneName $laneInfo.Name
    if (-not $evidence) {
        Add-Check "evidence" $false "no evidence file; run verify.ps1 first"
    } else {
        $sameCommit = ([string]$evidence.commit -eq $head)
        Add-Check "evidence matches HEAD" $sameCommit ("$($evidence.commit) vs $head")
        Add-Check "evidence valid" ($evidence.valid -eq $true) "valid=$($evidence.valid)"
        Add-Check "evidence passed" ($evidence.passed -eq $true) "tier $($evidence.tier) passed=$($evidence.passed)"
    }

    $failed = @($checks | Where-Object { -not $_.ok })
    $ok = ($failed.Count -eq 0)

    if ($Json) {
        [pscustomobject]@{ ok = $ok; lane = $laneInfo.Name; checks = [object[]]$checks.ToArray() } | ConvertTo-Json -Depth 6
    } else {
        Write-Host "merge guard: $($laneInfo.Name)" -ForegroundColor Cyan
        foreach ($c in $checks) {
            $mark = if ($c.ok) { "PASS" } else { "FAIL" }
            $color = if ($c.ok) { "Green" } else { "Red" }
            Write-Host ("  [{0}] {1} - {2}" -f $mark, $c.check, $c.detail) -ForegroundColor $color
        }
        Write-Host ""
        if ($ok) {
            Write-Host "OK: lane is safe to merge." -ForegroundColor Green
        } else {
            Write-Host "BLOCKED: $($failed.Count) check(s) failed." -ForegroundColor Red
        }
    }

    if ($ok) { exit 0 } else { exit 1 }
} catch {
    if ($env:AGENT_LANES_DEBUG) { [Console]::Error.WriteLine($_.ScriptStackTrace) }
    Fail $_.Exception.Message
}

