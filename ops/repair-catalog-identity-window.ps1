<#
.SYNOPSIS
    Run the resource catalog identity repair as one recoverable maintenance
    window.

.DESCRIPTION
    The repair itself (ops\catalog-seal-repair.ps1) requires the catalog service
    to be stopped, and the verification (ops\catalog-identity-guard.ps1) requires
    the stack to be up again. Doing that by hand leaves the stack in whatever
    state the operator reached last. This tool owns the whole window:

        1. preflight: resolve the catalog context, check the gate anchor and the
           three service names, and compute the repair plan with the same library
           calls the repair tool uses;
        2. back up the catalog state directory, the gate anchor, config.yaml and
           every auth JSON, with a SHA-256 per backed-up file;
        3. stop Manager -> Keeper -> Core and wait until the listeners on 8317,
           8318 and 18317 are gone;
        4. apply the repair by invoking ops\catalog-seal-repair.ps1 -Apply;
        5. start Core -> Keeper -> Manager and poll readiness;
        6. verify with ops\catalog-identity-guard.ps1.

    A failure in step 4, 5 or 6 restores the backed-up state directory and gate
    anchor, starts the three services again, records the rollback in
    window.json, and exits 1. The stack is never left stopped: the rollback
    start is attempted even when the restore throws.

    config.yaml and auths\*.json are copied for evidence only; the window never
    writes to them.

    Without -Apply the tool is a dry run: it resolves the context, prints the
    plan and the service actions it would take, writes nothing and stops
    nothing.

.PARAMETER ConfigPath
    Core config file. Default: <repo root>\runtime\CPA-Core\config.yaml.

.PARAMETER StateDir
    Catalog state directory. Default: <config dir>\.resource-catalog.

.PARAMETER AuthDir
    Directory holding auth JSON files. Default: `oauth.auth-dir` from the config
    file, else <config dir>\auths.

.PARAMETER BackupRoot
    Directory that receives one <yyyyMMdd-HHmmss> backup folder per window.
    Default: <config dir>\.catalog-repair-windows.

.PARAMETER ReadyTimeoutSeconds
    Readiness poll budget after the start. Default: 90.

.PARAMETER StopTimeoutSeconds
    How long to wait for the listeners to drain after the stop. Default: 30.

.PARAMETER Apply
    Stop the stack, repair, start it again and verify. Without it: dry run.

.EXAMPLE
    .\ops\repair-catalog-identity-window.ps1
    Report the plan and the service actions that -Apply would take.

.EXAMPLE
    .\ops\repair-catalog-identity-window.ps1 -Apply
    Run the maintenance window and verify it, or roll back automatically.

.NOTES
    Exit codes: 0 success or deliberate no-op, 1 failure/rollback, 2 precondition
    failed. PowerShell 5.1, no external modules.
#>

[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$StateDir,
    [string]$AuthDir,
    [string]$BackupRoot,
    [int]$ReadyTimeoutSeconds = 90,
    [int]$StopTimeoutSeconds = 30,
    [switch]$Apply
)

$cpaCatalogSourced = ($MyInvocation.InvocationName -eq '.')

# A dot-sourced script keeps the caller's $PSScriptRoot, so resolve the ops
# directory from the script's own path instead: the tests dot-source this file
# from Pester's scope, and the helpers must still load from ops\lib.
$cpaWindowScriptPath = $MyInvocation.MyCommand.Path
if (-not $cpaWindowScriptPath) { $cpaWindowScriptPath = $PSCommandPath }
if (-not $cpaWindowScriptPath) { $cpaWindowScriptPath = Join-Path $PSScriptRoot 'repair-catalog-identity-window.ps1' }
$cpaWindowOpsRoot = Split-Path -Parent $cpaWindowScriptPath
$cpaWindowRepairScript = Join-Path $cpaWindowOpsRoot 'catalog-seal-repair.ps1'
$cpaWindowGuardScript = Join-Path $cpaWindowOpsRoot 'catalog-identity-guard.ps1'

# The helpers are loaded once. When the test suite has already dot-sourced them,
# re-loading would shadow its mocks.
if (-not (Get-Command -Name 'Get-CatalogFileSeal' -ErrorAction SilentlyContinue)) {
    . (Join-Path $cpaWindowOpsRoot 'lib\CatalogIdentity.ps1')
}

# CpaStackControl guards each of its own definitions, so stubs that a test (or a
# future caller) defined before this file was loaded survive the import.
. (Join-Path $cpaWindowOpsRoot 'lib\CpaStackControl.ps1')

if (-not $ConfigPath) {
    $cpaWindowRepoRoot = Split-Path -Parent $cpaWindowOpsRoot
    $ConfigPath = Join-Path $cpaWindowRepoRoot 'runtime\CPA-Core\config.yaml'
}

if (-not (Get-Command -Name 'Invoke-CpaWindowProcess' -ErrorAction SilentlyContinue)) {
    function Invoke-CpaWindowProcess {
        <#
        .SYNOPSIS
            Run a PowerShell script file in a child process and capture its exit
            code and output.
        .DESCRIPTION
            A separate process keeps the repair and the guard isolated from this
            window: their dot-sourced helpers, error preferences and $LASTEXITCODE
            cannot leak into it, and their exit codes are the only thing the
            window trusts.
        .OUTPUTS
            { ExitCode = N; Output = @(line, ...) }
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)][string]$Path,
            [string[]]$Arguments = @()
        )

        $lines = New-Object 'System.Collections.Generic.List[string]'
        $cliArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Path) + @($Arguments)
        & powershell.exe @cliArguments 2>&1 | ForEach-Object { [void]$lines.Add([string]$_) }

        return [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output   = $lines.ToArray()
        }
    }
}

if (-not (Get-Command -Name 'Invoke-CpaWindowRepair' -ErrorAction SilentlyContinue)) {
    function Invoke-CpaWindowRepair {
        <#
        .SYNOPSIS
            Apply the repair through ops\catalog-seal-repair.ps1 with the same
            paths this window resolved.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)][string]$ConfigPath,
            [string]$StateDir,
            [string]$AuthDir,
            [string]$BackupRoot
        )

        $arguments = @('-ConfigPath', $ConfigPath)
        if ($StateDir) { $arguments += @('-StateDir', $StateDir) }
        if ($AuthDir) { $arguments += @('-AuthDir', $AuthDir) }
        if ($BackupRoot) { $arguments += @('-BackupRoot', $BackupRoot) }
        $arguments += '-Apply'

        return (Invoke-CpaWindowProcess -Path $cpaWindowRepairScript -Arguments $arguments)
    }
}

if (-not (Get-Command -Name 'Invoke-CpaWindowGuard' -ErrorAction SilentlyContinue)) {
    function Invoke-CpaWindowGuard {
        <#
        .SYNOPSIS
            Run the read-only identity guard against the resolved context.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)][string]$ConfigPath,
            [string]$StateDir,
            [string]$AuthDir
        )

        $arguments = @('-ConfigPath', $ConfigPath)
        if ($StateDir) { $arguments += @('-StateDir', $StateDir) }
        if ($AuthDir) { $arguments += @('-AuthDir', $AuthDir) }

        return (Invoke-CpaWindowProcess -Path $cpaWindowGuardScript -Arguments $arguments)
    }
}

if (-not (Get-Command -Name 'Get-CpaWindowResultExit' -ErrorAction SilentlyContinue)) {
    function Get-CpaWindowResultExit {
        [CmdletBinding()]
        param($Result)

        if ($null -eq $Result) { return $null }
        return $Result.ExitCode
    }
}

if (-not (Get-Command -Name 'Get-CpaWindowResultLines' -ErrorAction SilentlyContinue)) {
    function Get-CpaWindowResultLines {
        [CmdletBinding()]
        param($Result)

        if ($null -eq $Result) { return @() }
        return @($Result.Output)
    }
}

if (-not (Get-Command -Name 'Write-CpaWindowJson' -ErrorAction SilentlyContinue)) {
    function Write-CpaWindowJson {
        <#
        .SYNOPSIS
            Write an ordered object as UTF-8 without BOM, LF line endings.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)][string]$Path,
            [Parameter(Mandatory = $true)]$Value
        )

        $json = ($Value | ConvertTo-Json -Depth 12) -replace "`r`n", "`n"
        $encoding = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($Path, $json + "`n", $encoding)
    }
}

if (-not (Get-Command -Name 'Get-CpaWindowPlan' -ErrorAction SilentlyContinue)) {
    function Get-CpaWindowPlan {
        <#
        .SYNOPSIS
            Compute the repair plan from a resolved catalog context.
        .DESCRIPTION
            Uses the same library calls and the same three predicates as
            ops\catalog-seal-repair.ps1: a record needs patching when its owner's
            current seal differs, or when it is still blocked or deleted. An id
            with no owner stays unresolved and untouched.
        .OUTPUTS
            { Records; Patch; Unchanged; Unresolved; CurrentSourceSeal;
              NewSourceSeal; SourceSealChanged }
        #>
        [CmdletBinding()]
        param([Parameter(Mandatory = $true)]$Context)

        $entries = @(Get-CatalogRecordList -State $Context.State)
        $patch = New-Object 'System.Collections.Generic.List[object]'
        $unresolved = New-Object 'System.Collections.Generic.List[string]'
        $unchanged = 0

        foreach ($entry in $entries) {
            if (-not $entry.Id) {
                $unchanged++
                continue
            }

            $record = $entry.Record
            $owner = Get-CatalogRecordOwner -RecordId $entry.Id -ConfigPath $Context.ConfigPath -SourceFiles $Context.SourceFiles -Keys $Context.Index
            if (-not $owner -or -not $Context.Seals.ContainsKey($owner)) {
                [void]$unresolved.Add($entry.Id)
                $unchanged++
                continue
            }

            $recordSeal = [string](Get-CatalogValue -Object $record -Name 'file_seal' -Default '')
            $blocked = [bool](Get-CatalogValue -Object $record -Name 'blocked' -Default $false)
            $deleted = [bool](Get-CatalogValue -Object $record -Name 'deleted' -Default $false)

            if (($recordSeal -eq $Context.Seals[$owner]) -and (-not $blocked) -and (-not $deleted)) {
                $unchanged++
                continue
            }

            [void]$patch.Add([pscustomobject]@{
                    Id     = $entry.Id
                    Owner  = $owner
                    Seal   = $Context.Seals[$owner]
                    Kind   = [string](Get-CatalogValue -Object $record -Name 'kind' -Default '')
                    Family = [string](Get-CatalogValue -Object $record -Name 'family' -Default '')
                })
        }

        $currentSourceSeal = [string](Get-CatalogValue -Object $Context.State -Name 'source_seal' -Default '')
        $newSourceSeal = Get-CatalogSourceSeal -Key $Context.Key -Files $Context.SourceFiles

        return [pscustomobject]@{
            Records           = $entries.Count
            Patch             = $patch.ToArray()
            Unchanged         = $unchanged
            Unresolved        = $unresolved.ToArray()
            CurrentSourceSeal = $currentSourceSeal
            NewSourceSeal     = $newSourceSeal
            SourceSealChanged = ($currentSourceSeal -ne $newSourceSeal)
        }
    }
}

if (-not (Get-Command -Name 'Get-CpaWindowServiceStates' -ErrorAction SilentlyContinue)) {
    function Get-CpaWindowServiceStates {
        <#
        .SYNOPSIS
            Current status of every named service, keyed by name.
        #>
        [CmdletBinding()]
        param([string[]]$Names)

        $states = [ordered]@{}
        foreach ($name in @($Names)) { $states[$name] = [string](Get-CpaStackServiceState -Name $name) }
        return $states
    }
}

if (-not (Get-Command -Name 'New-CpaWindowBackup' -ErrorAction SilentlyContinue)) {
    function New-CpaWindowBackup {
        <#
        .SYNOPSIS
            Copy everything the window may change into a fresh backup folder.
        .DESCRIPTION
            The folder holds state\ (a recursive copy of the catalog state
            directory, layout preserved), the gate anchor and config.yaml beside
            it, auths\ (every auth JSON, relative layout preserved) and
            manifest.json with one SHA-256 per backed-up file. config.yaml and
            the auth JSONs are evidence only: the window never writes to them.
        .OUTPUTS
            { Dir; Manifest; Files }
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)]$Context,
            [Parameter(Mandatory = $true)][string]$BackupRoot
        )

        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupDir = Join-Path $BackupRoot $stamp
        $suffix = 1
        while (Test-Path -LiteralPath $backupDir) {
            $suffix++
            $backupDir = Join-Path $BackupRoot ($stamp + '-' + $suffix)
        }
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

        $files = New-Object 'System.Collections.Generic.List[object]'
        $addEntry = {
            param([string]$Role, [string]$Source, [string]$BackupPath)
            $hash = (Get-FileHash -LiteralPath $BackupPath -Algorithm SHA256).Hash.ToLowerInvariant()
            [void]$files.Add([pscustomobject]@{
                    Role   = $Role
                    Source = $Source
                    File   = $BackupPath.Substring($backupDir.Length).TrimStart('\')
                    Sha256 = $hash
                    Bytes  = (Get-Item -LiteralPath $BackupPath).Length
                })
        }

        # 1. the catalog state directory, recursive, relative layout preserved
        $stateBackup = Join-Path $backupDir 'state'
        New-Item -ItemType Directory -Path $stateBackup -Force | Out-Null
        if (Test-Path -LiteralPath $Context.StateDir -PathType Container) {
            Get-ChildItem -LiteralPath $Context.StateDir -Force |
                Copy-Item -Destination $stateBackup -Recurse -Force
        }
        foreach ($item in @(Get-ChildItem -LiteralPath $stateBackup -Recurse -File -Force)) {
            $relative = $item.FullName.Substring($stateBackup.Length).TrimStart('\')
            & $addEntry 'state' (Join-Path $Context.StateDir $relative) $item.FullName
        }

        # 2. the gate anchor beside the config, and the config itself
        $anchorLeaf = Split-Path -Leaf $Context.AnchorPath
        $anchorBackup = Join-Path $backupDir $anchorLeaf
        Copy-Item -LiteralPath $Context.AnchorPath -Destination $anchorBackup -Force
        & $addEntry 'gate-anchor' $Context.AnchorPath $anchorBackup

        $configLeaf = Split-Path -Leaf $Context.ConfigPath
        $configBackup = Join-Path $backupDir $configLeaf
        Copy-Item -LiteralPath $Context.ConfigPath -Destination $configBackup -Force
        & $addEntry 'config' $Context.ConfigPath $configBackup

        # 3. every auth JSON, relative layout preserved
        if (Test-Path -LiteralPath $Context.AuthDir -PathType Container) {
            $authRoot = Resolve-CatalogPath -Path $Context.AuthDir
            $authBackupRoot = Join-Path $backupDir 'auths'
            foreach ($item in @(Get-ChildItem -LiteralPath $authRoot -Recurse -File -Filter '*.json' -Force | Sort-Object -Property FullName)) {
                $relative = $item.FullName.Substring($authRoot.Length).TrimStart('\')
                $destination = Join-Path $authBackupRoot $relative
                $parent = Split-Path -Parent $destination
                if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                Copy-Item -LiteralPath $item.FullName -Destination $destination -Force
                & $addEntry 'auth' $item.FullName $destination
            }
        }

        $manifestPath = Join-Path $backupDir 'manifest.json'
        Write-CpaWindowJson -Path $manifestPath -Value ([ordered]@{
                window    = 'catalog-identity-repair-window'
                created   = (Get-Date).ToString('o')
                backup    = $backupDir
                config    = $Context.ConfigPath
                state_dir = $Context.StateDir
                auth_dir  = $Context.AuthDir
                files     = $files.ToArray()
            })

        return [pscustomobject]@{
            Dir      = $backupDir
            Manifest = $manifestPath
            Files    = $files.ToArray()
        }
    }
}

if (-not (Get-Command -Name 'Restore-CpaWindowBackup' -ErrorAction SilentlyContinue)) {
    function Restore-CpaWindowBackup {
        <#
        .SYNOPSIS
            Put the backed-up state directory and gate anchor back in place.
        .DESCRIPTION
            The state directory is emptied first so a file the repair added
            cannot survive the restore. config.yaml and the auth JSONs are never
            touched: they were copied for evidence only.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)][string]$BackupDir,
            [Parameter(Mandatory = $true)]$Context
        )

        $stateBackup = Join-Path $BackupDir 'state'
        if (-not (Test-Path -LiteralPath $stateBackup -PathType Container)) {
            throw "backup state directory missing: $stateBackup"
        }
        if (Test-Path -LiteralPath $Context.StateDir -PathType Container) {
            Get-ChildItem -LiteralPath $Context.StateDir -Force |
                Remove-Item -Recurse -Force -ErrorAction Stop
        }
        else {
            New-Item -ItemType Directory -Path $Context.StateDir -Force | Out-Null
        }
        Get-ChildItem -LiteralPath $stateBackup -Force |
            Copy-Item -Destination $Context.StateDir -Recurse -Force -ErrorAction Stop

        $anchorLeaf = Split-Path -Leaf $Context.AnchorPath
        $anchorBackup = Join-Path $BackupDir $anchorLeaf
        if (-not (Test-Path -LiteralPath $anchorBackup -PathType Leaf)) {
            throw "backup gate anchor missing: $anchorBackup"
        }
        Copy-Item -LiteralPath $anchorBackup -Destination $Context.AnchorPath -Force -ErrorAction Stop

        return $true
    }
}

if (-not (Get-Command -Name 'New-CpaWindowRecord' -ErrorAction SilentlyContinue)) {
    function New-CpaWindowRecord {
        <#
        .SYNOPSIS
            Build the window.json object for a success or a rollback.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)][string]$Mode,
            [Parameter(Mandatory = $true)]$Context,
            [Parameter(Mandatory = $true)]$Plan,
            [Parameter(Mandatory = $true)][string]$BackupRoot,
            [string]$BackupDir = '',
            [string]$ManifestPath = '',
            $StatesBefore = $null,
            $StatesAfter = $null,
            $RepairResult = $null,
            $GuardResult = $null,
            [Parameter(Mandatory = $true)][datetime]$StartedAt,
            [Parameter(Mandatory = $true)][datetime]$FinishedAt,
            [bool]$Rollback = $false,
            [string]$FailingStep = '',
            [string]$FailingMessage = '',
            [string]$RestoreResult = '',
            [string]$ServicesResult = ''
        )

        return [ordered]@{
            window                  = 'catalog-identity-repair-window'
            mode                    = $Mode
            rollback                = $Rollback
            started_at              = $StartedAt.ToString('o')
            finished_at             = $FinishedAt.ToString('o')
            config                  = $Context.ConfigPath
            state_dir               = $Context.StateDir
            auth_dir                = $Context.AuthDir
            backup_root             = $BackupRoot
            backup                  = $BackupDir
            manifest                = $ManifestPath
            plan                    = [ordered]@{
                records             = $Plan.Records
                to_patch            = @($Plan.Patch).Count
                unchanged           = $Plan.Unchanged
                unresolved          = @($Plan.Unresolved).Count
                source_seal_changed = [bool]$Plan.SourceSealChanged
            }
            repair                  = [ordered]@{
                exit_code = (Get-CpaWindowResultExit -Result $RepairResult)
                output    = @(Get-CpaWindowResultLines -Result $RepairResult)
            }
            guard                   = [ordered]@{
                exit_code = (Get-CpaWindowResultExit -Result $GuardResult)
                output    = @(Get-CpaWindowResultLines -Result $GuardResult)
            }
            services                = [ordered]@{
                before = $StatesBefore
                after  = $StatesAfter
            }
            failing_step            = $FailingStep
            failing_error           = $FailingMessage
            restore                 = $RestoreResult
            services_after_rollback = $ServicesResult
        }
    }
}

if (-not (Get-Command -Name 'Write-CpaWindowPlan' -ErrorAction SilentlyContinue)) {
    function Write-CpaWindowPlan {
        <#
        .SYNOPSIS
            Report the plan in the same shape the repair tool reports it.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)]$Context,
            [Parameter(Mandatory = $true)]$Plan,
            [Parameter(Mandatory = $true)][string]$Mode,
            [Parameter(Mandatory = $true)][string]$BackupRoot
        )

        $stopOrder = @(Get-CpaStackServiceOrder -Action 'stop')
        $startOrder = @(Get-CpaStackServiceOrder -Action 'start')

        Write-CatalogReport "catalog: $($Context.CatalogPath)"
        Write-CatalogReport "auth directory: $($Context.AuthDir)"
        Write-CatalogReport "mode: $Mode"
        Write-CatalogReport "records total: $($Plan.Records)"
        Write-CatalogReport "records to patch: $(@($Plan.Patch).Count)"
        foreach ($item in @($Plan.Patch)) {
            Write-CatalogReport "  $($item.Id) $($item.Kind) $($item.Family) -> $($item.Owner)"
        }
        Write-CatalogReport "records unchanged: $($Plan.Unchanged)"
        if (@($Plan.Unresolved).Count -gt 0) {
            Write-CatalogReport "unresolved (no owner, left untouched): $(@($Plan.Unresolved).Count)"
            foreach ($id in @($Plan.Unresolved)) { Write-CatalogReport "  $id" }
        }
        if ($Plan.SourceSealChanged) {
            Write-CatalogReport 'source seal: differs from the sealed source files, the repair would rewrite it'
        }
        else {
            Write-CatalogReport 'source seal: unchanged'
        }
        Write-CatalogReport "backup root: $BackupRoot"
        Write-CatalogReport ("service actions: stop " + ($stopOrder -join ', ') +
            '; run catalog-seal-repair.ps1 -Apply; start ' + ($startOrder -join ', ') +
            '; verify with catalog-identity-guard.ps1')
    }
}

function Invoke-CatalogIdentityWindow {
    <#
    .SYNOPSIS
        Drive the catalog identity maintenance window and return its exit code.
    .OUTPUTS
        0 success or deliberate no-op, 1 failure/rollback, 2 precondition.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$StateDir,
        [string]$AuthDir,
        [string]$BackupRoot,
        [int]$ReadyTimeoutSeconds = 90,
        [int]$StopTimeoutSeconds = 30,
        [switch]$Apply
    )

    $startedAt = Get-Date
    $mode = 'dry-run'
    if ($Apply) { $mode = 'apply' }

    # a. preflight: context, gate anchor, resolvable services, the plan.
    $context = Resolve-CatalogContext -ConfigPath $ConfigPath -StateDir $StateDir -AuthDir $AuthDir
    if (-not $context.Ok) {
        Write-CatalogReport $context.Message
        return 2
    }
    if (-not [System.IO.File]::Exists($context.AnchorPath)) {
        Write-CatalogReport "precondition failed: gate anchor missing: $($context.AnchorPath)"
        return 2
    }

    $serviceNames = @(Get-CpaStackServiceOrder -Action 'start')
    foreach ($name in $serviceNames) {
        $state = [string](Get-CpaStackServiceState -Name $name)
        if ($state -eq 'NotInstalled') {
            Write-CatalogReport "precondition failed: Windows service not found: $name"
            return 2
        }
    }

    if ($BackupRoot) {
        $backupRootPath = Resolve-CatalogPath -Path $BackupRoot -Base $context.ConfigDir
    }
    else {
        $backupRootPath = Join-Path $context.ConfigDir '.catalog-repair-windows'
    }

    $plan = Get-CpaWindowPlan -Context $context
    Write-CpaWindowPlan -Context $context -Plan $plan -Mode $mode -BackupRoot $backupRootPath

    if (-not $Apply) {
        Write-CatalogReport ("summary: mode=dry-run records=$($plan.Records) to_patch=$(@($plan.Patch).Count) unchanged=$($plan.Unchanged) unresolved=$(@($plan.Unresolved).Count) writes=0 stops=0 exit=0")
        return 0
    }

    $planPatches = @($plan.Patch).Count
    if (($planPatches -eq 0) -and (-not $plan.SourceSealChanged)) {
        $noopGuard = Invoke-CpaWindowGuard -ConfigPath $context.ConfigPath -StateDir $context.StateDir -AuthDir $context.AuthDir
        if ((Get-CpaWindowResultExit -Result $noopGuard) -eq 0) {
            Write-CatalogReport ("no-op: catalog identity already consistent (records=$($plan.Records) to_patch=0) and the guard passed; no service stopped, nothing written")
            return 0
        }
        Write-CatalogReport "note: nothing to patch, but the guard reported exit $(Get-CpaWindowResultExit -Result $noopGuard); the window will run and roll back if the guard keeps failing"
    }

    $statesBefore = Get-CpaWindowServiceStates -Names $serviceNames
    $listenerPorts = @(8317, 8318, 18317)

    # b. backup
    $backup = $null
    try {
        $backup = New-CpaWindowBackup -Context $context -BackupRoot $backupRootPath
        Write-CatalogReport "backup: $($backup.Dir) ($(@($backup.Files).Count) files)"
    }
    catch {
        Write-CatalogReport ('FAIL: backup failed, nothing was stopped: ' + $_.Exception.Message)
        return 1
    }
    $windowJsonPath = Join-Path $backup.Dir 'window.json'

    $failure = $null
    $repairResult = $null
    $guardResult = $null

    # c. stop Manager -> Keeper -> Core, then wait for the listeners to drain
    try {
        foreach ($name in @(Get-CpaStackServiceOrder -Action 'stop')) {
            [void](Invoke-CpaStackServiceAction -Name $name -Action 'stop')
        }
        $drain = Wait-CpaStackListenerDrain -Ports $listenerPorts -TimeoutSeconds $StopTimeoutSeconds
        if (-not $drain.Drained) {
            $failure = [pscustomobject]@{
                Step    = 'stop-drain'
                Message = ('listeners still bound after the stop: ' + (@($drain.Listening) -join ', '))
            }
        }
    }
    catch {
        $failure = [pscustomobject]@{ Step = 'stop'; Message = $_.Exception.Message }
    }
    if ($failure) { Write-CatalogReport "step stop failed: $($failure.Message)" }

    # d. apply the repair through the existing tool
    if (-not $failure) {
        try {
            $repairResult = Invoke-CpaWindowRepair -ConfigPath $context.ConfigPath `
                -StateDir $context.StateDir `
                -AuthDir $context.AuthDir `
                -BackupRoot (Join-Path $backup.Dir 'repair')
        }
        catch {
            $failure = [pscustomobject]@{ Step = 'repair'; Message = $_.Exception.Message }
        }
        if (-not $failure) {
            foreach ($line in @(Get-CpaWindowResultLines -Result $repairResult)) {
                Write-CatalogReport "  catalog-seal-repair: $line"
            }
            if ((Get-CpaWindowResultExit -Result $repairResult) -ne 0) {
                $failure = [pscustomobject]@{
                    Step    = 'repair'
                    Message = "catalog-seal-repair.ps1 exited $(Get-CpaWindowResultExit -Result $repairResult)"
                }
            }
        }
        if ($failure) { Write-CatalogReport "step repair failed: $($failure.Message)" }
    }

    # e. start Core -> Keeper -> Manager, then poll readiness
    if (-not $failure) {
        try {
            foreach ($name in @(Get-CpaStackServiceOrder -Action 'start')) {
                [void](Invoke-CpaStackServiceAction -Name $name -Action 'start')
            }
            $ready = Wait-CpaStackReadiness -Checks (Get-CpaStackReadinessChecks) -TimeoutSeconds $ReadyTimeoutSeconds
            if (-not $ready.Ready) {
                $failure = [pscustomobject]@{
                    Step    = 'readiness'
                    Message = ('readiness failed: ' + (@($ready.Failed) -join ', '))
                }
            }
        }
        catch {
            $failure = [pscustomobject]@{ Step = 'start'; Message = $_.Exception.Message }
        }
        if ($failure) { Write-CatalogReport "step start failed: $($failure.Message)" }
    }

    # f. verify with the read-only guard
    if (-not $failure) {
        try {
            $guardResult = Invoke-CpaWindowGuard -ConfigPath $context.ConfigPath -StateDir $context.StateDir -AuthDir $context.AuthDir
        }
        catch {
            $failure = [pscustomobject]@{ Step = 'guard'; Message = $_.Exception.Message }
        }
        if (-not $failure) {
            foreach ($line in @(Get-CpaWindowResultLines -Result $guardResult)) {
                Write-CatalogReport "  catalog-identity-guard: $line"
            }
            if ((Get-CpaWindowResultExit -Result $guardResult) -ne 0) {
                $failure = [pscustomobject]@{
                    Step    = 'guard'
                    Message = "catalog-identity-guard.ps1 exited $(Get-CpaWindowResultExit -Result $guardResult)"
                }
            }
        }
        if ($failure) { Write-CatalogReport "step guard failed: $($failure.Message)" }
    }

    # g. success
    if (-not $failure) {
        $statesAfter = Get-CpaWindowServiceStates -Names $serviceNames
        $record = New-CpaWindowRecord -Mode $mode -Context $context -Plan $plan `
            -BackupRoot $backupRootPath -BackupDir $backup.Dir -ManifestPath $backup.Manifest `
            -StatesBefore $statesBefore -StatesAfter $statesAfter `
            -RepairResult $repairResult -GuardResult $guardResult `
            -StartedAt $startedAt -FinishedAt (Get-Date)
        Write-CpaWindowJson -Path $windowJsonPath -Value $record
        Write-CatalogReport ("window: ok mode=apply records=$($plan.Records) patched=$planPatches rollback=false repair=$(Get-CpaWindowResultExit -Result $repairResult) guard=$(Get-CpaWindowResultExit -Result $guardResult) backup=$($backup.Dir) exit=0")
        return 0
    }

    # rollback: restore first, then bring the stack back, always both attempts
    $restoreResult = 'not-attempted'
    try {
        [void](Restore-CpaWindowBackup -BackupDir $backup.Dir -Context $context)
        $restoreResult = 'restored'
    }
    catch {
        $restoreResult = 'failed: ' + $_.Exception.Message
    }

    $servicesResult = 'not-attempted'
    try {
        foreach ($name in @(Get-CpaStackServiceOrder -Action 'start')) {
            [void](Invoke-CpaStackServiceAction -Name $name -Action 'start')
        }
        $ready = Wait-CpaStackReadiness -Checks (Get-CpaStackReadinessChecks) -TimeoutSeconds $ReadyTimeoutSeconds
        if ($ready.Ready) {
            $servicesResult = 'running'
        }
        else {
            $servicesResult = 'not-ready: ' + (@($ready.Failed) -join ', ')
        }
    }
    catch {
        $servicesResult = 'failed: ' + $_.Exception.Message
    }

    $statesAfterRollback = Get-CpaWindowServiceStates -Names $serviceNames
    $record = New-CpaWindowRecord -Mode $mode -Context $context -Plan $plan `
        -BackupRoot $backupRootPath -BackupDir $backup.Dir -ManifestPath $backup.Manifest `
        -StatesBefore $statesBefore -StatesAfter $statesAfterRollback `
        -RepairResult $repairResult -GuardResult $guardResult `
        -StartedAt $startedAt -FinishedAt (Get-Date) `
        -Rollback $true -FailingStep $failure.Step -FailingMessage $failure.Message `
        -RestoreResult $restoreResult -ServicesResult $servicesResult
    try {
        Write-CpaWindowJson -Path $windowJsonPath -Value $record
    }
    catch {
        Write-CatalogReport ('warning: could not write window.json: ' + $_.Exception.Message)
    }

    Write-CatalogReport ("FAIL: window step=$($failure.Step) error=$($failure.Message)")
    Write-CatalogReport ("FAIL: rollback=true restore=$restoreResult services=$servicesResult backup=$($backup.Dir)")
    Write-CatalogReport "FAIL: the backup to inspect or re-run from: $($backup.Dir)"
    return 1
}

$cpaWindowExit = Invoke-CatalogIdentityWindow `
    -ConfigPath $ConfigPath `
    -StateDir $StateDir `
    -AuthDir $AuthDir `
    -BackupRoot $BackupRoot `
    -ReadyTimeoutSeconds $ReadyTimeoutSeconds `
    -StopTimeoutSeconds $StopTimeoutSeconds `
    -Apply:([bool]$Apply)

if ($cpaCatalogSourced) {
    return $cpaWindowExit
}
exit $cpaWindowExit
