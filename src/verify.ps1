<#
.SYNOPSIS
    Verify a lane with tests scoped to what actually changed, and record evidence.

.DESCRIPTION
    The change surface is classified against tiers.json:

        tier 1  docs only            -> cheap checks
        tier 2  domain code          -> domain tests
        tier 3  shared/bootstrapping -> full suite

    Evidence is a JSON record of commit, branch, tier, changed files, commands
    and exit codes. If HEAD or the branch moves while tests run, the evidence is
    marked invalid and the command exits 3 - a green run on a different commit
    is not evidence for this one.

.EXAMPLE
    ./verify.ps1 -Lane agent-1 -Tiers tiers.json

.OUTPUTS
    exit 0  all commands passed, evidence valid
    exit 2  a command failed
    exit 3  HEAD or branch changed during the run (evidence invalid)
    exit 1  usage/config error
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$Lane,
    [string]$Config = "lanes.json",
    [string]$Tiers = "tiers.json",
    [switch]$Json
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot "LaneKit.psm1") -Force

function Fail([string]$Message, [int]$Code = 1) {
    if ($Json) {
        [pscustomobject]@{ ok = $false; error = $Message } | ConvertTo-Json -Depth 4
    } else {
        [Console]::Error.WriteLine("error: $Message")
    }
    exit $Code
}

function Resolve-TiersPath([string]$Path, $Config) {
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    $fromCwd = Join-Path (Get-Location).Path $Path
    if (Test-Path -LiteralPath $fromCwd) { return $fromCwd }
    $fromConfig = Join-Path $Config.Dir $Path
    if (Test-Path -LiteralPath $fromConfig) { return $fromConfig }
    throw "Tiers file not found: $Path (looked in current directory and $($Config.Dir))"
}

try {
    $cfg = Read-LaneConfig -Path $Config
    $laneInfo = Get-Lane -Config $cfg -Name $Lane

    $tiersPath = Resolve-TiersPath -Path $Tiers -Config $cfg
    $tiersCfg = Get-Content -LiteralPath $tiersPath -Raw | ConvertFrom-Json

    $files = Get-ChangedFiles -Config $cfg -Lane $laneInfo
    $tier = Get-ChangeTier -Files $files -TiersConfig $tiersCfg
    $tierDef = Get-TierDefinition -Tier $tier -TiersConfig $tiersCfg
    if (-not $tierDef) { Fail "tiers file has no definition for tier $tier" }

    $branchBefore = (Invoke-Git -Path $laneInfo.Path -GitArgs @("rev-parse", "--abbrev-ref", "HEAD")).Output[0]
    $headBefore = (Invoke-Git -Path $laneInfo.Path -GitArgs @("rev-parse", "HEAD")).Output[0]
    $startedAt = (Get-Date).ToUniversalTime()

    $results = @()
    $allPassed = $true

    foreach ($command in @($tierDef.commands)) {
        if (-not $command) { continue }
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $code = 0

        Push-Location $laneInfo.Path
        try {
            $ErrorActionPreference = "Continue"
            if ($env:OS -eq "Windows_NT") {
                $output = & cmd /c $command 2>&1
            } else {
                $output = & /bin/sh -c $command 2>&1
            }
            $code = [int]$LASTEXITCODE
            if (-not $Json) {
                $output | ForEach-Object { Write-Host $_ }
            }
        } catch {
            $code = 1
            if (-not $Json) { Write-Host ("command error: " + $_.Exception.Message) -ForegroundColor Red }
        } finally {
            Pop-Location
            $stopwatch.Stop()
        }

        if ($code -ne 0) { $allPassed = $false }
        $results += [pscustomobject]@{
            command    = [string]$command
            exitCode   = $code
            durationMs = [int]$stopwatch.ElapsedMilliseconds
        }
    }

    $branchAfter = (Invoke-Git -Path $laneInfo.Path -GitArgs @("rev-parse", "--abbrev-ref", "HEAD")).Output[0]
    $headAfter = (Invoke-Git -Path $laneInfo.Path -GitArgs @("rev-parse", "HEAD")).Output[0]
    $valid = ($branchBefore -eq $branchAfter) -and ($headBefore -eq $headAfter)

    $evidence = [pscustomobject]@{
        lane       = $laneInfo.Name
        commit     = $headBefore
        commitAfter= $headAfter
        branch     = $branchBefore
        branchAfter= $branchAfter
        base       = $cfg.Base
        tier       = $tier
        tierName   = [string]$tierDef.name
        files      = @($files)
        commands   = @($results)
        passed     = $allPassed
        valid      = $valid
        startedAt  = $startedAt.ToString("o")
        finishedAt = (Get-Date).ToUniversalTime().ToString("o")
    }

    if (-not (Test-Path -LiteralPath $cfg.EvidenceDir)) {
        New-Item -ItemType Directory -Force -Path $cfg.EvidenceDir | Out-Null
    }
    $evidenceFile = Join-Path $cfg.EvidenceDir ("{0}-{1}.json" -f $laneInfo.Name, (Get-Date -Format "yyyyMMdd-HHmmss"))
    $evidence | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $evidenceFile -Encoding UTF8

    if ($Json) {
        $evidence | Add-Member -NotePropertyName ok -NotePropertyValue ($allPassed -and $valid) -Force
        $evidence | Add-Member -NotePropertyName evidenceFile -NotePropertyValue $evidenceFile -Force
        $evidence | ConvertTo-Json -Depth 8
    } else {
        Write-Host ""
        Write-Host "lane     : $($laneInfo.Name)"
        Write-Host "commit   : $headBefore"
        Write-Host "tier     : $tier ($($tierDef.name))"
        Write-Host "changed  : $($files.Count) file(s)"
        foreach ($f in $files) { Write-Host "  - $f" -ForegroundColor DarkGray }
        Write-Host ""
        foreach ($r in $results) {
            $color = if ($r.exitCode -eq 0) { "Green" } else { "Red" }
            Write-Host ("[{0}] {1} ({2} ms)" -f $r.exitCode, $r.command, $r.durationMs) -ForegroundColor $color
        }
        Write-Host ""
        if (-not $valid) {
            Write-Host "INVALID: HEAD or branch changed during the run ($headBefore -> $headAfter, $branchBefore -> $branchAfter)." -ForegroundColor Red
            Write-Host "The result belongs to a different commit. Re-run on the commit you intend to merge." -ForegroundColor Red
        } elseif (-not $allPassed) {
            Write-Host "FAILED: at least one command returned a non-zero exit code." -ForegroundColor Red
        } else {
            Write-Host "PASSED: evidence valid for $headBefore." -ForegroundColor Green
        }
        Write-Host "evidence : $evidenceFile" -ForegroundColor DarkGray
    }

    if (-not $valid) { exit 3 }
    if (-not $allPassed) { exit 2 }
    exit 0
} catch {
    Fail $_.Exception.Message
}

