<#
.SYNOPSIS
    Probe candidate introduce commits for clean revert + mapped-test RED (L3 helper for #126).

.DESCRIPTION
    For each selected requirement, collects recent commits touching its protected files
    and first mapped test path, then for each candidate (newest first) creates a disposable
    worktree, tries `git revert --no-edit`, runs mapped tests via verify-fork-guards helpers,
    and reports the first valid candidate or why each failed.

.PARAMETER RepoPath
    Child repository checkout.

.PARAMETER Id
    Optional requirement IDs (CSV ok). Default: all P0.

.PARAMETER Priority
    Default P0 when -Id omitted.

.PARAMETER MaxCandidates
    Max commits to try per requirement (default 12).

.PARAMETER HubPath
    Hub checkout with verify-fork-guards.ps1 (for shared helpers via dot-sourcing not used;
    this script reimplements minimal test invocation by calling verify after writing temp guard).

.EXAMPLE
    powershell -File ops\probe-fork-guard-commits.ps1 -RepoPath D:\...\CPA-Core-ex -Id CORE-01
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RepoPath,
    [string[]]$Id = @(),
    [string]$Priority = 'P0',
    [int]$MaxCandidates = 12,
    [string]$HubPath = '',
    [string]$WorktreeRoot = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
if (-not $HubPath) { $HubPath = Split-Path -Parent $PSScriptRoot }
$HubPath = [IO.Path]::GetFullPath($HubPath)
$RepoPath = [IO.Path]::GetFullPath($RepoPath)
$verify = Join-Path $HubPath 'ops\verify-fork-guards.ps1'
if (-not (Test-Path -LiteralPath $verify)) { throw "missing $verify" }

if (-not $WorktreeRoot) {
    $WorktreeRoot = Join-Path ([IO.Path]::GetTempPath()) 'cpa-fork-guard-probe'
}
New-Item -ItemType Directory -Force -Path $WorktreeRoot | Out-Null

$expandedIds = New-Object System.Collections.ArrayList
foreach ($raw in @($Id)) {
    if ([string]::IsNullOrWhiteSpace($raw)) { continue }
    foreach ($part in @($raw -split ',')) {
        $part = $part.Trim()
        if ($part) { [void]$expandedIds.Add($part) }
    }
}
$Id = @($expandedIds)

$registryPath = Join-Path $RepoPath 'docs\fork\requirements.json'
$jsonDoc = [IO.File]::ReadAllText($registryPath) | ConvertFrom-Json
$selected = New-Object System.Collections.ArrayList
foreach ($req in @($jsonDoc.requirements)) {
    if ($null -eq $req) { continue }
    if ($req.PSObject.Properties['retired'] -and $req.retired) { continue }
    if ($Id.Count -gt 0) {
        if ($Id -notcontains [string]$req.id) { continue }
    }
    elseif ($Priority -and [string]$req.priority -ne $Priority) { continue }
    [void]$selected.Add($req)
}

function Get-CandidateCommits {
    param($Requirement, [string]$Repo, [int]$Limit)
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($f in @($Requirement.files)) {
        $f = [string]$f
        if ([string]::IsNullOrWhiteSpace($f)) { continue }
        if ($f.StartsWith('hub:')) { continue }
        $paths.Add(($f -replace '\\', '/').TrimStart('./'))
    }
    foreach ($t in @($Requirement.tests)) {
        $t = [string]$t
        if ([string]::IsNullOrWhiteSpace($t)) { continue }
        if ($t.StartsWith('hub:')) { continue }
        $left = ($t.Split([string[]]@('::'), 2, [StringSplitOptions]::None)[0]).TrimStart('.', '/', '\')
        if ($left -and $left -ne '.') { $paths.Add(($left -replace '\\', '/')) }
    }
    $unique = @($paths | Select-Object -Unique)
    $commits = New-Object System.Collections.Generic.List[string]
    if ($unique.Count -eq 0) { return @() }
    $logArgs = @('-C', $Repo, 'log', '--format=%H', "-n$Limit", '--') + $unique
    $out = & git @logArgs 2>$null
    foreach ($line in @($out)) {
        $h = ([string]$line).Trim()
        if ($h -and -not $commits.Contains($h)) { $commits.Add($h) }
    }
    return @($commits)
}

$results = New-Object System.Collections.ArrayList
foreach ($req in $selected) {
    $id = [string]$req.id
    Write-Host ("probing {0}..." -f $id)
    $candidates = @(Get-CandidateCommits -Requirement $req -Repo $RepoPath -Limit $MaxCandidates)
    $found = $null
    $attempts = New-Object System.Collections.ArrayList
    foreach ($commit in $candidates) {
        # Stash current guard, write only this candidate, invoke verify -Id, restore.
        $backup = [IO.File]::ReadAllText($registryPath)
        try {
            $doc = $backup | ConvertFrom-Json
            foreach ($item in @($doc.requirements)) {
                if ([string]$item.id -ne $id) { continue }
                if (-not $item.guard) { $item | Add-Member -NotePropertyName guard -NotePropertyValue ([pscustomobject]@{}) -Force }
                $item.guard | Add-Member -NotePropertyName revert_commits -NotePropertyValue @($commit) -Force
                # clear verified so verify does not short-circuit (it doesn't today)
                if ($item.guard.PSObject.Properties['verified']) {
                    $item.guard.PSObject.Properties.Remove('verified')
                }
            }
            $utf8 = [Text.UTF8Encoding]::new($false)
            [IO.File]::WriteAllText($registryPath, (($doc | ConvertTo-Json -Depth 12) + "`n"), $utf8)
            $out = & powershell.exe -NoProfile -File $verify -RepoPath $RepoPath -Id $id -HubPath $HubPath -WorktreeRoot $WorktreeRoot -Json 2>&1
            $code = $LASTEXITCODE
            $text = ($out | Out-String)
            $verdict = 'error'
            try {
                $parsed = $text | ConvertFrom-Json
                if ($parsed.results -and $parsed.results.Count -gt 0) {
                    $verdict = [string]$parsed.results[0].verdict
                }
            }
            catch {
                if ($text -match '"verdict"\s*:\s*"([^"]+)"') { $verdict = $Matches[1] }
            }
            $short = (& git -C $RepoPath rev-parse --short $commit).Trim()
            Write-Host ("  {0} -> {1} (exit {2})" -f $short, $verdict, $code)
            [void]$attempts.Add([pscustomobject]@{ commit = $commit; short = $short; verdict = $verdict; exit = $code })
            if ($verdict -eq 'valid') {
                $found = $commit
                break
            }
        }
        finally {
            [IO.File]::WriteAllText($registryPath, $backup, [Text.UTF8Encoding]::new($false))
        }
    }
    [void]$results.Add([pscustomobject]@{
            id         = $id
            found      = $found
            candidates = $candidates.Count
            attempts   = @($attempts)
        })
}

if ($Json) {
    Write-Output (($results | ConvertTo-Json -Depth 8))
}
else {
    foreach ($r in $results) {
        if ($r.found) {
            Write-Host ("{0}: VALID candidate {1}" -f $r.id, $r.found)
        }
        else {
            Write-Host ("{0}: no valid revert candidate in top {1}" -f $r.id, $r.candidates)
        }
    }
}
