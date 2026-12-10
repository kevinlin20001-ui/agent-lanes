<#
.SYNOPSIS
    Creates a throwaway repository with two lanes and runs the full loop:
    acquire -> verify -> merge guard -> release.

.DESCRIPTION
    Everything is created under -Path (default: .agent-lanes-demo next to the
    repo). You can delete the folder afterwards; nothing outside it is touched.
#>
param(
    [string]$Path = ""
)

$ErrorActionPreference = "Stop"

$toolRoot = Split-Path -Parent $PSScriptRoot
$laneScript = Join-Path $toolRoot "src/lane.ps1"
$verifyScript = Join-Path $toolRoot "src/verify.ps1"
$guardScript = Join-Path $toolRoot "src/merge-guard.ps1"

if (-not $Path) { $Path = Join-Path (Get-Location).Path ".agent-lanes-demo" }
$root = [System.IO.Path]::GetFullPath($Path)
if (Test-Path -LiteralPath $root) {
    throw "Demo path already exists: $root. Delete it or pass -Path somewhere else."
}

$mainRepo = Join-Path $root "repo"
$origin = Join-Path $root "origin.git"
$lane1 = Join-Path $root "repo-agent-1"
$lane2 = Join-Path $root "repo-agent-2"
$cfg = Join-Path $mainRepo "lanes.json"
$tiers = Join-Path $mainRepo "tiers.json"

function Invoke-GitQ([string]$WorkDir, [string[]]$GitArgs) {
    & git -C $WorkDir @GitArgs 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw ("git " + ($GitArgs -join " ") + " failed") }
}

Write-Host "creating demo in $root" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $mainRepo, (Join-Path $mainRepo "src") | Out-Null
Invoke-GitQ $mainRepo @("init", "-q")
Invoke-GitQ $mainRepo @("branch", "-M", "main")
Invoke-GitQ $mainRepo @("config", "user.name", "agent-lanes demo")
Invoke-GitQ $mainRepo @("config", "user.email", "demo@example.invalid")

Set-Content -LiteralPath (Join-Path $mainRepo "README.md") -Value "# demo repo" -Encoding ASCII
Set-Content -LiteralPath (Join-Path $mainRepo "src/app.txt") -Value "a" -Encoding ASCII
Invoke-GitQ $mainRepo @("add", "-A")
Invoke-GitQ $mainRepo @("commit", "-q", "-m", "init")

Invoke-GitQ $root @("init", "-q", "--bare", $origin)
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

$tierConfig = [pscustomobject]@{
    tiers = @(
        [pscustomobject]@{ tier = 1; name = "docs";   patterns = @("**/*.md");  commands = @("echo docs ok") }
        [pscustomobject]@{ tier = 2; name = "domain"; patterns = @("src/**");   commands = @("echo domain ok") }
        [pscustomobject]@{ tier = 3; name = "full";   patterns = @("**");       commands = @("echo full ok") }
    )
}
$tierConfig | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $tiers -Encoding UTF8

Write-Host ""
Write-Host "1/4 acquire" -ForegroundColor Cyan
& $laneScript acquire -Lane agent-1 -Config $cfg -Agent "demo" -Task "show the loop" -Token "demo-token"

Write-Host ""
Write-Host "2/4 verify (no changes yet, so tier 1)" -ForegroundColor Cyan
& $verifyScript -Lane agent-1 -Config $cfg -Tiers $tiers

Write-Host ""
Write-Host "3/4 merge guard" -ForegroundColor Cyan
& $guardScript -Lane agent-1 -Config $cfg

Write-Host ""
Write-Host "4/4 release" -ForegroundColor Cyan
& $laneScript release -Lane agent-1 -Config $cfg -Token "demo-token"

Write-Host ""
Write-Host "demo ready: $root" -ForegroundColor Green
Write-Host "try: cd $lane1; edit a file; $verifyScript -Lane agent-1 -Config $cfg -Tiers $tiers" -ForegroundColor DarkGray
