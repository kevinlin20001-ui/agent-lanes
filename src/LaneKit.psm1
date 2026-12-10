# LaneKit
#
# Shared helpers for agent-lanes: config, git, locks, evidence and change tiers.
# PowerShell 5.1+ / PowerShell 7+.

function Get-FullPath {
    param(
        [string]$Path,
        [string]$BaseDir
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { throw "Empty path in config" }
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    return [System.IO.Path]::GetFullPath((Join-Path $BaseDir $Path))
}

function Read-LaneConfig {
    param([string]$Path = "lanes.json")

    $full = Get-FullPath -Path $Path -BaseDir ((Get-Location).Path)
    if (-not (Test-Path -LiteralPath $full)) { throw "Config not found: $full" }

    $cfg = Get-Content -LiteralPath $full -Raw | ConvertFrom-Json
    $dir = Split-Path -Parent $full

    $baseRef = "origin/main"
    if ($cfg.PSObject.Properties.Name -contains "base" -and $cfg.base) { $baseRef = [string]$cfg.base }

    $ttl = 30
    if ($cfg.PSObject.Properties.Name -contains "lockTtlMinutes" -and $cfg.lockTtlMinutes) { $ttl = [int]$cfg.lockTtlMinutes }

    $lanes = @()
    foreach ($l in @($cfg.lanes)) {
        if (-not $l.name) { throw "A lane in $full has no name" }
        if (-not $l.path) { throw "Lane '$($l.name)' has no path" }
        $lanes += [pscustomobject]@{
            Name   = [string]$l.name
            Path   = Get-FullPath -Path ([string]$l.path) -BaseDir $dir
            Branch = [string]$l.branch
            Port   = $l.port
        }
    }
    if (-not $lanes) { throw "Config has no lanes: $full" }

    return [pscustomobject]@{
        Path           = $full
        Dir            = $dir
        LockRoot       = Get-FullPath -Path ([string]$cfg.lockRoot) -BaseDir $dir
        EvidenceDir    = Get-FullPath -Path ([string]$cfg.evidenceDir) -BaseDir $dir
        Base           = $baseRef
        LockTtlMinutes = $ttl
        Lanes          = $lanes
    }
}

function Get-Lane {
    param($Config, [string]$Name)
    $lane = @($Config.Lanes) | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if (-not $lane) {
        $known = (@($Config.Lanes) | ForEach-Object { $_.Name }) -join ", "
        throw "Unknown lane '$Name'. Known lanes: $known"
    }
    if (-not (Test-Path -LiteralPath $lane.Path)) {
        throw "Lane worktree not found: $($lane.Path)"
    }
    return $lane
}

function Invoke-Git {
    param([string]$Path, [string[]]$GitArgs)
    $ErrorActionPreference = "Continue"
    $output = & git -C $Path @GitArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{
        Output = @($output | ForEach-Object { "$_" })
        Code   = $code
        Text   = (@($output) -join "`n")
    }
}

function Test-ProcessAlive {
    param([int]$Id)
    if ($Id -le 0) { return $false }
    if ($env:OS -eq "Windows_NT") {
        return [bool](Get-Process -Id $Id -ErrorAction SilentlyContinue)
    }
    return (Test-Path -LiteralPath "/proc/$Id")
}

function Get-LocalHostName {
    if ($env:COMPUTERNAME) { return $env:COMPUTERNAME }
    try { return [System.Net.Dns]::GetHostName() } catch { return "unknown" }
}

function Get-LaneLockFile {
    param($Config, [string]$LaneName)
    return (Join-Path $Config.LockRoot ("{0}.lock.json" -f $LaneName))
}

function Read-LaneLock {
    param($Config, [string]$LaneName)
    $file = Get-LaneLockFile -Config $Config -LaneName $LaneName
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { return (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json) } catch { return $null }
}

function Save-LaneLock {
    param($Config, $Lock)
    if (-not (Test-Path -LiteralPath $Config.LockRoot)) {
        New-Item -ItemType Directory -Force -Path $Config.LockRoot | Out-Null
    }
    $file = Get-LaneLockFile -Config $Config -LaneName $Lock.lane
    $Lock | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $file -Encoding UTF8
}

function Remove-LaneLock {
    param($Config, [string]$LaneName)
    $file = Get-LaneLockFile -Config $Config -LaneName $LaneName
    if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
}

function Move-LaneLockToArchive {
    param($Config, [string]$LaneName)
    $file = Get-LaneLockFile -Config $Config -LaneName $LaneName
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    $archive = Join-Path $Config.LockRoot "archive"
    New-Item -ItemType Directory -Force -Path $archive | Out-Null
    $dest = Join-Path $archive ("{0}-{1}.lock.json" -f $LaneName, (Get-Date -Format "yyyyMMdd-HHmmss"))
    Move-Item -LiteralPath $file -Destination $dest -Force
    return $dest
}

function Test-LockLive {
    param($Lock, [int]$TtlMinutes)
    if (-not $Lock) { return $false }

    $heartbeat = $null
    if ($Lock.PSObject.Properties.Name -contains "heartbeatAt") {
        try { $heartbeat = [datetime]::Parse($Lock.heartbeatAt).ToUniversalTime() } catch { $heartbeat = $null }
    }
    if (-not $heartbeat) { return $false }

    $age = ((Get-Date).ToUniversalTime() - $heartbeat).TotalMinutes
    if ($age -gt $TtlMinutes) { return $false }

    if ($Lock.host -eq (Get-LocalHostName) -or -not $Lock.host) {
        return (Test-ProcessAlive -Id ([int]$Lock.pid))
    }
    return $true
}

function Get-BehindCount {
    param($Config, $Lane)
    $result = Invoke-Git -Path $Lane.Path -GitArgs @("rev-list", "--count", "HEAD..$($Config.Base)")
    if ($result.Code -ne 0) {
        throw "Cannot resolve base '$($Config.Base)' in $($Lane.Path). Run git fetch first (or use -Fetch)."
    }
    return [int](@($result.Output)[0])
}

function ConvertTo-GlobRegex {
    param([string]$Pattern)
    $p = $Pattern -replace '\\', '/'
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('^')
    for ($i = 0; $i -lt $p.Length; $i++) {
        $c = $p[$i]
        if ($c -eq '*') {
            if (($i + 1) -lt $p.Length -and $p[$i + 1] -eq '*') {
                $i++
                if (($i + 1) -lt $p.Length -and $p[$i + 1] -eq '/') {
                    $i++
                    [void]$sb.Append('(?:.*/)?')
                } else {
                    [void]$sb.Append('.*')
                }
            } else {
                [void]$sb.Append('[^/]*')
            }
        } elseif ($c -eq '?') {
            [void]$sb.Append('[^/]')
        } elseif ('\+()^$.[]{}|'.IndexOf($c) -ge 0) {
            [void]$sb.Append('\').Append($c)
        } else {
            [void]$sb.Append($c)
        }
    }
    [void]$sb.Append('$')
    return $sb.ToString()
}

function Test-Glob {
    param([string]$Path, [string]$Pattern)
    $normalized = $Path -replace '\\', '/'
    return [regex]::IsMatch($normalized, (ConvertTo-GlobRegex -Pattern $Pattern))
}

function Get-ChangedFiles {
    param($Config, $Lane)

    $files = New-Object System.Collections.Generic.List[string]

    $diff = Invoke-Git -Path $Lane.Path -GitArgs @("diff", "--name-only", "$($Config.Base)...HEAD")
    if ($diff.Code -eq 0) {
        foreach ($line in $diff.Output) {
            if ($line.Trim()) { $files.Add($line.Trim()) }
        }
    }

    $status = Invoke-Git -Path $Lane.Path -GitArgs @("status", "--porcelain")
    if ($status.Code -eq 0) {
        foreach ($line in $status.Output) {
            if (-not $line.Trim()) { continue }
            $entry = $line.Substring(3).Trim()
            if ($entry -match ' -> ') { $entry = ($entry -split ' -> ')[-1] }
            $entry = $entry.Trim('"')
            if ($entry) { $files.Add($entry) }
        }
    }

    return @($files | Sort-Object -Unique)
}

function Get-ChangeTier {
    param([string[]]$Files, $TiersConfig)
    if (-not $Files -or $Files.Count -eq 0) { return 1 }

    # Each file takes the *lowest* tier whose pattern matches it; the lane runs
    # the highest of those tiers. This keeps a catch-all tier 3 pattern ("**")
    # from swallowing every change.
    $ascending = @($TiersConfig.tiers) | Sort-Object { [int]$_.tier }
    $highestTier = [int](@($ascending)[@($ascending).Count - 1].tier)
    $overall = 1

    foreach ($file in $Files) {
        $fileTier = $null
        foreach ($t in $ascending) {
            foreach ($pattern in @($t.patterns)) {
                if (Test-Glob -Path $file -Pattern $pattern) {
                    $fileTier = [int]$t.tier
                    break
                }
            }
            if ($null -ne $fileTier) { break }
        }
        if ($null -eq $fileTier) { $fileTier = $highestTier }
        if ($fileTier -gt $overall) { $overall = $fileTier }
    }
    return $overall
}

function Get-TierDefinition {
    param([int]$Tier, $TiersConfig)
    foreach ($t in @($TiersConfig.tiers)) {
        if ([int]$t.tier -eq $Tier) { return $t }
    }
    return $null
}

function Get-LatestEvidence {
    param($Config, [string]$LaneName)
    if (-not (Test-Path -LiteralPath $Config.EvidenceDir)) { return $null }
    $file = Get-ChildItem -LiteralPath $Config.EvidenceDir -Filter ("{0}-*.json" -f $LaneName) -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $file) { return $null }
    try { return (Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json) } catch { return $null }
}

Export-ModuleMember -Function *
