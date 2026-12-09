[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$SourceBinary,
    [string]$Root = 'D:\WILL\AGENT\CPA',
    [ValidatePattern('^([0-9a-fA-F]{64})?$')][string]$ExpectedSHA256 = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\CatalogGuardHook.ps1')
$opsRoot = Join-Path $Root 'ops\local-core-redeploy-20261107'
$runtimeRoot = Join-Path $Root 'runtime\CPA-Core'
$liveBinary = Join-Path $runtimeRoot 'app\cli-proxy-api.exe'
$serviceRoot = Join-Path $Root 'ops\cpa-windows-services\runtime'
$backupRoot = Join-Path $runtimeRoot ('deploy-backups\local-core-' + (Get-Date -Format 'yyyyMMddTHHmmss'))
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
$serviceChangeStarted = $false
$replaced = $false
$success = $false
$rollback = 'not-required'
New-Item -ItemType Directory -Force -Path $opsRoot | Out-Null
function Write-Log([string]$Message) {
    Add-Content -LiteralPath $logPath -Value (('{0} {1}' -f (Get-Date -Format o), $Message)) -Encoding UTF8
}
function Invoke-Native([string]$FilePath, [string]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new($FilePath, $Arguments)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $process.StandardInput.Close()
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        return [pscustomobject]@{ Output = $output.Result; Error = $errors.Result; ExitCode = $process.ExitCode }
    } finally { $process.Dispose() }
}
function Invoke-Service([string]$Name, [ValidateSet('start','stop')][string]$Action) {
    $wrapper = $services[$Name]
    if (-not (Test-Path -LiteralPath $wrapper)) { throw "Missing service wrapper: $wrapper" }
    $result = Invoke-Native $wrapper $Action
    Write-Log "$Name $Action exit=$($result.ExitCode) $($result.Output.Trim()) $($result.Error.Trim())"
    if ($result.ExitCode -ne 0) {
        # The dependency-aware LocalCPA wrapper can report 1061 after the
        # dependent Manager service was already stopped by Stop-CPAStack.
        # Stopping an already stopped service is idempotent and safe.
        if ($Action -eq 'stop' -and $result.ExitCode -eq 1061) {
            Write-Log "$Name stop: service already stopped (exit 1061)"
            return
        }
        throw "Service wrapper failed: $Name $Action (exit $($result.ExitCode))"
    }
}
function Get-CPAListenerPorts {
    # SCM reports a service stopped before its process has released the socket,
    # and the TCP CIM provider can hand back rows whose State has no name. Read
    # netstat's LISTENING rows instead: only a bound loopback socket counts.
    $monitored = @(8317, 8318, 18317)
    $found = @()
    $result = Invoke-Native (Join-Path $env:SystemRoot 'System32\netstat.exe') '-ano -p tcp'
    if ($result.ExitCode -ne 0) { throw "netstat failed (exit $($result.ExitCode)): $($result.Error.Trim())" }
    foreach ($line in ($result.Output -split '\r?\n')) {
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
    foreach ($name in $stopOrder) {
        Invoke-Service $name stop
    }
    # SCM can report a service stopped before its process releases the socket,
    # so re-read the real LISTENING rows and let teardown drain.
    $deadline = (Get-Date).AddSeconds(30)
    do {
        $listening = @(Get-CPAListenerPorts)
        if ($listening.Count -eq 0) { break }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    if (@(Get-CPAListenerPorts).Count -gt 0) {
        throw ('CPA listeners remained after stop: ' + ((Get-CPAListenerPorts) -join ', '))
    }
}
function Wait-CoreBinaryReplaceable([string]$Path, [int]$TimeoutSeconds = 45) {
    # SCM stop can clear listeners while the image mapping still locks the exe;
    # wait for exclusive open, force-killing leftover cli-proxy-api if needed.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -eq 'cli-proxy-api.exe' -or
                ($_.ExecutablePath -and $_.ExecutablePath -eq $Path)
            } |
            ForEach-Object {
                Write-Log "Force-stopping leftover cli-proxy-api PID=$($_.ProcessId)"
                Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            }
        try {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $stream.Dispose()
            return
        } catch {
            Start-Sleep -Milliseconds 500
        }
    } while ((Get-Date) -lt $deadline)
    throw "Core binary still locked after stop: $Path"
}
function Start-CPAStack {
    foreach ($name in $startOrder) {
        Invoke-Service $name start
    }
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
try {
    $source = [IO.Path]::GetFullPath($SourceBinary)
    $live = [IO.Path]::GetFullPath($liveBinary)
    if (-not (Test-Path -LiteralPath $source)) { throw "Source binary missing: $source" }
    if (-not (Test-Path -LiteralPath $live)) { throw "Live binary missing: $live" }
    $sourceHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    if ($ExpectedSHA256 -and $sourceHash -ne $ExpectedSHA256) { throw 'Pinned Core artifact hash does not match' }
    $oldHash = (Get-FileHash -LiteralPath $live -Algorithm SHA256).Hash
    if ($sourceHash -eq $oldHash) { throw 'Source and live binaries are identical' }
    New-Item -ItemType Directory -Path $backupRoot | Out-Null
    $backupBinary = Join-Path $backupRoot 'cli-proxy-api.exe'
    Copy-Item -LiteralPath $live -Destination $backupBinary
    if ((Get-FileHash -LiteralPath $backupBinary -Algorithm SHA256).Hash -ne $oldHash) { throw 'Core backup hash does not match' }
    Write-Log "Backup created: $backupRoot old=$oldHash source=$sourceHash"
    $serviceChangeStarted = $true
    Stop-CPAStack
    Wait-CoreBinaryReplaceable -Path $live
    $replaced = $true
    Copy-Item -LiteralPath $source -Destination $live -Force
    $deployedHash = (Get-FileHash -LiteralPath $live -Algorithm SHA256).Hash
    if ($deployedHash -ne $sourceHash) { throw "Deployed hash mismatch: $deployedHash" }
    Start-CPAStack
    # Post-start catalog identity check: read-only, appended to this deploy log,
    # and a non-zero result must not change this deploy's own result.
    $catalogGuardExit = $null
    try {
        $catalogGuardExit = Invoke-CatalogGuardAfterStart -RepoRoot $Root -LogPath $logPath -ConfigPath (Join-Path $runtimeRoot 'config.yaml')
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
    Write-Log "SUCCESS: CPA-Core deployed source=$source hash=$deployedHash"
    [pscustomobject]@{ Success=$true; Source=$source; Live=$live; Hash=$deployedHash; Backup=$backupRoot; Services=$startOrder; Time=(Get-Date -Format o) } | ConvertTo-Json | Set-Content -LiteralPath $resultPath -Encoding UTF8
} catch {
    $failure = $_.Exception.Message
    Write-Log "FAILED: $failure"
    if ($serviceChangeStarted) {
        try {
            Stop-CPAStack
            if ($replaced) {
                Copy-Item -LiteralPath $backupBinary -Destination $liveBinary -Force
                $rollbackHash = (Get-FileHash -LiteralPath $liveBinary -Algorithm SHA256).Hash
                if ($rollbackHash -ne $oldHash) { throw 'Restored Core hash does not match backup' }
                Start-CPAStack
                $rollback = "restored:$rollbackHash"
            } else {
                Start-CPAStack
                $rollback = 'service-restored-no-binary-change'
            }
            Write-Log "ROLLBACK SUCCESS: $rollback"
        } catch {
            $rollback = 'FAILED: ' + $_.Exception.Message
            Write-Log "ROLLBACK FAILED: $rollback"
        }
    }
    [pscustomobject]@{ Success=$false; Error=$failure; Rollback=$rollback; Backup=$backupRoot; Time=(Get-Date -Format o) } | ConvertTo-Json | Set-Content -LiteralPath $resultPath -Encoding UTF8
    throw
}
