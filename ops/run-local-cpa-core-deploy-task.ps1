[CmdletBinding()]
param(
    [string]$Root = 'D:\WILL\AGENT\CPA'
)

$ErrorActionPreference = 'Stop'
$rootPath = [IO.Path]::GetFullPath($Root)
$taskResultPath = Join-Path $rootPath 'ops\local-cpa-core-deploy-task-result.json'
$requestPath = Join-Path $rootPath 'ops\local-cpa-core-deploy-task-request.json'
$claimedPath = $requestPath + '.claimed'
$requestId = $null
$ownsClaim = $false
$deployScript = Join-Path $rootPath 'ops\deploy-local-cpa-core.ps1'
$stackDeployScript = Join-Path $rootPath 'ops\deploy-local-cpa-stack.ps1'
$sourceRoot = Join-Path $rootPath 'CPA-Core-ex'
$managerSource = Join-Path $rootPath 'local-deploy-artifacts\manager\cpa-manager-plus.exe'
$panelSource = Join-Path $rootPath 'local-deploy-artifacts\manager\management.html'
$liveManager = Join-Path $rootPath 'runtime\CPA-Manager-Plus\app\cpa-manager-plus.exe'
$livePanel = Join-Path $rootPath 'runtime\CPA-Manager-Plus\panel\management.html'
$keeperSource = Join-Path $rootPath 'local-deploy-artifacts\keeper\cpa-usage-keeper.exe'
$liveKeeper = Join-Path $rootPath 'runtime\CPA-Usage-Keeper\cpa-usage-keeper.exe'
$openCodeSource = Join-Path $rootPath 'local-deploy-artifacts\opencode\cpa-credential-opencode.dll'
$liveOpenCode = Join-Path $rootPath 'runtime\CPA-Core\plugins\windows\amd64\cpa-credential-opencode.dll'
$qwenSource = Join-Path $rootPath 'local-deploy-artifacts\qwen\cpa-credential-qwen.dll'
$liveQwen = Join-Path $rootPath 'runtime\CPA-Core\plugins\windows\amd64\cpa-credential-qwen.dll'
$startedAt = [DateTime]::UtcNow

function Write-TaskResult($Value) {
    $directory = Split-Path -Parent $taskResultPath
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $temporary = $taskResultPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $Value | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath $temporary -Encoding UTF8
        Move-Item -LiteralPath $temporary -Destination $taskResultPath -Force
    } finally {
        if (Test-Path -LiteralPath $temporary) {
            Remove-Item -LiteralPath $temporary -Force
        }
    }
}

try {
    if (-not (Test-Path -LiteralPath $deployScript -PathType Leaf)) {
        throw 'deploy_script_missing'
    }
    if (-not (Test-Path -LiteralPath $sourceRoot -PathType Container)) {
        throw 'core_source_root_missing'
    }

    $coreOnly = $false
    $catalogRepair = $false
    if (Test-Path -LiteralPath $claimedPath) { throw 'unresolved_deploy_request' }
    if (Test-Path -LiteralPath $requestPath -PathType Leaf) {
        Move-Item -LiteralPath $requestPath -Destination $claimedPath
        $ownsClaim = $true
        $request = [IO.File]::ReadAllText($claimedPath) | ConvertFrom-Json
        if ($request.id -notmatch '^[0-9a-f]{32}$') {
            throw 'invalid_deploy_request_id'
        }
        $requestId = $request.id
        if ($request.mode -eq 'catalog-identity-repair') {
            $catalogRepair = $true
        } elseif ($request.mode -eq 'core-only' -and $request.sha256 -match '^[0-9a-f]{64}$') {
            if (-not [IO.Path]::IsPathRooted($request.source)) { throw 'core_source_not_absolute' }
            $source = [IO.Path]::GetFullPath($request.source)
            $coreOnly = $true
        } else {
            throw 'invalid_core_only_request'
        }
    } else {
        $source = Get-ChildItem -LiteralPath $sourceRoot -Directory -Filter 'local-deploy-output-*' |
            ForEach-Object { Join-Path $_.FullName 'cli-proxy-api.exe' } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
            Sort-Object { (Get-Item -LiteralPath $_).LastWriteTimeUtc } -Descending |
            Select-Object -First 1
    }
    if ($catalogRepair) {
        # Incident repair for Qwen binding / emptied catalog: stop stack, restore
        # catalog backup if needed, seal-repair, restart, guard.
        $repairScript = Join-Path $rootPath 'ops\local-qwen-binding-repair.ps1'
        if (-not (Test-Path -LiteralPath $repairScript -PathType Leaf)) {
            throw 'catalog_identity_repair_script_missing'
        }
        $repair = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $repairScript, '-Root', $rootPath
        ) -Wait -PassThru -NoNewWindow
        if ($repair.ExitCode -ne 0) {
            throw "catalog_identity_repair_exit_$($repair.ExitCode)"
        }
        Write-TaskResult ([ordered]@{
                success      = $true
                mode         = 'catalog-identity-repair'
                requestId    = $requestId
                startedAt    = $startedAt.ToString('o')
                finishedAt   = [DateTime]::UtcNow.ToString('o')
                repairScript = $repairScript
                repairResult = (Join-Path $rootPath 'ops\local-qwen-binding-repair-result.json')
            })
        exit 0
    }
    if (-not $source) {
        throw 'core_source_binary_missing'
    }

    $sourceFull = [IO.Path]::GetFullPath($source)
    $sourcePrefix = $sourceRoot.TrimEnd('\') + '\'
    if (-not $sourceFull.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'core_source_outside_repository'
    }
    if ($coreOnly) {
        $pinnedDir = Split-Path -Parent $sourceFull
        if ((Split-Path -Parent $pinnedDir) -ne $sourceRoot -or (Split-Path -Leaf $pinnedDir) -notlike 'local-deploy-output-*' -or (Split-Path -Leaf $sourceFull) -ne 'cli-proxy-api.exe') {
            throw 'invalid_pinned_core_path'
        }
        foreach ($path in $sourceRoot, $pinnedDir, $sourceFull) {
            if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'pinned_core_path_is_reparse_point' }
        }
        if ((Get-FileHash -LiteralPath $sourceFull -Algorithm SHA256).Hash -ne $request.sha256) { throw 'pinned_core_hash_mismatch' }
    }

    # When a Manager build is staged next to the workspace, deploy both binaries in
    # one stack restart so Core and the embedded panel cannot drift apart.
    $managerStaged = ((Test-Path -LiteralPath $managerSource -PathType Leaf) -and
        (Test-Path -LiteralPath $liveManager -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $managerSource -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $liveManager -Algorithm SHA256).Hash)) -or
        ((Test-Path -LiteralPath $panelSource -PathType Leaf) -and
            (Test-Path -LiteralPath $livePanel -PathType Leaf) -and
            ((Get-FileHash -LiteralPath $panelSource -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $livePanel -Algorithm SHA256).Hash))
    $keeperStaged = (Test-Path -LiteralPath $keeperSource -PathType Leaf) -and
        (Test-Path -LiteralPath $liveKeeper -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $keeperSource -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $liveKeeper -Algorithm SHA256).Hash)
    $openCodeStaged = (Test-Path -LiteralPath $openCodeSource -PathType Leaf) -and
        (Test-Path -LiteralPath $liveOpenCode -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $openCodeSource -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $liveOpenCode -Algorithm SHA256).Hash)
    $qwenStaged = (Test-Path -LiteralPath $qwenSource -PathType Leaf) -and
        (Test-Path -LiteralPath $liveQwen -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $qwenSource -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $liveQwen -Algorithm SHA256).Hash)
    if (-not $coreOnly -and ($managerStaged -or $keeperStaged -or $openCodeStaged -or $qwenStaged)) {
        if (-not (Test-Path -LiteralPath $stackDeployScript -PathType Leaf)) { throw 'stack_deploy_script_missing' }
        $managerFull = [IO.Path]::GetFullPath($managerSource)
        $panelArgument = @{}
        if ((Test-Path -LiteralPath $panelSource -PathType Leaf) -and (Test-Path -LiteralPath $livePanel -PathType Leaf) -and
            ((Get-FileHash -LiteralPath $panelSource -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $livePanel -Algorithm SHA256).Hash)) {
            $panelArgument = @{ PanelSource = [IO.Path]::GetFullPath($panelSource) }
        }
        $keeperArgument = @{}
        if ($keeperStaged) {
            $keeperArgument = @{ KeeperBinary = [IO.Path]::GetFullPath($keeperSource) }
        }
        $pluginArgument = @{}
        if ($openCodeStaged) { $pluginArgument = @{ OpenCodePlugin = [IO.Path]::GetFullPath($openCodeSource) } }
        $qwenArgument = @{}
        if ($qwenStaged) { $qwenArgument = @{ QwenPlugin = [IO.Path]::GetFullPath($qwenSource) } }
        & $stackDeployScript -CoreBinary $sourceFull -ManagerBinary $managerFull -Root $rootPath @panelArgument @keeperArgument @pluginArgument @qwenArgument
        $stackExit = $LASTEXITCODE
        if ($stackExit -and $stackExit -ne 0) {
            throw "stack_deploy_exit_$stackExit"
        }
        Write-TaskResult ([ordered]@{
                success = $true
                mode = 'core-and-manager'
                source = $sourceFull
                managerSource = $managerFull
                openCodeSource = if ($openCodeStaged) { [IO.Path]::GetFullPath($openCodeSource) } else { $null }
                qwenSource = if ($qwenStaged) { [IO.Path]::GetFullPath($qwenSource) } else { $null }
                keeperSource = if ($keeperStaged) { [IO.Path]::GetFullPath($keeperSource) } else { $null }
                startedAt = $startedAt.ToString('o')
                finishedAt = [DateTime]::UtcNow.ToString('o')
                deployResult = (Join-Path $rootPath 'ops\local-stack-redeploy\deploy-result.json')
            })
        exit 0
    }

    $pinned = if ($coreOnly) { @{ ExpectedSHA256 = $request.sha256 } } else { @{} }
    & $deployScript -SourceBinary $sourceFull -Root $rootPath @pinned

    Write-TaskResult ([ordered]@{
            success = $true
            mode = 'core-only'
            requestId = $requestId
            source = $sourceFull
            startedAt = $startedAt.ToString('o')
            finishedAt = [DateTime]::UtcNow.ToString('o')
            deployResult = (Join-Path $rootPath 'ops\local-core-redeploy-20261107\deploy-result.json')
        })
    exit 0
} catch {
    Write-TaskResult ([ordered]@{
            success = $false
            error = $_.Exception.Message
            requestId = $requestId
            startedAt = $startedAt.ToString('o')
            finishedAt = [DateTime]::UtcNow.ToString('o')
        })
    exit 1
} finally {
    if ($ownsClaim) { Remove-Item -LiteralPath $claimedPath -ErrorAction Continue }
}
