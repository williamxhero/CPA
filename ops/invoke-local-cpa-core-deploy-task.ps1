[CmdletBinding()]
param(
    [string]$Root = 'D:\WILL\AGENT\CPA',
    [string]$TaskName = 'CPA-Local-Core-Deploy',
    [ValidateRange(10, 1800)][int]$TimeoutSeconds = 180,
    [string]$CoreBinary = '',
    [ValidatePattern('^([0-9a-fA-F]{64})?$')][string]$ExpectedSHA256 = '',
    [switch]$QueueOnly
)

$ErrorActionPreference = 'Stop'
$rootPath = [IO.Path]::GetFullPath($Root)
$resultPath = Join-Path $rootPath 'ops\local-cpa-core-deploy-task-result.json'
$beforeWrite = if (Test-Path -LiteralPath $resultPath) { (Get-Item -LiteralPath $resultPath).LastWriteTimeUtc } else { [DateTime]::MinValue }

$task = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName
if ($task.State -ne 'Ready') { throw "Scheduled task is not ready: $TaskName ($($task.State))" }
$requestPath = Join-Path $rootPath 'ops\local-cpa-core-deploy-task-request.json'
if ((Test-Path -LiteralPath $requestPath) -or (Test-Path -LiteralPath ($requestPath + '.claimed'))) {
    throw 'Another request is queued or its outcome is unresolved; inspect its receipt first.'
}
$id = $null
if ($CoreBinary) {
    $expectedLauncher = Join-Path $rootPath 'ops\run-local-cpa-core-deploy-task.vbs'
    if (@($task.Actions).Count -ne 1 -or (Split-Path -Leaf $task.Actions.Execute) -ne 'wscript.exe' -or
        $task.Actions.Arguments.IndexOf('"' + $expectedLauncher + '"', [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw 'Pinned deployment requires the current hidden task registration.'
    }
    $source = (Resolve-Path -LiteralPath $CoreBinary).ProviderPath
    $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    if (-not $ExpectedSHA256 -or $hash -ne $ExpectedSHA256) { throw 'CoreBinary requires the matching ExpectedSHA256' }
    $id = [guid]::NewGuid().ToString('N')
    $request = @{ id = $id; mode = 'core-only'; source = $source; sha256 = $hash } | ConvertTo-Json -Compress
    $temp = $requestPath + '.' + $id + '.tmp'
    try {
        [IO.File]::WriteAllText($temp, $request, [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temp -Destination $requestPath
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp }
    }
} elseif ($ExpectedSHA256 -or $QueueOnly) { throw 'ExpectedSHA256 and QueueOnly require CoreBinary' }

# The scheduler owns the run; interrupting this launcher does not stop it.
Start-ScheduledTask -InputObject $task
if ($QueueOnly) {
    [pscustomobject]@{ queued = $true; task = $TaskName; requestId = $id; source = $source; sha256 = $hash; receipt = $resultPath }
    return
}

$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
do {
    Start-Sleep -Seconds 2
    if (Test-Path -LiteralPath $resultPath) {
        $item = Get-Item -LiteralPath $resultPath
        if ($item.LastWriteTimeUtc -gt $beforeWrite) {
            $result = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
            if (-not $id -or $result.requestId -eq $id) {
                $result
                if ($result.success -eq $true) { exit 0 }
                exit 1
            }
        }
    }
} while ([DateTime]::UtcNow -lt $deadline)

throw "Scheduled task did not write a result within $TimeoutSeconds seconds: $resultPath"
