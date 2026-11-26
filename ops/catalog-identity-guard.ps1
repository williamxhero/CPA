<#
.SYNOPSIS
    Read-only check that every in-use resource catalog record is sealed with the
    current physical identity of its source file and is not blocked.

.DESCRIPTION
    Reports drift between a record's file_seal and the seal Core would compute
    today, and counts in-use records that are blocked or deleted. Nothing is ever
    written: the tool only reads the catalog state, the seal key, the gate anchor
    and the source files.

    Use it before and after ops\catalog-seal-repair.ps1, and from monitoring.

.PARAMETER ConfigPath
    Core config file. Default: <repo root>\runtime\CPA-Core\config.yaml.

.PARAMETER StateDir
    Catalog state directory. Default: <config dir>\.resource-catalog.

.PARAMETER AuthDir
    Directory holding auth JSON files. Default: `oauth.auth-dir` from the config
    file, else <config dir>\auths.

.EXAMPLE
    .\ops\catalog-identity-guard.ps1
    Exit 0 when healthy, 1 when the catalog drifted or records are blocked.

.NOTES
    Exit codes: 0 healthy, 1 drift or blocked in-use records, 2 precondition
    failed. PowerShell 5.1, no external modules.
#>

[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$StateDir,
    [string]$AuthDir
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

function Invoke-CatalogIdentityGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$StateDir,
        [string]$AuthDir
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

    # --- compare -----------------------------------------------------------

    $entries = @(Get-CatalogRecordList -State $state)
    $inUse = 0
    $blockedInUse = 0
    $deletedInUse = 0
    $drifted = New-Object 'System.Collections.Generic.List[object]'
    $blockedRecords = New-Object 'System.Collections.Generic.List[object]'
    $driftByPath = [ordered]@{}

    foreach ($entry in $entries) {
        if (-not $entry.Id) { continue }
        $owner = Get-CatalogRecordOwner -RecordId $entry.Id -ConfigPath $cfg -SourceFiles $sourceFiles -Keys $index
        if (-not $owner -or -not $seals.ContainsKey($owner)) { continue }

        $inUse++
        $record = $entry.Record
        $recordSeal = [string](Get-CatalogValue -Object $record -Name 'file_seal' -Default '')
        $blocked = [bool](Get-CatalogValue -Object $record -Name 'blocked' -Default $false)
        $deleted = [bool](Get-CatalogValue -Object $record -Name 'deleted' -Default $false)
        $kind = [string](Get-CatalogValue -Object $record -Name 'kind' -Default '')
        $family = [string](Get-CatalogValue -Object $record -Name 'family' -Default '')

        if ($blocked) {
            $blockedInUse++
            [void]$blockedRecords.Add([pscustomobject]@{ Id = $entry.Id; Owner = $owner; Kind = $kind; Family = $family })
        }
        if ($deleted) { $deletedInUse++ }

        if ($recordSeal -ne $seals[$owner]) {
            [void]$drifted.Add([pscustomobject]@{
                Id          = $entry.Id
                Owner       = $owner
                RecordSeal  = $recordSeal
                CurrentSeal = $seals[$owner]
            })
            if (-not $driftByPath.Contains($owner)) {
                $driftByPath[$owner] = @{ Recorded = $recordSeal; Current = $seals[$owner]; Records = 0 }
            }
            $driftByPath[$owner].Records = $driftByPath[$owner].Records + 1
        }
    }

    $unhealthy = ($drifted.Count -gt 0) -or ($blockedInUse -gt 0) -or ($deletedInUse -gt 0)

    if (-not $unhealthy) {
        Write-CatalogReport ("catalog identity healthy: in_use=$inUse source_files=$($sourceFiles.Count) drift=0 blocked_in_use=0 deleted_in_use=0")
        return 0
    }

    Write-CatalogReport "catalog identity drift detected"
    Write-CatalogReport "catalog: $catalogPath"
    Write-CatalogReport "auth directory: $authDirPath"
    Write-CatalogReport "source files sealed: $($sourceFiles.Count)"
    Write-CatalogReport "records total: $($entries.Count)"
    Write-CatalogReport "in-use records: $inUse"
    Write-CatalogReport "drifted records: $($drifted.Count)"

    foreach ($path in $driftByPath.Keys) {
        $info = $driftByPath[$path]
        $recordedPrefix = $info.Recorded
        if ($recordedPrefix.Length -gt 12) { $recordedPrefix = $recordedPrefix.Substring(0, 12) }
        if (-not $recordedPrefix) { $recordedPrefix = '(none)' }
        $currentPrefix = $info.Current.Substring(0, 12)
        Write-CatalogReport "drift: $path recorded=$recordedPrefix current=$currentPrefix records=$($info.Records)"
    }

    foreach ($item in $drifted) {
        Write-CatalogReport "  drifted record: $($item.Id) -> $($item.Owner)"
    }
    if ($blockedInUse -gt 0) {
        Write-CatalogReport "blocked in-use records: $blockedInUse"
    }
    foreach ($item in $blockedRecords) {
        Write-CatalogReport "  blocked: $($item.Id) $($item.Kind) $($item.Family) -> $($item.Owner)"
    }
    if ($deletedInUse -gt 0) {
        Write-CatalogReport "deleted in-use records: $deletedInUse"
    }

    Write-CatalogReport ("summary: in_use=$inUse drift=$($drifted.Count) blocked_in_use=$blockedInUse deleted_in_use=$deletedInUse exit=1")
    return 1
}

$cpaCatalogExit = Invoke-CatalogIdentityGuard `
    -ConfigPath $ConfigPath `
    -StateDir $StateDir `
    -AuthDir $AuthDir

if ($cpaCatalogSourced) {
    return $cpaCatalogExit
}
exit $cpaCatalogExit
