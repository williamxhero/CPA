<#
.SYNOPSIS
    Repair resource catalog records whose source file was replaced outside CPA
    Core, so that the records stop being blocked.

.DESCRIPTION
    Core seals every source file (the config file plus each auth JSON) by its
    physical file identity. When a source file is replaced behind Core's back the
    identity changes, Core marks every record of that file blocked=true, and the
    providers stay unusable.

    This tool recomputes the physical identity and file_seal of every record that
    still has an owning source file and writes back only:
      * file_seal    the freshly computed seal of the owning file
      * blocked      false
      * deleted      false (a deleted record whose source still exists is re-blocked)
    plus the catalog-wide source_seal. Record targets, incarnation/version fields,
    instance identity, the gate ledger, the gate anchor and seal.key are never
    written.

    Records without an owner are never patched. Nothing is written without
    -Apply, and -Apply first copies the whole state directory and the gate anchor
    into a timestamped backup directory.

.PARAMETER ConfigPath
    Core config file. Default: <repo root>\runtime\CPA-Core\config.yaml.

.PARAMETER StateDir
    Catalog state directory. Default: <config dir>\.resource-catalog.

.PARAMETER AuthDir
    Directory holding auth JSON files. Default: `oauth.auth-dir` from the config
    file, else <config dir>\auths.

.PARAMETER BackupRoot
    Parent of the timestamped backup directories. Default:
    <config dir>\.catalog-backups.

.PARAMETER ServiceName
    Windows service that must not be running. Default: LocalCPA.

.PARAMETER Apply
    Perform the repair. Without it the tool only reports the plan.

.EXAMPLE
    .\ops\catalog-seal-repair.ps1
    Report how many records would be repaired, without writing anything.

.EXAMPLE
    .\ops\catalog-seal-repair.ps1 -Apply
    Back up the catalog state and repair the records.

.EXAMPLE
    .\ops\catalog-seal-repair.ps1 -ConfigPath D:\other\config.yaml -AuthDir D:\other\auths -Apply

.NOTES
    Exit codes: 0 success, 1 self-check failed, 2 precondition failed.
    PowerShell 5.1, no external modules.
#>

[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$StateDir,
    [string]$AuthDir,
    [string]$BackupRoot,
    [string]$ServiceName = 'LocalCPA',
    [switch]$Apply
)

# The helpers are loaded once. When the test suite has already dot-sourced
# them, re-loading would shadow its mocks.
if (-not (Get-Command -Name 'Get-CatalogFileSeal' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'lib\CatalogIdentity.ps1')
}

$cpaCatalogSourced = ($MyInvocation.InvocationName -eq '.')
if (-not $ConfigPath) {
    $cpaCatalogRepoRoot = Split-Path -Parent $PSScriptRoot
    $ConfigPath = Join-Path $cpaCatalogRepoRoot 'runtime\CPA-Core\config.yaml'
}

function Invoke-CatalogSealRepair {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$StateDir,
        [string]$AuthDir,
        [string]$BackupRoot,
        [string]$ServiceName = 'LocalCPA',
        [switch]$Apply
    )

    # --- preconditions -----------------------------------------------------

    $cfg = Resolve-CatalogPath -Path $ConfigPath
    if (-not [System.IO.File]::Exists($cfg)) {
        Write-CatalogReport "precondition failed: config file not found: $cfg"
        return 2
    }
    $cfgDir = Split-Path -Parent $cfg

    if ($StateDir) {
        $stateDirPath = Resolve-CatalogPath -Path $StateDir -Base $cfgDir
    }
    else {
        $stateDirPath = Join-Path $cfgDir '.resource-catalog'
    }

    if ($AuthDir) {
        $authDirPath = Resolve-CatalogPath -Path $AuthDir -Base $cfgDir
    }
    else {
        $authDirPath = Resolve-CatalogAuthDir -ConfigPath $cfg
    }

    if ($BackupRoot) {
        $backupRootPath = Resolve-CatalogPath -Path $BackupRoot -Base $cfgDir
    }
    else {
        $backupRootPath = Join-Path $cfgDir '.catalog-backups'
    }

    $catalogPath = Join-Path $stateDirPath 'catalog.json'
    $keyPath = Join-Path $stateDirPath 'seal.key'
    $floorPath = Join-Path $stateDirPath 'gate-floor-v1'
    $anchorPath = Get-CatalogGateAnchorPath -ConfigPath $cfg

    $required = @(
        @{ Label = 'catalog state'; Path = $catalogPath },
        @{ Label = 'seal key'; Path = $keyPath },
        @{ Label = 'gate floor ledger'; Path = $floorPath },
        @{ Label = 'gate anchor'; Path = $anchorPath }
    )
    foreach ($item in $required) {
        if (-not [System.IO.File]::Exists($item.Path)) {
            Write-CatalogReport "precondition failed: $($item.Label) missing: $($item.Path)"
            return 2
        }
    }

    if (Test-CatalogServiceRunning -Name $ServiceName) {
        Write-CatalogReport "precondition failed: Windows service '$ServiceName' is Running; stop it before repairing the catalog"
        return 2
    }

    # --- load --------------------------------------------------------------

    $key = Get-CatalogSealKey -StateDir $stateDirPath

    $sourceFiles = @(Get-CatalogSourceFiles -ConfigPath $cfg -AuthDir $authDirPath)
    $sourceFiles = @($sourceFiles | Where-Object { [System.IO.File]::Exists($_) })
    if (-not (Test-Path -LiteralPath $authDirPath -PathType Container)) {
        Write-CatalogReport "note: auth directory not found, only the config file is sealed: $authDirPath"
    }

    $index = Get-CatalogSourceIndex -SourceFiles $sourceFiles
    $state = Read-CatalogState -Path $catalogPath

    $seals = @{}
    foreach ($file in $sourceFiles) {
        $seals[$file] = Get-CatalogFileSeal -Key $key -Path $file
    }

    # --- classify ----------------------------------------------------------

    $entries = @(Get-CatalogRecordList -State $state)
    $patch = New-Object 'System.Collections.Generic.List[object]'
    $unresolved = New-Object 'System.Collections.Generic.List[string]'
    $unchanged = 0

    foreach ($entry in $entries) {
        if (-not $entry.Id) {
            $unchanged++
            continue
        }

        $record = $entry.Record
        $owner = Get-CatalogRecordOwner -RecordId $entry.Id -ConfigPath $cfg -SourceFiles $sourceFiles -Keys $index
        if (-not $owner -or -not $seals.ContainsKey($owner)) {
            [void]$unresolved.Add($entry.Id)
            $unchanged++
            continue
        }

        $recordSeal = [string](Get-CatalogValue -Object $record -Name 'file_seal' -Default '')
        $blocked = [bool](Get-CatalogValue -Object $record -Name 'blocked' -Default $false)
        $deleted = [bool](Get-CatalogValue -Object $record -Name 'deleted' -Default $false)

        if (($recordSeal -eq $seals[$owner]) -and (-not $blocked) -and (-not $deleted)) {
            $unchanged++
            continue
        }

        [void]$patch.Add([pscustomobject]@{
            Id     = $entry.Id
            Record = $record
            Owner  = $owner
            Seal   = $seals[$owner]
            Kind   = [string](Get-CatalogValue -Object $record -Name 'kind' -Default '')
            Family = [string](Get-CatalogValue -Object $record -Name 'family' -Default '')
        })
    }

    $currentSourceSeal = [string](Get-CatalogValue -Object $state -Name 'source_seal' -Default '')
    $newSourceSeal = Get-CatalogSourceSeal -Key $key -Files $sourceFiles

    # --- report ------------------------------------------------------------

    $mode = 'dry-run'
    if ($Apply) { $mode = 'apply' }

    # The tool requires the service to be stopped and therefore cannot observe
    # the post-start state itself; print the exact follow-up command instead.
    $guardPath = Join-Path $PSScriptRoot 'catalog-identity-guard.ps1'
    $guardCommand = 'powershell -NoProfile -File "' + $guardPath + '" -ConfigPath "' + $cfg + '"'

    Write-CatalogReport "catalog: $catalogPath"
    Write-CatalogReport "auth directory: $authDirPath"
    Write-CatalogReport "source files sealed: $($sourceFiles.Count)"
    Write-CatalogReport "mode: $mode"
    Write-CatalogReport "records total: $($entries.Count)"
    Write-CatalogReport "records to patch: $($patch.Count)"
    Write-CatalogReport "records unchanged: $unchanged"
    foreach ($item in $patch) {
        Write-CatalogReport "  $($item.Id) $($item.Kind) $($item.Family) -> $($item.Owner)"
    }
    if ($unresolved.Count -gt 0) {
        Write-CatalogReport "unresolved (no owner, left untouched): $($unresolved.Count)"
        foreach ($id in $unresolved) {
            Write-CatalogReport "  $id"
        }
    }

    if (-not $Apply) {
        Write-CatalogReport ("summary: mode=dry-run records=$($entries.Count) to_patch=$($patch.Count) unchanged=$unchanged unresolved=$($unresolved.Count) writes=0")
        return 0
    }

    # --- apply -------------------------------------------------------------

    $needWrite = ($patch.Count -gt 0) -or ($currentSourceSeal -ne $newSourceSeal)
    if (-not $needWrite) {
        Write-CatalogReport ("summary: mode=apply records=$($entries.Count) patched=0 unchanged=$unchanged unresolved=$($unresolved.Count) state=already-consistent writes=0")
        Write-CatalogReport "next: start the $ServiceName service, then verify the catalog identity with:"
        Write-CatalogReport "  $guardCommand"
        return 0
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupDir = Join-Path $backupRootPath $stamp
    $suffix = 1
    while (Test-Path -LiteralPath $backupDir) {
        $suffix++
        $backupDir = Join-Path $backupRootPath ($stamp + '-' + $suffix)
    }
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    Get-ChildItem -LiteralPath $stateDirPath -Force |
        Copy-Item -Destination $backupDir -Recurse -Force
    Copy-Item -LiteralPath $anchorPath -Destination (Join-Path $backupDir (Split-Path -Leaf $anchorPath)) -Force
    Write-CatalogReport "backup: $backupDir"

    foreach ($item in $patch) {
        Set-CatalogValue -Object $item.Record -Name 'file_seal' -Value $item.Seal
        Set-CatalogValue -Object $item.Record -Name 'blocked' -Value $false
        Set-CatalogValue -Object $item.Record -Name 'deleted' -Value $false
    }
    Set-CatalogValue -Object $state -Name 'source_seal' -Value $newSourceSeal
    Write-CatalogState -Path $catalogPath -State $state

    # --- self-check --------------------------------------------------------

    $expected = @{}
    foreach ($item in $patch) {
        $expected[$item.Id] = $item.Seal
    }

    $failures = New-Object 'System.Collections.Generic.List[string]'
    $reloaded = Read-CatalogState -Path $catalogPath
    foreach ($entry in @(Get-CatalogRecordList -State $reloaded)) {
        if (-not $expected.ContainsKey($entry.Id)) { continue }
        $seal = [string](Get-CatalogValue -Object $entry.Record -Name 'file_seal' -Default '')
        $blocked = [bool](Get-CatalogValue -Object $entry.Record -Name 'blocked' -Default $false)
        if ($seal -ne $expected[$entry.Id]) {
            [void]$failures.Add("${entry.Id}: file_seal on disk is '$seal', expected '$($expected[$entry.Id])'")
        }
        if ($blocked) {
            [void]$failures.Add("${entry.Id}: still blocked after write")
        }
    }
    $reloadedSourceSeal = [string](Get-CatalogValue -Object $reloaded -Name 'source_seal' -Default '')
    if ($reloadedSourceSeal -ne $newSourceSeal) {
        [void]$failures.Add("source_seal on disk is '$reloadedSourceSeal', expected '$newSourceSeal'")
    }

    if ($failures.Count -gt 0) {
        foreach ($failure in $failures) {
            Write-CatalogReport "self-check failed: $failure"
        }
        Write-CatalogReport ("summary: mode=apply records=$($entries.Count) patched=$($patch.Count) self_check=failed exit=1")
        return 1
    }

    Write-CatalogReport "self-check: ok ($($patch.Count) patched records sealed and unblocked)"
    Write-CatalogReport ("summary: mode=apply records=$($entries.Count) patched=$($patch.Count) unchanged=$unchanged unresolved=$($unresolved.Count) backup=$backupDir exit=0")
    Write-CatalogReport "next: start the $ServiceName service, then verify the catalog identity with:"
    Write-CatalogReport "  $guardCommand"
    return 0
}

$cpaCatalogExit = Invoke-CatalogSealRepair `
    -ConfigPath $ConfigPath `
    -StateDir $StateDir `
    -AuthDir $AuthDir `
    -BackupRoot $BackupRoot `
    -ServiceName $ServiceName `
    -Apply:([bool]$Apply)

if ($cpaCatalogSourced) {
    return $cpaCatalogExit
}
exit $cpaCatalogExit
