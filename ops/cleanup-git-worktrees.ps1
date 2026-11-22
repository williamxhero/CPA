<#
.SYNOPSIS
    Remove git worktrees without recursing through junctions or symlinks.

.DESCRIPTION
    A worktree is deleted only when `git worktree list --porcelain` of its
    owning repository names it. Recursive deletes over a directory that
    contains a reparse point (junction or symlink) can empty the linked
    checkout instead of removing the link. This script unlinks reparse points
    itself and then lets git remove the worktree.

    The default scope is stale registrations only: run without -Worktree and
    the script prunes registered worktrees whose path no longer exists. Pass
    -Worktree for each registered checkout that should actually be removed.
    Nothing is deleted without -Apply.

.PARAMETER Repository
    Primary checkout of each repository to inspect, for example
    D:\WILL\AGENT\CPA\CPA-Manager-Plus-ex.

.PARAMETER Worktree
    Registered worktree path to remove. Must match a path reported by
    `git worktree list`. Relative paths are resolved against the current
    location.

.PARAMETER Apply
    Perform the removal. Without it the script only reports the plan.

.PARAMETER Force
    Remove a worktree with uncommitted changes. Use only after confirming the
    changes are disposable.

.PARAMETER PruneMissing
    Run `git worktree prune` for registrations whose path is already gone.

.EXAMPLE
    .\ops\cleanup-git-worktrees.ps1 -Repository D:\WILL\AGENT\CPA\CPA-Manager-Plus-ex
    Report stale registrations and every registered worktree without deleting.

.EXAMPLE
    .\ops\cleanup-git-worktrees.ps1 -Repository D:\WILL\AGENT\CPA\CPA-Manager-Plus-ex `
        -Worktree C:\Users\will\AppData\Local\Temp\cpa-60-7ce20ff93\58-join-baseline\manager -Apply
    Unlink reparse points inside that registered worktree, then remove it.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string[]]$Repository,
    [string[]]$Worktree = @(),
    [switch]$Apply,
    [switch]$Force,
    [switch]$PruneMissing
)

$ErrorActionPreference = 'Stop'
$script:Failed = $false

function Write-Result([string]$Level, [string]$Message) {
    Write-Host ('[{0}] {1}' -f $Level, $Message)
    if ($Level -eq 'FAIL') { $script:Failed = $true }
}

function Get-FullPath([string]$Path) {
    if ([IO.Path]::IsPathRooted($Path)) {
        $full = [IO.Path]::GetFullPath($Path)
    }
    else {
        $full = [IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $Path))
    }
    return $full.TrimEnd('\', '/')
}

function Convert-ToForwardSlashes([string]$Path) {
    return $Path.Replace('\', '/')
}

function Test-SamePath([string]$Left, [string]$Right) {
    return [string]::Equals(
        $Left.TrimEnd('\', '/'),
        $Right.TrimEnd('\', '/'),
        [StringComparison]::OrdinalIgnoreCase
    )
}

# Read worktree registrations without relying on localized git output.
function Get-Worktrees([string]$RepoRoot) {
    $lines = & git -C $RepoRoot worktree list --porcelain 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git worktree list failed for $RepoRoot" }

    $entries = @()
    $current = $null
    foreach ($line in $lines) {
        if ($line -like 'worktree *') {
            if ($null -ne $current) { $entries += $current }
            $current = [pscustomobject]@{
                Path     = $line.Substring('worktree '.Length).Trim()
                Branch   = ''
                Head     = ''
                Detached = $false
                Prunable = $false
            }
        }
        elseif ($null -eq $current) {
            continue
        }
        elseif ($line -like 'branch *') {
            $current.Branch = $line.Substring('branch '.Length).Trim()
        }
        elseif ($line -like 'HEAD *') {
            $current.Head = $line.Substring('HEAD '.Length).Trim()
        }
        elseif ($line -eq 'detached') {
            $current.Detached = $true
        }
        elseif ($line -like 'prunable*') {
            $current.Prunable = $true
        }
    }
    if ($null -ne $current) { $entries += $current }
    return @($entries)
}

# Walk the tree without ever descending into a reparse point. Get-ChildItem
# -Recurse follows junctions in some Windows PowerShell versions, so the walk
# uses Directory.EnumerateFileSystemEntries and inspects attributes first.
function Find-ReparsePoints([string]$Root) {
    $found = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $directory = $stack.Pop()
        foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
            $attributes = [IO.File]::GetAttributes($entry)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                [void]$found.Add($entry)
            }
            elseif ($attributes -band [IO.FileAttributes]::Directory) {
                $stack.Push($entry)
            }
        }
    }
    return @($found)
}

function Remove-ReparsePoint([string]$Path) {
    $attributes = [IO.File]::GetAttributes($Path)
    if ($attributes -band [IO.FileAttributes]::Directory) {
        # Delete the link itself; the target tree is not touched.
        [IO.Directory]::Delete($Path, $false)
    }
    else {
        [IO.File]::Delete($Path)
    }
}

function Get-PrimaryDeletions([string]$RepoRoot) {
    $status = & git -C $RepoRoot status --porcelain 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git status failed for $RepoRoot" }
    return @($status | Where-Object { $_ -match '^ D ' })
}

foreach ($repository in $Repository) {
    $repoRoot = Get-FullPath $repository
    if (-not (Test-Path -LiteralPath $repoRoot -PathType Container)) {
        Write-Result 'FAIL' "Repository not found: $repoRoot"
        continue
    }
    $top = (& git -C $repoRoot rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $top) {
        Write-Result 'FAIL' "Not a git repository: $repoRoot"
        continue
    }
    $repoRoot = Get-FullPath ($top.Trim())

    $entries = Get-Worktrees $repoRoot
    if ($entries.Count -eq 0) {
        Write-Result 'FAIL' "No worktree registrations reported for $repoRoot"
        continue
    }
    $primary = Get-FullPath $entries[0].Path
    Write-Result 'INFO' "Repository $repoRoot (primary $primary)"

    $before = Get-PrimaryDeletions $repoRoot
    $requested = @()
    foreach ($item in $Worktree) {
        $requested += Get-FullPath $item
    }

    foreach ($entry in $entries) {
        $path = Get-FullPath $entry.Path
        $isPrimary = (Test-SamePath $path $primary)
        $selected = $false
        if ($requested.Count -gt 0) {
            $selected = $requested | Where-Object { Test-SamePath $_ $path }
        }
        else {
            # Default scope: stale registrations only.
            $selected = $entry.Prunable -or -not (Test-Path -LiteralPath $path -PathType Container)
        }

        if ($isPrimary) {
            Write-Result 'SKIP' "primary checkout is never removed: $path"
            continue
        }
        if (-not $selected) {
            Write-Result 'RETAIN' "registered worktree kept (pass -Worktree to remove): $path"
            continue
        }

        if ($entry.Prunable) {
            Write-Result 'STALE' "registration is prunable and its directory is left untouched: $path (pass -PruneMissing -Apply to drop the registration)"
            continue
        }
        if (-not (Test-Path -LiteralPath $path -PathType Container)) {
            Write-Result 'STALE' "registered path is already missing: $path (pass -PruneMissing -Apply to drop the registration)"
            continue
        }

        # A worktree must own a .git file that points into this repository's
        # worktree metadata; anything else is treated as a foreign directory.
        $gitFile = Join-Path $path '.git'
        if (-not (Test-Path -LiteralPath $gitFile -PathType Leaf)) {
            Write-Result 'FAIL' "refusing to remove a directory without a worktree .git file: $path"
            continue
        }
        $gitPointer = Convert-ToForwardSlashes ([IO.File]::ReadAllText($gitFile)).Trim()
        $expectedPrefix = (Convert-ToForwardSlashes (Join-Path $repoRoot '.git')) + '/worktrees'
        if (-not $gitPointer.StartsWith('gitdir:', [StringComparison]::OrdinalIgnoreCase) -or
            -not $gitPointer.Substring(7).Trim().StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Write-Result 'FAIL' "refusing to remove a worktree whose gitdir is not owned by $repoRoot : $path"
            continue
        }

        $dirty = @(& git -C $path status --porcelain 2>&1 | Where-Object { $_ })
        if ($dirty.Count -gt 0 -and -not $Force) {
            Write-Result 'FAIL' "worktree has uncommitted changes; pass -Force only if they are disposable: $path"
            continue
        }

        $links = Find-ReparsePoints $path
        if ($links.Count -gt 0) {
            foreach ($link in $links) {
                $target = (Get-Item -LiteralPath $link -Force).Target
                $suffix = if ($target) { " -> $target" } else { '' }
                Write-Result 'LINK' "reparse point will be unlinked, target untouched: $link$suffix"
                if ($Apply) {
                    try {
                        Remove-ReparsePoint $link
                    }
                    catch {
                        Write-Result 'FAIL' "failed to unlink $link : $($_.Exception.Message)"
                    }
                }
            }
        }
        else {
            Write-Result 'INFO' "no reparse points inside $path"
        }

        if (-not $Apply) {
            Write-Result 'PLAN' "would remove worktree: $path"
            continue
        }
        if ($script:Failed) { continue }

        $removeArgs = @('worktree', 'remove')
        if ($Force) { $removeArgs += '--force' }
        $removeArgs += $path
        & git -C $repoRoot @removeArgs
        if ($LASTEXITCODE -ne 0) {
            Write-Result 'FAIL' "git worktree remove failed: $path"
            continue
        }
        if (Test-Path -LiteralPath $path) {
            Write-Result 'FAIL' "worktree path still exists after removal: $path"
            continue
        }
        Write-Result 'OK' "removed worktree $path"
    }

    if ($PruneMissing) {
        if ($Apply) {
            & git -C $repoRoot worktree prune
            if ($LASTEXITCODE -ne 0) { Write-Result 'FAIL' "git worktree prune failed for $repoRoot" }
            else { Write-Result 'OK' "pruned stale registrations for $repoRoot" }
        }
        else {
            Write-Result 'PLAN' "would prune stale registrations for $repoRoot"
        }
    }

    $after = Get-PrimaryDeletions $repoRoot
    $introduced = @($after | Where-Object { $before -notcontains $_ })
    if ($introduced.Count -gt 0) {
        Write-Result 'FAIL' "primary checkout gained deletions during cleanup: $repoRoot"
        $introduced | ForEach-Object { Write-Host "    $_" }
    }
    else {
        Write-Result 'OK' "primary checkout still has no new deletions: $repoRoot"
    }
}

if ($script:Failed) {
    exit 1
}
if (-not $Apply) {
    Write-Result 'INFO' 'dry run only; re-run with -Apply to perform the reported actions'
}
exit 0
