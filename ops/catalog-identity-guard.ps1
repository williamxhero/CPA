<#
.SYNOPSIS
    Read-only check that every in-use resource catalog record is sealed with the
    current physical identity of its source file and is not blocked.

.DESCRIPTION
    Reports drift between a record's file_seal and the seal Core would compute
    today, and counts in-use records that are blocked, deleted or ambiguous: an
    id that no source file mentions is not in use and is ignored, while an id
    that two or more source files mention with no unique owner is in use but not
    ready for Core. Nothing is ever written: the tool only reads the catalog
    state, the seal key, the gate anchor and the source files.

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
    Exit 0 when healthy, 1 when the catalog drifted, in-use records are blocked
    or deleted, or a record cannot be owned uniquely.

.NOTES
    Exit codes: 0 healthy, 1 drift, blocked/deleted/ambiguous in-use records,
    2 precondition failed. The summary always states readiness: `not ready
    in-use records: N`, or `not_ready=0` on the healthy line. PowerShell 5.1, no
    external modules.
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

    $context = Resolve-CatalogContext -ConfigPath $ConfigPath -StateDir $StateDir -AuthDir $AuthDir
    if (-not $context.Ok) {
        Write-CatalogReport $context.Message
        return 2
    }

    $cfg = $context.ConfigPath
    $catalogPath = $context.CatalogPath
    $authDirPath = $context.AuthDir
    $sourceFiles = $context.SourceFiles
    $index = $context.Index
    $state = $context.State
    $seals = $context.Seals

    $entries = @(Get-CatalogRecordList -State $state)
    $inUse = 0
    $blockedInUse = 0
    $deletedInUse = 0
    $ambiguousInUse = 0
    $drifted = New-Object 'System.Collections.Generic.List[object]'
    $blockedRecords = New-Object 'System.Collections.Generic.List[object]'
    $ambiguousRecords = New-Object 'System.Collections.Generic.List[object]'
    # Readiness is a set of records, never the sum of overlapping symptoms:
    # a record can be drifted, blocked and deleted at the same time.
    $notReadyIds = New-Object 'System.Collections.Generic.HashSet[string]'
    $driftByPath = [ordered]@{}

    foreach ($entry in $entries) {
        if (-not $entry.Id) { continue }
        $ownership = Get-CatalogRecordOwnership -RecordId $entry.Id -ConfigPath $cfg -SourceFiles $sourceFiles -Keys $index
        $owner = $ownership.Owner

        if (-not $owner) {
            # No candidate means the id is not in use. Two or more candidates
            # with no unique owner means it is in use, but Core cannot decide
            # which file it belongs to, so the record is already not ready.
            if ($ownership.Ambiguous) {
                $inUse++
                $ambiguousInUse++
                [void]$notReadyIds.Add($entry.Id)
                $record = $entry.Record
                [void]$ambiguousRecords.Add([pscustomobject]@{
                        Id         = $entry.Id
                        Kind       = [string](Get-CatalogValue -Object $record -Name 'kind' -Default '')
                        Family     = [string](Get-CatalogValue -Object $record -Name 'family' -Default '')
                        Candidates = @($ownership.Candidates)
                    })
            }
            continue
        }
        if (-not $seals.ContainsKey($owner)) { continue }

        $inUse++
        $record = $entry.Record
        $recordSeal = [string](Get-CatalogValue -Object $record -Name 'file_seal' -Default '')
        $blocked = [bool](Get-CatalogValue -Object $record -Name 'blocked' -Default $false)
        $deleted = [bool](Get-CatalogValue -Object $record -Name 'deleted' -Default $false)
        $kind = [string](Get-CatalogValue -Object $record -Name 'kind' -Default '')
        $family = [string](Get-CatalogValue -Object $record -Name 'family' -Default '')

        if ($blocked) {
            $blockedInUse++
            [void]$notReadyIds.Add($entry.Id)
            [void]$blockedRecords.Add([pscustomobject]@{ Id = $entry.Id; Owner = $owner; Kind = $kind; Family = $family })
        }
        if ($deleted) { $deletedInUse++; [void]$notReadyIds.Add($entry.Id) }

        if ($recordSeal -ne $seals[$owner]) {
            [void]$notReadyIds.Add($entry.Id)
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

    $notReady = $notReadyIds.Count
    $unhealthy = ($notReady -gt 0)

    if (-not $unhealthy) {
        Write-CatalogReport ("catalog identity healthy: in_use=$inUse source_files=$($sourceFiles.Count) drift=0 blocked_in_use=0 deleted_in_use=0 ambiguous_in_use=0 not_ready=0")
        return 0
    }

    # The header says what was actually found: drift is only one reason a
    # catalog can be not ready, and ambiguous in-use records have no seal to
    # compare, so they never produce drift lines.
    if ($drifted.Count -gt 0) {
        Write-CatalogReport "catalog identity drift detected"
    }
    else {
        Write-CatalogReport "catalog identity not ready"
    }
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
    if ($ambiguousInUse -gt 0) {
        Write-CatalogReport "ambiguous in-use records: $ambiguousInUse"
    }
    foreach ($item in $ambiguousRecords) {
        Write-CatalogReport "  ambiguous: $($item.Id) $($item.Kind) $($item.Family) candidates=$($item.Candidates -join ',')"
    }

    Write-CatalogReport "not ready in-use records: $notReady"
    Write-CatalogReport ("summary: in_use=$inUse drift=$($drifted.Count) blocked_in_use=$blockedInUse deleted_in_use=$deletedInUse ambiguous_in_use=$ambiguousInUse not_ready=$notReady exit=1")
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
