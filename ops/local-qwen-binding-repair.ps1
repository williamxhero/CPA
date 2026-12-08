# Elevated one-shot: restore catalog if emptied, seal-repair, restart CPA stack.
param([string]$Root = 'D:\WILL\AGENT\CPA')
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath($Root)
$receipt = Join-Path $root 'ops\local-qwen-binding-repair-result.json'
$logPath = Join-Path $root 'ops\local-qwen-binding-repair.log'
$utf8 = New-Object Text.UTF8Encoding $false
function Write-Log([string]$Message) {
    Add-Content -LiteralPath $logPath -Value ('[{0}] {1}' -f (Get-Date).ToString('o'), $Message) -Encoding UTF8
}
function Write-Receipt($Value) {
    [IO.File]::WriteAllText($receipt, ($Value | ConvertTo-Json -Compress -Depth 6), $utf8)
}

try {
    if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath -Force }
    Write-Log 'start'
    $configDir = Join-Path $root 'runtime\CPA-Core'
    $stateDir = Join-Path $configDir '.resource-catalog'
    $catalogPath = Join-Path $stateDir 'catalog.json'
    $backupRoot = Join-Path $configDir '.catalog-repair-windows'

    foreach ($name in @('LocalCPAManagerPlus', 'CPAUsageKeeper', 'LocalCPA')) {
        $svc = Get-Service -Name $name -ErrorAction Stop
        if ($svc.Status -ne 'Stopped') {
            Write-Log ("stopping " + $name)
            Stop-Service -Name $name -Force -ErrorAction Stop
            $svc.WaitForStatus('Stopped', '00:01:30')
        }
    }

    $catalogBytes = 0
    if (Test-Path -LiteralPath $catalogPath) {
        $catalogBytes = (Get-Item -LiteralPath $catalogPath).Length
    }
    if ($catalogBytes -lt 1000) {
        $backup = Get-ChildItem -LiteralPath $backupRoot -Directory -ErrorAction Stop |
            Sort-Object LastWriteTime -Descending |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'state\catalog.json') } |
            Select-Object -First 1
        if (-not $backup) { throw 'catalog.json missing and no usable backup found' }
        Write-Log ("restoring catalog state from " + $backup.FullName + " (had $catalogBytes bytes)")
        New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
        foreach ($name in @('catalog.json', 'gate-floor-v1', 'quota-auto-stop-v1.json', 'seal.key')) {
            $src = Join-Path $backup.FullName ('state\' + $name)
            if (Test-Path -LiteralPath $src) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $stateDir $name) -Force
            }
        }
        if (-not (Test-Path -LiteralPath $catalogPath) -or (Get-Item -LiteralPath $catalogPath).Length -lt 1000) {
            throw 'catalog restore failed'
        }
    }

    Write-Log 'running catalog-seal-repair -Apply'
    $repair = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'ops\catalog-seal-repair.ps1'), '-Apply'
    ) -Wait -PassThru -NoNewWindow
    if ($repair.ExitCode -ne 0) { throw ("catalog-seal-repair exit " + $repair.ExitCode) }
    Write-Log 'seal repair ok'

    foreach ($name in @('LocalCPA', 'CPAUsageKeeper', 'LocalCPAManagerPlus')) {
        Write-Log ("starting " + $name)
        Start-Service -Name $name -ErrorAction Stop
        (Get-Service -Name $name).WaitForStatus('Running', '00:01:30')
    }

    Start-Sleep -Seconds 10
    Write-Log 'running guard'
    $guard = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'ops\catalog-identity-guard.ps1')
    ) -Wait -PassThru -NoNewWindow
    Write-Log ("guard exit=" + $guard.ExitCode)

    Write-Receipt ([ordered]@{
            success    = ($guard.ExitCode -eq 0)
            guardExit  = $guard.ExitCode
            finishedAt = (Get-Date).ToString('o')
            binding    = '9d3605f3-82af-4ddd-ac4b-5c626e3b3a1b'
        })
    if ($guard.ExitCode -ne 0) { exit 1 }
    Write-Log 'done'
    exit 0
}
catch {
    Write-Log ('ERROR ' + $_.Exception.Message)
    foreach ($name in @('LocalCPA', 'CPAUsageKeeper', 'LocalCPAManagerPlus')) {
        try {
            if ((Get-Service -Name $name -ErrorAction SilentlyContinue).Status -ne 'Running') {
                Start-Service -Name $name -ErrorAction SilentlyContinue
            }
        }
        catch { }
    }
    Write-Receipt ([ordered]@{
            success    = $false
            error      = $_.Exception.Message
            finishedAt = (Get-Date).ToString('o')
        })
    exit 1
}
