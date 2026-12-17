[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$CoreBinary,
    [Parameter(Mandatory=$true)][string]$ManagerBinary,
    [string]$KeeperBinary = '',
    [string]$PanelSource = '',
    [string]$OpenCodePlugin = '',
    [string]$QwenPlugin = '',
    [string]$Root = 'D:\WILL\AGENT\CPA',
    [switch]$SyncCorePanel
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\CatalogGuardHook.ps1')
$opsRoot = Join-Path $Root 'ops\local-stack-redeploy'
$coreRoot = Join-Path $Root 'runtime\CPA-Core'
$managerRoot = Join-Path $Root 'runtime\CPA-Manager-Plus'
$liveCore = Join-Path $coreRoot 'app\cli-proxy-api.exe'
$liveManager = Join-Path $managerRoot 'app\cpa-manager-plus.exe'
# CPAMP serves the panel from this file when config.json sets panelPath; the
# embedded copy inside the Manager binary is then ignored.
$livePanel = Join-Path $managerRoot 'panel\management.html'
$liveCorePanel = Join-Path $coreRoot 'static\management.html'
$liveKeeper = Join-Path $Root 'runtime\CPA-Usage-Keeper\cpa-usage-keeper.exe'
$liveOpenCode = Join-Path $coreRoot 'plugins\windows\amd64\cpa-credential-opencode.dll'
$liveQwen = Join-Path $coreRoot 'plugins\windows\amd64\cpa-credential-qwen.dll'
$serviceRoot = Join-Path $Root 'ops\cpa-windows-services\runtime'
$backupRoot = Join-Path $opsRoot ('backup-' + (Get-Date -Format 'yyyyMMddTHHmmss'))
$logPath = Join-Path $opsRoot 'deploy.log'
$resultPath = Join-Path $opsRoot 'deploy-result.json'
$services = [ordered]@{
    LocalCPA = Join-Path $serviceRoot 'LocalCPA.exe'
    CPAUsageKeeper = Join-Path $Root 'runtime\CPA-Usage-Keeper\CPAUsageKeeperService.exe'
    LocalCPAManagerPlus = Join-Path $serviceRoot 'LocalCPAManagerPlus.exe'
}
# Usage Keeper must come up with Core before Manager: incomplete restarts that
# leave it stopped make OpenCode/common quota refresh surface as
# common_refresh_unavailable in the panel.
$startOrder = @('LocalCPA','CPAUsageKeeper','LocalCPAManagerPlus')
$stopOrder = @('LocalCPAManagerPlus','CPAUsageKeeper','LocalCPA')
$replaced = @()
$serviceControlStarted = $false
$streamingMigrated = $false
$success = $false
$rollback = 'not-required'
New-Item -ItemType Directory -Force -Path $opsRoot | Out-Null
New-Item -ItemType Directory -Force -Path $backupRoot | Out-Null

function Write-Log([string]$Message) {
    Add-Content -LiteralPath $logPath -Value (('{0} {1}' -f (Get-Date -Format o), $Message)) -Encoding UTF8
}
function Invoke-Service([string]$Name, [ValidateSet('start','stop')][string]$Action) {
    $wrapper = $services[$Name]
    if (-not (Test-Path -LiteralPath $wrapper)) { throw "Missing service wrapper: $wrapper" }
    & $wrapper $Action 2>&1 | ForEach-Object { Write-Log ("$Name ${Action}: $_") }
    if ($LASTEXITCODE -ne 0) {
        # The dependency-aware LocalCPA wrapper can report 1061 after the
        # dependent Manager service was already stopped by Stop-CPAStack.
        if ($Action -eq 'stop' -and $LASTEXITCODE -eq 1061) {
            Write-Log "$Name stop: service already stopped (exit 1061)"
            return
        }
        throw "Service wrapper failed: $Name $Action (exit $LASTEXITCODE)"
    }
}
function Get-CPAListenerPorts {
    # SCM reports a service stopped before its process has released the socket,
    # and the TCP CIM provider can hand back rows whose State has no name. Read
    # netstat's LISTENING rows instead: only a bound loopback socket counts.
    $monitored = @(8317, 8318, 18317)
    $found = @()
    foreach ($line in @(netstat.exe -ano -p tcp)) {
        if ($line -notmatch 'LISTENING') { continue }
        $fields = $line.Trim() -split '\s+'
        if ($fields.Length -lt 4) { continue }
        $local = $fields[1]
        $separator = $local.LastIndexOf(':')
        if ($separator -lt 0) { continue }
        $port = 0
        if (-not [int]::TryParse($local.Substring($separator + 1), [ref]$port)) { continue }
        if ($monitored -contains $port) { $found += $port }
    }
    return @($found | Sort-Object -Unique)
}
function Stop-CPAStack {
    foreach ($name in $stopOrder) { Invoke-Service $name stop }
    # SCM can report a service stopped before its process releases the socket,
    # so re-read the real LISTENING rows and let teardown drain.
    $deadline = (Get-Date).AddSeconds(30)
    do {
        $listening = @(Get-CPAListenerPorts)
        if ($listening.Count -eq 0) { return }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    throw ('CPA listeners remained after stop: ' + ($listening -join ', '))
}
function Wait-CPABinaryRelease([string]$Path) {
    # A service can drop its listener while Windows still maps its executable.
    # Probe without truncating it, before recording a replacement for rollback.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            $handle = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
            $handle.Dispose()
            return
        } catch [IO.IOException] {
            if (($_.Exception.HResult -band 65535) -notin 32, 33, 1224 -or $timer.Elapsed.TotalSeconds -ge 15) { throw }
            Start-Sleep -Milliseconds 250
        }
    }
}
function Start-CPAStack {
    foreach ($name in $startOrder) { Invoke-Service $name start }
    $checks = @(
        @{ Name='LocalCPA'; Url='http://127.0.0.1:8317/management.html' },
        @{ Name='LocalCPAManagerPlus'; Url='http://127.0.0.1:18317/health' },
        @{ Name='CPAUsageKeeper'; Url='http://127.0.0.1:8318/readyz' }
    )
    foreach ($check in $checks) {
        $ready = $false
        $deadline = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $deadline) {
            try {
                $response = Invoke-WebRequest -Uri $check.Url -UseBasicParsing -TimeoutSec 5
                if ($response.StatusCode -eq 200) { $ready = $true; break }
            } catch { }
            Start-Sleep -Seconds 2
        }
        if (-not $ready) { throw "Readiness failed: $($check.Name) $($check.Url)" }
        Write-Log "Ready: $($check.Name)"
    }
}
function Restore-Binaries {
    foreach ($item in @(
            @{ Live = $liveCore; Backup = (Join-Path $backupRoot 'cli-proxy-api.exe') },
            @{ Live = $liveManager; Backup = (Join-Path $backupRoot 'cpa-manager-plus.exe') },
            @{ Live = $livePanel; Backup = (Join-Path $backupRoot 'management.html') },
            @{ Live = $liveKeeper; Backup = (Join-Path $backupRoot 'cpa-usage-keeper.exe') },
            @{ Live = $liveOpenCode; Backup = (Join-Path $backupRoot 'cpa-credential-opencode.dll') },
            @{ Live = $liveQwen; Backup = (Join-Path $backupRoot 'cpa-credential-qwen.dll') },
            @{ Live = $liveCorePanel; Backup = (Join-Path $backupRoot 'core-management.html') }
        )) {
        if (Test-Path -LiteralPath $item.Backup) {
            Copy-Item -LiteralPath $item.Backup -Destination $item.Live -Force
            Write-Log ('restored ' + $item.Live + ' sha256=' + (Get-FileHash -LiteralPath $item.Live -Algorithm SHA256).Hash)
        }
    }
}
try {
    if ($SyncCorePanel -and -not $PanelSource) { throw 'SyncCorePanel requires PanelSource' }
    $panels = @()
    if ($PanelSource) {
        $panelFull = [IO.Path]::GetFullPath($PanelSource)
        if (-not (Test-Path -LiteralPath $panelFull -PathType Leaf)) { throw "Panel source missing: $panelFull" }
        $panelSourceHash = (Get-FileHash -LiteralPath $panelFull -Algorithm SHA256).Hash
        $panels += @{ Live = $livePanel; Backup = 'management.html'; URL = 'http://127.0.0.1:18317/management.html' }
        if ($SyncCorePanel) {
            $panels += @{ Live = $liveCorePanel; Backup = 'core-management.html'; URL = 'http://127.0.0.1:8317/management.html' }
        }
        foreach ($panel in $panels) {
            if (-not (Test-Path -LiteralPath $panel.Live -PathType Leaf)) { throw "Live panel missing: $($panel.Live)" }
        }
    }
    $sources = [ordered]@{
        $liveCore = [IO.Path]::GetFullPath($CoreBinary)
        $liveManager = [IO.Path]::GetFullPath($ManagerBinary)
    }
    if ($KeeperBinary) {
        $sources[$liveKeeper] = [IO.Path]::GetFullPath($KeeperBinary)
    }
    if ($OpenCodePlugin) {
        $sources[$liveOpenCode] = [IO.Path]::GetFullPath($OpenCodePlugin)
    }
    if ($QwenPlugin) {
        $sources[$liveQwen] = [IO.Path]::GetFullPath($QwenPlugin)
    }
    $hashes = @{}
    foreach ($pair in $sources.GetEnumerator()) {
        if (-not (Test-Path -LiteralPath $pair.Value -PathType Leaf)) { throw "Source binary missing: $($pair.Value)" }
        if (-not (Test-Path -LiteralPath $pair.Key -PathType Leaf)) { throw "Live binary missing: $($pair.Key)" }
        $sourceHash = (Get-FileHash -LiteralPath $pair.Value -Algorithm SHA256).Hash
        $liveHash = (Get-FileHash -LiteralPath $pair.Key -Algorithm SHA256).Hash
        if ($sourceHash -eq $liveHash) {
            # Partial rollouts (e.g. panel-only) deploy one binary at a time.
            Write-Log ('unchanged ' + $pair.Key + '; skipped')
            $hashes[$pair.Key] = $null
            continue
        }
        $hashes[$pair.Key] = $sourceHash
    }
    # Partial rollouts (e.g. panel-only) deploy one artifact at a time; only
    # require that something actually changes.
    if (-not (@($hashes.Values | Where-Object { $_ }).Count) -and -not $PanelSource) {
        throw 'No artifact differs from the live deployment'
    }
    Copy-Item -LiteralPath $liveCore -Destination (Join-Path $backupRoot 'cli-proxy-api.exe') -Force
    Copy-Item -LiteralPath $liveManager -Destination (Join-Path $backupRoot 'cpa-manager-plus.exe') -Force
    if (Test-Path -LiteralPath $liveKeeper) {
        Copy-Item -LiteralPath $liveKeeper -Destination (Join-Path $backupRoot 'cpa-usage-keeper.exe') -Force
    }
    if ($OpenCodePlugin) {
        $pluginBackup = Join-Path $backupRoot 'cpa-credential-opencode.dll'
        Copy-Item -LiteralPath $liveOpenCode -Destination $pluginBackup -Force
        if ((Get-FileHash -LiteralPath $pluginBackup -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $liveOpenCode -Algorithm SHA256).Hash) { throw 'OpenCode backup hash mismatch' }
    }
    if ($QwenPlugin) {
        $qwenBackup = Join-Path $backupRoot 'cpa-credential-qwen.dll'
        Copy-Item -LiteralPath $liveQwen -Destination $qwenBackup -Force
        if ((Get-FileHash -LiteralPath $qwenBackup -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $liveQwen -Algorithm SHA256).Hash) { throw 'Qwen backup hash mismatch' }
    }
    Write-Log "Backup created: $backupRoot"
    $serviceControlStarted = $true
    Stop-CPAStack
    if ($OpenCodePlugin -and $QwenPlugin -and (Split-Path -Leaf (Split-Path -Parent $CoreBinary)) -eq 'local-deploy-output-issue225') {
        . (Join-Path $PSScriptRoot 'lib\Issue225Migration.ps1')
        $migration = Invoke-CPAStreamingMigration -Root $Root -Apply
        $streamingMigrated = $migration -eq 'migrated'
        Write-Log ('Streaming migration: ' + $migration)
    }
    foreach ($panel in $panels) {
        $livePanelHash = (Get-FileHash -LiteralPath $panel.Live -Algorithm SHA256).Hash
        if ($panelSourceHash -ne $livePanelHash) {
            $panelBackup = Join-Path $backupRoot $panel.Backup
            Copy-Item -LiteralPath $panel.Live -Destination $panelBackup -Force
            if ((Get-FileHash -LiteralPath $panelBackup -Algorithm SHA256).Hash -ne $livePanelHash) {
                throw "Panel backup hash mismatch: $($panel.Live)"
            }
            # Record ownership before copying so a failed partial write is rolled back too.
            $replaced += $panel.Live
            Copy-Item -LiteralPath $panelFull -Destination $panel.Live -Force
            $deployedPanelHash = (Get-FileHash -LiteralPath $panel.Live -Algorithm SHA256).Hash
            if ($deployedPanelHash -ne $panelSourceHash) { throw "Deployed panel hash mismatch: $($panel.Live)" }
            Write-Log ('replaced ' + $panel.Live + ' sha256=' + $deployedPanelHash)
        } else {
            Write-Log ('panel already current; skipped ' + $panel.Live)
        }
    }
    foreach ($pair in $sources.GetEnumerator()) {
        if (-not $hashes[$pair.Key]) {
            Write-Log ('skipped ' + $pair.Key + ' (already current)')
            continue
        }
        Wait-CPABinaryRelease $pair.Key
        $replaced += $pair.Key
        Copy-Item -LiteralPath $pair.Value -Destination $pair.Key -Force
        $deployedHash = (Get-FileHash -LiteralPath $pair.Key -Algorithm SHA256).Hash
        if ($deployedHash -ne $hashes[$pair.Key]) { throw "Deployed hash mismatch: $($pair.Key)" }
        Write-Log ('replaced ' + $pair.Key + ' sha256=' + $deployedHash)
    }
    Start-CPAStack
    if ($SyncCorePanel) {
        foreach ($panel in $panels) {
            $response = Invoke-WebRequest -Uri $panel.URL -UseBasicParsing -TimeoutSec 15
            $response.RawContentStream.Position = 0
            $servedHash = (Get-FileHash -InputStream $response.RawContentStream -Algorithm SHA256).Hash
            if ($response.StatusCode -ne 200 -or $servedHash -ne $panelSourceHash) {
                throw "Served panel hash mismatch: $($panel.URL)"
            }
            Write-Log "Verified served panel: $($panel.URL) sha256=$servedHash"
        }
    }
    # Post-start catalog identity check: read-only, appended to this deploy log,
    # and a non-zero result must not change this deploy's own result.
    $catalogGuardExit = $null
    try {
        $catalogGuardExit = Invoke-CatalogGuardAfterStart -RepoRoot $Root -LogPath $logPath -ConfigPath (Join-Path $coreRoot 'config.yaml')
    } catch {
        Write-Log "WARN: catalog identity guard hook failed: $($_.Exception.Message)"
    }
    if ($null -eq $catalogGuardExit) {
        $catalogGuardWarning = 'WARN: catalog identity guard could not run; see {0}' -f $logPath
        Write-Log $catalogGuardWarning
        Write-Warning $catalogGuardWarning
    }
    elseif ($catalogGuardExit -ne 0) {
        $catalogGuardWarning = 'WARN: catalog identity guard exit={0}; see {1}' -f $catalogGuardExit, $logPath
        Write-Log $catalogGuardWarning
        Write-Warning $catalogGuardWarning
    }
    $success = $true
    Write-Log 'SUCCESS: local CPA stack deployed'
    [pscustomobject]@{
        Success = $true
        Core = [pscustomobject]@{ Source = $sources[$liveCore]; Live = $liveCore; Hash = $hashes[$liveCore] }
        Manager = [pscustomobject]@{ Source = $sources[$liveManager]; Live = $liveManager; Hash = $hashes[$liveManager] }
        Keeper = if ($KeeperBinary) { [pscustomobject]@{ Source = $sources[$liveKeeper]; Live = $liveKeeper; Hash = $hashes[$liveKeeper] } } else { $null }
        OpenCode = if ($OpenCodePlugin) { [pscustomobject]@{ Source = $sources[$liveOpenCode]; Live = $liveOpenCode; Hash = $hashes[$liveOpenCode] } } else { $null }
        Qwen = if ($QwenPlugin) { [pscustomobject]@{ Source = $sources[$liveQwen]; Live = $liveQwen; Hash = $hashes[$liveQwen] } } else { $null }
        Panel = if ($PanelSource) { [pscustomobject]@{ Source = $panelFull; Live = $livePanel; Hash = $panelSourceHash } } else { $null }
        CorePanel = if ($SyncCorePanel) { [pscustomobject]@{ Source = $panelFull; Live = $liveCorePanel; Hash = $panelSourceHash } } else { $null }
        Backup = $backupRoot
        Services = $startOrder
        Time = (Get-Date -Format o)
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $resultPath -Encoding UTF8
} catch {
    $failure = $_.Exception.Message
    Write-Log "FAILED: $failure"
    try {
        if ($serviceControlStarted) {
            Stop-CPAStack
            if ($streamingMigrated -and (Invoke-CPAStreamingMigration -Root $Root -Rollback -Apply) -ne 'restored') {
                throw 'Streaming config changed after migration, manual rollback needed'
            }
            if ($replaced.Count -gt 0) {
                Restore-Binaries
                $rollback = 'restored-from-backup'
            } else {
                $rollback = 'service-restored-no-binary-change'
            }
            Start-CPAStack
        }
        Write-Log "ROLLBACK: $rollback"
    } catch {
        $rollback = 'FAILED: ' + $_.Exception.Message
        Write-Log "ROLLBACK FAILED: $rollback"
    }
    [pscustomobject]@{ Success = $false; Error = $failure; Rollback = $rollback; Backup = $backupRoot; Time = (Get-Date -Format o) } | ConvertTo-Json | Set-Content -LiteralPath $resultPath -Encoding UTF8
    throw
}
