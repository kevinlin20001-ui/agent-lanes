<#
    Self-contained test runner (no Pester required).

    Creates a throwaway repository with a local bare origin, two lane worktrees
    and exercises the lock, freshness gate, tiering, evidence and merge guard.
#>
param([switch]$Keep)

$ErrorActionPreference = "Stop"

$toolRoot = Split-Path -Parent $PSScriptRoot
$src = Join-Path $toolRoot "src"
$laneScript = Join-Path $src "lane.ps1"
$verifyScript = Join-Path $src "verify.ps1"
$guardScript = Join-Path $src "merge-guard.ps1"

$script:passed = 0
$script:failed = @()

function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Test-Case([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        $script:passed++
        Write-Host ("  ok   " + $Name) -ForegroundColor Green
    } catch {
        $script:failed += $Name
        Write-Host ("  FAIL " + $Name) -ForegroundColor Red
        Write-Host ("       " + $_.Exception.Message) -ForegroundColor DarkRed
    }
}

function Run-Tool([string]$Script, [string[]]$ToolArgs) {
    $ErrorActionPreference = "Continue"
    $hostExe = (Get-Process -Id $PID).Path
    $hostArgs = @("-NoProfile", "-File", $Script) + $ToolArgs
    if ($env:OS -eq "Windows_NT") { $hostArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $Script) + $ToolArgs }
    $output = & $hostExe @hostArgs 2>&1
    return [pscustomobject]@{
        Code = $LASTEXITCODE
        Out  = (@($output) -join "`n")
    }
}

function Invoke-GitQ([string]$Path, [string[]]$GitArgs) {
    & git -C $Path @GitArgs 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ("git " + ($GitArgs -join " ") + " failed in " + $Path) }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("agent-lanes-tests-" + [guid]::NewGuid().ToString("N"))
$mainRepo = Join-Path $work "repo"
$origin = Join-Path $work "origin.git"
$lane1 = Join-Path $work "repo-agent-1"
$lane2 = Join-Path $work "repo-agent-2"
$cfg = Join-Path $mainRepo "lanes.json"
$tiers = Join-Path $work "tiers.json"
$lockDir = Join-Path $work ".agent-lanes/locks"
$evidenceDir = Join-Path $work ".agent-lanes/evidence"

Write-Host "agent-lanes tests" -ForegroundColor Cyan
Write-Host "  workspace: $work" -ForegroundColor DarkGray

# ---------------- setup ----------------
New-Item -ItemType Directory -Force -Path $mainRepo, (Join-Path $mainRepo "src"), (Join-Path $mainRepo "tests") | Out-Null
Invoke-GitQ $mainRepo @("init", "-q")
Invoke-GitQ $mainRepo @("branch", "-M", "main")
Invoke-GitQ $mainRepo @("config", "user.name", "agent-lanes tests")
Invoke-GitQ $mainRepo @("config", "user.email", "tests@example.invalid")

Set-Content -LiteralPath (Join-Path $mainRepo "README.md") -Value "# demo" -Encoding ASCII
Set-Content -LiteralPath (Join-Path $mainRepo "src/app.txt") -Value "a" -Encoding ASCII
Set-Content -LiteralPath (Join-Path $mainRepo "tests/unit.txt") -Value "u" -Encoding ASCII
Invoke-GitQ $mainRepo @("add", "-A")
Invoke-GitQ $mainRepo @("commit", "-q", "-m", "init")

Invoke-GitQ $work @("init", "-q", "--bare", $origin)
Invoke-GitQ $mainRepo @("remote", "add", "origin", $origin)
Invoke-GitQ $mainRepo @("push", "-q", "-u", "origin", "main")

Invoke-GitQ $mainRepo @("worktree", "add", "-q", "-b", "lane/agent-1", $lane1, "main")
Invoke-GitQ $mainRepo @("worktree", "add", "-q", "-b", "lane/agent-2", $lane2, "main")

$config = [pscustomobject]@{
    base           = "origin/main"
    lockRoot       = "../.agent-lanes/locks"
    evidenceDir    = "../.agent-lanes/evidence"
    lockTtlMinutes = 30
    lanes          = @(
        [pscustomobject]@{ name = "agent-1"; path = "../repo-agent-1"; branch = "lane/agent-1"; port = 3101 }
        [pscustomobject]@{ name = "agent-2"; path = "../repo-agent-2"; branch = "lane/agent-2"; port = 3102 }
    )
}
$config | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $cfg -Encoding UTF8

function Write-Tiers([string]$Path, [string]$Tier2Command, [string]$Tier1Command = "exit 0") {
    $data = [pscustomobject]@{
        tiers = @(
            [pscustomobject]@{ tier = 1; name = "docs";   patterns = @("**/*.md"); commands = @($Tier1Command) }
            [pscustomobject]@{ tier = 2; name = "domain"; patterns = @("src/**");  commands = @($Tier2Command) }
            [pscustomobject]@{ tier = 3; name = "full";   patterns = @("**");      commands = @("exit 0") }
        )
    }
    $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
}
Write-Tiers $tiers "exit 0"

function Read-Lock([string]$Name) {
    $file = Join-Path $lockDir ("{0}.lock.json" -f $Name)
    return (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json)
}

# ---------------- tests ----------------
Test-Case "acquire takes an unlocked lane" {
    $r = Run-Tool $laneScript @("acquire", "-Lane", "agent-1", "-Config", $cfg, "-Agent", "test", "-Task", "t1", "-Token", "token-a", "-Json")
    Assert ($r.Code -eq 0) ("exit " + $r.Code + ": " + $r.Out)
    $j = $r.Out | ConvertFrom-Json
    Assert ($j.ok -eq $true) "ok flag missing"
    Assert (Test-Path -LiteralPath (Join-Path $lockDir "agent-1.lock.json")) "lock file not created"
    $lock = Read-Lock "agent-1"
    Assert ($lock.token -eq "token-a") "token not stored"
    Assert ($lock.behind -eq 0) "unexpected behind count"
}

Test-Case "heartbeat rejects a wrong token and accepts the owner token" {
    $bad = Run-Tool $laneScript @("heartbeat", "-Lane", "agent-1", "-Config", $cfg, "-Token", "nope", "-Json")
    Assert ($bad.Code -ne 0) "wrong token accepted"
    $good = Run-Tool $laneScript @("heartbeat", "-Lane", "agent-1", "-Config", $cfg, "-Token", "token-a", "-Json")
    Assert ($good.Code -eq 0) ("heartbeat failed: " + $good.Out)
}

Test-Case "a live lock blocks a second acquire" {
    $lock = Read-Lock "agent-1"
    $lock.pid = $PID
    $lock.host = $env:COMPUTERNAME
    $lock.heartbeatAt = (Get-Date).ToUniversalTime().ToString("o")
    $lock | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $lockDir "agent-1.lock.json") -Encoding UTF8

    $r = Run-Tool $laneScript @("acquire", "-Lane", "agent-1", "-Config", $cfg, "-Token", "intruder", "-Json")
    Assert ($r.Code -ne 0) "live lock was taken over"
    Assert ($r.Out -match "locked by") ("unexpected output: " + $r.Out)
}

Test-Case "a stale lock is archived and taken over" {
    $stale = [pscustomobject]@{
        lane = "agent-2"; agent = "ghost"; task = "abandoned"; owner = "ghost"
        host = $env:COMPUTERNAME; pid = 999999; token = "old"; branch = "lane/agent-2"
        head = ""; behind = 0
        acquiredAt = (Get-Date).AddHours(-2).ToUniversalTime().ToString("o")
        heartbeatAt = (Get-Date).AddHours(-2).ToUniversalTime().ToString("o")
    }
    New-Item -ItemType Directory -Force -Path $lockDir | Out-Null
    $stale | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $lockDir "agent-2.lock.json") -Encoding UTF8

    $r = Run-Tool $laneScript @("acquire", "-Lane", "agent-2", "-Config", $cfg, "-Token", "token-b", "-Json")
    Assert ($r.Code -eq 0) ("stale lock not taken over: " + $r.Out)
    Assert (Test-Path -LiteralPath (Join-Path $lockDir "archive")) "archive directory missing"
    $archived = @(Get-ChildItem -LiteralPath (Join-Path $lockDir "archive") -Filter "agent-2-*.json")
    Assert ($archived.Count -ge 1) "stale lock was not archived"
}

Test-Case "release requires the token and a clean worktree" {
    $bad = Run-Tool $laneScript @("release", "-Lane", "agent-2", "-Config", $cfg, "-Token", "wrong")
    Assert ($bad.Code -ne 0) "wrong token released the lane"

    Set-Content -LiteralPath (Join-Path $lane2 "dirty.txt") -Value "x" -Encoding ASCII
    $dirty = Run-Tool $laneScript @("release", "-Lane", "agent-2", "-Config", $cfg, "-Token", "token-b")
    Assert ($dirty.Code -ne 0) "dirty worktree released"

    Remove-Item -LiteralPath (Join-Path $lane2 "dirty.txt") -Force
    $ok = Run-Tool $laneScript @("release", "-Lane", "agent-2", "-Config", $cfg, "-Token", "token-b")
    Assert ($ok.Code -eq 0) ("clean release failed: " + $ok.Out)
    Assert (-not (Test-Path -LiteralPath (Join-Path $lockDir "agent-2.lock.json"))) "lock file still present"
}

Test-Case "a stale base is refused unless explicitly allowed" {
    Add-Content -LiteralPath (Join-Path $mainRepo "README.md") -Value "base moves"
    Invoke-GitQ $mainRepo @("commit", "-q", "-am", "base moves")
    Invoke-GitQ $mainRepo @("push", "-q", "origin", "main")

    $r = Run-Tool $laneScript @("acquire", "-Lane", "agent-2", "-Config", $cfg, "-Token", "token-c", "-Json")
    Assert ($r.Code -ne 0) "stale base was accepted"
    Assert ($r.Out -match "behind") ("unexpected output: " + $r.Out)

    $over = Run-Tool $laneScript @("acquire", "-Lane", "agent-2", "-Config", $cfg, "-AllowStale", "-StaleReason", "reproducing a bug", "-Token", "token-c", "-Json")
    Assert ($over.Code -eq 0) ("explicit stale override failed: " + $over.Out)
    $lock = Read-Lock "agent-2"
    Assert ($lock.staleReason -eq "reproducing a bug") "stale reason not recorded"

    Run-Tool $laneScript @("release", "-Lane", "agent-2", "-Config", $cfg, "-Token", "token-c") | Out-Null
    Invoke-GitQ $lane1 @("merge", "-q", "--ff-only", "origin/main")
    Invoke-GitQ $lane2 @("merge", "-q", "--ff-only", "origin/main")
}

Test-Case "tiers follow the changed files" {
    Add-Content -LiteralPath (Join-Path $lane1 "src/app.txt") -Value "code"
    $code = Run-Tool $verifyScript @("-Lane", "agent-1", "-Config", $cfg, "-Tiers", $tiers, "-Json")
    $j = $code.Out | ConvertFrom-Json
    Assert ($j.tier -eq 2) ("expected tier 2, got " + $j.tier)
    Invoke-GitQ $lane1 @("checkout", "--", "src/app.txt")

    Add-Content -LiteralPath (Join-Path $lane1 "README.md") -Value "docs"
    $docs = Run-Tool $verifyScript @("-Lane", "agent-1", "-Config", $cfg, "-Tiers", $tiers, "-Json")
    $j = $docs.Out | ConvertFrom-Json
    Assert ($j.tier -eq 1) ("expected tier 1, got " + $j.tier)
    Invoke-GitQ $lane1 @("checkout", "--", "README.md")

    Set-Content -LiteralPath (Join-Path $lane1 "pipeline.json") -Value "{}" -Encoding ASCII
    $full = Run-Tool $verifyScript @("-Lane", "agent-1", "-Config", $cfg, "-Tiers", $tiers, "-Json")
    $j = $full.Out | ConvertFrom-Json
    Assert ($j.tier -eq 3) ("expected tier 3, got " + $j.tier)
    Remove-Item -LiteralPath (Join-Path $lane1 "pipeline.json") -Force
}

Test-Case "a failing command exits 2 and records passed=false" {
    $failTiers = Join-Path $work "tiers-fail.json"
    Write-Tiers $failTiers "exit 1"
    Add-Content -LiteralPath (Join-Path $lane1 "src/app.txt") -Value "code"
    $r = Run-Tool $verifyScript @("-Lane", "agent-1", "-Config", $cfg, "-Tiers", $failTiers, "-Json")
    Assert ($r.Code -eq 2) ("expected exit 2, got " + $r.Code + ": " + $r.Out)
    $j = $r.Out | ConvertFrom-Json
    Assert ($j.passed -eq $false) "passed should be false"
    Invoke-GitQ $lane1 @("checkout", "--", "src/app.txt")
}

Test-Case "a commit during verification invalidates the evidence" {
    $midTiers = Join-Path $work "tiers-mid.json"
    Write-Tiers $midTiers "git commit --allow-empty -q -m mid-run"
    Add-Content -LiteralPath (Join-Path $lane1 "src/app.txt") -Value "code"
    $r = Run-Tool $verifyScript @("-Lane", "agent-1", "-Config", $cfg, "-Tiers", $midTiers, "-Json")
    Assert ($r.Code -eq 3) ("expected exit 3, got " + $r.Code + ": " + $r.Out)
    $j = $r.Out | ConvertFrom-Json
    Assert ($j.valid -eq $false) "valid should be false"
    Assert ($j.commit -ne $j.commitAfter) "commit snapshot did not move"
    Invoke-GitQ $lane1 @("reset", "-q", "--hard", "HEAD~1")
}

Test-Case "merge guard blocks without evidence" {
    $r = Run-Tool $guardScript @("-Lane", "agent-2", "-Config", $cfg, "-Json")
    Assert ($r.Code -ne 0) "guard passed without evidence"
}

Test-Case "merge guard passes with matching evidence, fails on a dirty tree" {
    Add-Content -LiteralPath (Join-Path $lane1 "src/app.txt") -Value "shippable"
    Invoke-GitQ $lane1 @("commit", "-q", "-am", "lane change")

    $v = Run-Tool $verifyScript @("-Lane", "agent-1", "-Config", $cfg, "-Tiers", $tiers, "-Json")
    Assert ($v.Code -eq 0) ("verify failed: " + $v.Out)

    $ok = Run-Tool $guardScript @("-Lane", "agent-1", "-Config", $cfg, "-Json")
    Assert ($ok.Code -eq 0) ("guard blocked clean lane: " + $ok.Out)

    Add-Content -LiteralPath (Join-Path $lane1 "src/app.txt") -Value "dirty"
    $blocked = Run-Tool $guardScript @("-Lane", "agent-1", "-Config", $cfg, "-Json")
    Assert ($blocked.Code -ne 0) "guard passed on a dirty tree"
    Invoke-GitQ $lane1 @("checkout", "--", "src/app.txt")
}

# ---------------- summary ----------------
Write-Host ""
Write-Host ("passed: " + $script:passed) -ForegroundColor Green
if ($script:failed.Count -gt 0) {
    Write-Host ("failed: " + $script:failed.Count + " -> " + ($script:failed -join ", ")) -ForegroundColor Red
}

if (-not $Keep) {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
} else {
    Write-Host ("kept: " + $work) -ForegroundColor DarkGray
}

if ($script:failed.Count -gt 0) { exit 1 }
exit 0
