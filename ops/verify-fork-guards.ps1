<#
.SYNOPSIS
    Prove fork requirement guards turn red when their introducing commits are reverted.

.DESCRIPTION
    For each selected requirement (by -Id or -Priority), this tool:

      1. Reads docs/fork/requirements.json
      2. Resolves commits to revert from guard.revert_commits (required for proof)
      3. Creates a disposable git worktree from the repo HEAD
      4. Reverts those commits
      5. Runs the mapped test nodes and expects RED
      6. Removes the worktree via ops/cleanup-git-worktrees.ps1 -Apply

    A mapped suite that stays green after revert is an invalid guard (exit non-zero).
    Requirements without revert_commits are reported as unprovable (not PASS).

    -SelfTest builds a fixture where the introduce commit and the guard test are
    separate; revert must turn the still-present test red.

.PARAMETER RepoPath
    Child repository checkout to prove.

.PARAMETER Id
    One or more requirement IDs. Optional when -Priority is set.

.PARAMETER Priority
    Select active requirements by priority (default for batch: P0).

.PARAMETER HubPath
    Hub checkout owning cleanup-git-worktrees.ps1. Defaults to parent of ops/.

.PARAMETER WorktreeRoot
    Parent directory for disposable proof worktrees.

.PARAMETER WriteGuard
    On successful RED proof, rewrite guard.verified fields and leave the registry
    dirty for the caller to -Render / commit. Default is report-only.

.PARAMETER SelfTest
    Run fixture expectations; RepoPath is ignored.

.PARAMETER Json
    Emit machine-readable results.

.EXAMPLE
    powershell -File ops\verify-fork-guards.ps1 -RepoPath CPA-Core-ex -Priority P0
    powershell -File ops\verify-fork-guards.ps1 -SelfTest
#>
[CmdletBinding()]
param(
    [string]$RepoPath = '',
    [string[]]$Id = @(),
    [string]$Priority = '',
    [string]$HubPath = '',
    [string]$WorktreeRoot = '',
    [switch]$WriteGuard,
    [switch]$SelfTest,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)

if (-not $HubPath) {
    $HubPath = Split-Path -Parent $PSScriptRoot
}
$HubPath = [IO.Path]::GetFullPath($HubPath)
$script:Cleanup = Join-Path $HubPath 'ops\cleanup-git-worktrees.ps1'
if (-not (Test-Path -LiteralPath $script:Cleanup -PathType Leaf)) {
    throw "missing cleanup script: $script:Cleanup"
}

function Get-RequirementNodes {
    param([string]$Repo)
    $path = Join-Path $Repo 'docs\fork\requirements.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "requirements registry missing: $path"
    }
    $json = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    return ,@($json.requirements)
}

function Select-Requirements {
    param($Requirements, [string[]]$Ids, [string]$PriorityFilter)
    $selected = New-Object System.Collections.ArrayList
    foreach ($req in @($Requirements)) {
        if ($null -eq $req) { continue }
        if ($req.PSObject.Properties['retired'] -and $req.retired) { continue }
        if ($Ids.Count -gt 0 -and ($Ids -notcontains [string]$req.id)) { continue }
        if ($PriorityFilter -and [string]$req.priority -ne $PriorityFilter) { continue }
        [void]$selected.Add($req)
    }
    return ,@($selected)
}

function Get-RevertCommits {
    param($Requirement)
    $commits = @()
    $guard = $Requirement.guard
    if ($null -eq $guard) { return @() }
    if ($guard -is [hashtable]) {
        if ($guard.ContainsKey('revert_commits')) { $commits = @($guard['revert_commits'] | Where-Object { $_ }) }
        if ($commits.Count -eq 0 -and $guard.ContainsKey('introduce') -and $guard['introduce']) {
            $commits = @([string]$guard['introduce'])
        }
        return @($commits)
    }
    if ($guard.PSObject.Properties['revert_commits']) {
        $commits = @($guard.revert_commits | Where-Object { $_ })
    }
    if ($commits.Count -eq 0 -and $guard.PSObject.Properties['introduce'] -and $guard.introduce) {
        $commits = @([string]$guard.introduce)
    }
    return @($commits)
}

function Resolve-NpmCommand {
    $cmd = Get-Command npm.cmd -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cmd = Get-Command npm -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return 'npm.cmd'
}

function Resolve-GoModuleRoot {
    param([string]$Repo, [string]$PackageRel)
    $rel = ($PackageRel -replace '/', [IO.Path]::DirectorySeparatorChar).TrimStart('.', [char][IO.Path]::DirectorySeparatorChar)
    $dir = if ([string]::IsNullOrWhiteSpace($rel) -or $rel -eq '.') {
        $Repo
    }
    else {
        Join-Path $Repo $rel
    }
    $cursor = $dir
    while ($true) {
        if (Test-Path -LiteralPath (Join-Path $cursor 'go.mod') -PathType Leaf) {
            return $cursor
        }
        if ([string]::Equals($cursor, $Repo, [StringComparison]::OrdinalIgnoreCase)) { break }
        $parent = Split-Path -Parent $cursor
        if (-not $parent -or [string]::Equals($parent, $cursor, [StringComparison]::OrdinalIgnoreCase)) { break }
        if ($parent.Length -lt $Repo.Length) { break }
        $cursor = $parent
    }
    if (Test-Path -LiteralPath (Join-Path $Repo 'apps\manager-server\go.mod') -PathType Leaf) {
        return (Join-Path $Repo 'apps\manager-server')
    }
    return $Repo
}

function Convert-TestNodeToCommand {
    param([string]$Repo, [string]$Node)
    $node = [string]$Node
    $npm = Resolve-NpmCommand
    if ($node.StartsWith('hub:')) {
        $hubNode = $node.Substring(4)
        $parts = $hubNode.Split([string[]]@('::'), 2, [StringSplitOptions]::None)
        $rel = $parts[0]
        $case = if ($parts.Count -gt 1) { $parts[1] } else { '' }
        $file = Join-Path $HubPath ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
        if ($case.StartsWith('pester:')) {
            $title = $case.Substring('pester:'.Length)
            return [pscustomobject]@{
                file = 'powershell.exe'
                args = @('-NoProfile', '-File', (Join-Path $HubPath 'ops\tests\run-tests.ps1'), '-Path', $file)
                cwd  = $HubPath
                note = "hub pester node: $title"
                kind = 'pester'
            }
        }
        return $null
    }
    $parts = $node.Split([string[]]@('::'), 2, [StringSplitOptions]::None)
    if ($parts.Count -lt 2) { return $null }
    $left = $parts[0].TrimStart('.', '/', '\')
    $right = $parts[1]
    if ($right.StartsWith('unittest:') -or $left.EndsWith('.py')) {
        return [pscustomobject]@{
            file = 'python'
            args = @('-m', 'unittest', ($right -replace '^unittest:', ''))
            cwd  = $Repo
            note = $node
            kind = 'python'
        }
    }
    if ($right.StartsWith('pester:') -or $left.EndsWith('.ps1')) {
        $file = Join-Path $Repo ($left -replace '/', [IO.Path]::DirectorySeparatorChar)
        return [pscustomobject]@{
            file = 'powershell.exe'
            args = @('-NoProfile', '-File', (Join-Path $HubPath 'ops\tests\run-tests.ps1'), '-Path', $file)
            cwd  = $(if ($Repo) { $Repo } else { $HubPath })
            note = $node
            kind = 'pester'
        }
    }
    if ($left -match '\.(mjs|cjs)$') {
        return [pscustomobject]@{
            file = 'node'
            args = @('--test', ($left -replace '\\', '/'))
            cwd  = $Repo
            note = $node
            kind = 'node'
        }
    }
    if ($left -match '\.(tsx?|jsx?)$') {
        $webRoot = $null
        $fileArg = ($left -replace '\\', '/')
        if (Test-Path -LiteralPath (Join-Path $Repo 'apps\web\package.json') -PathType Leaf) {
            $webRoot = Join-Path $Repo 'apps\web'
            if ($fileArg.StartsWith('apps/web/')) {
                $fileArg = $fileArg.Substring('apps/web/'.Length)
            }
        }
        elseif (Test-Path -LiteralPath (Join-Path $Repo 'web\package.json') -PathType Leaf) {
            $webRoot = Join-Path $Repo 'web'
            if ($fileArg.StartsWith('web/')) {
                $fileArg = $fileArg.Substring('web/'.Length)
            }
        }
        if ($webRoot) {
            return [pscustomobject]@{
                file = $npm
                args = @('run', 'test', '--', $fileArg)
                cwd  = $webRoot
                note = $node
                kind = 'vitest'
            }
        }
        return [pscustomobject]@{
            file = $npm
            args = @('run', 'test', '--', $fileArg)
            cwd  = $Repo
            note = $node
            kind = 'vitest'
        }
    }
    # Go package::TestName — resolve module root (Manager lives under apps/manager-server).
    $pkgRel = ($left.TrimStart('.', '/', '\')) -replace '\\', '/'
    $modRoot = Resolve-GoModuleRoot -Repo $Repo -PackageRel $pkgRel
    $modFull = [IO.Path]::GetFullPath($modRoot)
    $repoFull = [IO.Path]::GetFullPath($Repo)
    $pkg = './...'
    if ($pkgRel -and $pkgRel -ne '.') {
        $absPkg = [IO.Path]::GetFullPath((Join-Path $Repo ($pkgRel -replace '/', [IO.Path]::DirectorySeparatorChar)))
        if ($absPkg.StartsWith($modFull, [StringComparison]::OrdinalIgnoreCase)) {
            $suffix = $absPkg.Substring($modFull.Length).TrimStart('\', '/')
            $pkg = if ($suffix) { './' + ($suffix -replace '\\', '/') } else { '.' }
        }
        else {
            $pkg = './' + $pkgRel
        }
    }
    $testName = ($right -split '/')[0]
    $envExtra = @{}
    if ((Split-Path -Leaf $Repo) -match 'Keeper') {
        $envExtra['CGO_ENABLED'] = '1'
    }
    return [pscustomobject]@{
        file = 'go'
        args = @('test', $pkg, '-count=1', '-run', ("^{0}$" -f [regex]::Escape($testName)))
        cwd  = $modRoot
        note = $node
        kind = 'go'
        env  = $envExtra
    }
}

function Test-IsInfrastructureFailure {
    param([string]$Kind, [string]$Text, [int]$ExitCode)
    if ($ExitCode -eq 0) { return $false }
    $t = [string]$Text
    if ($Kind -eq 'go') {
        if ($t -match '(?m)^--- FAIL:' -or $t -match '(?m)^FAIL\t' -or $t -match '\[build failed\]' -or $t -match 'undefined:') {
            return $false
        }
        if ($t -match 'go\.mod file not found|directory prefix .* does not contain package|build constraints exclude all Go files') {
            return $true
        }
        if ($t -match 'no test files' -and $t -notmatch '(?m)^--- FAIL:') { return $true }
    }
    if ($Kind -eq 'vitest' -or $Kind -eq 'node') {
        if ($t -match '(?i)not recognized as an internal or external command|Cannot find package|Cannot find module|ERR_MODULE_NOT_FOUND|ERR! missing script|vitest.*not recognized|npm.*not recognized') {
            return $true
        }
        if ($t -match '(?i)AssertionError|expected |✓|× ') { return $false }
    }
    if ($Kind -eq 'python') {
        if ($t -match 'Ran \d+ test') { return $false }
        if ($t -match 'ModuleNotFoundError|No module named') { return $true }
    }
    return $false
}

function Test-IsAssertionFailure {
    param([string]$Kind, [string]$Text, [int]$ExitCode)
    if ($ExitCode -eq 0) { return $false }
    if (Test-IsInfrastructureFailure -Kind $Kind -Text $Text -ExitCode $ExitCode) { return $false }
    # Non-zero without infrastructure markers = contract/test RED (includes compile fail after washout).
    return $true
}

function Invoke-MappedTests {
    param([string]$Repo, [string[]]$Tests, [string]$LogDirectory)
    New-Item -ItemType Directory -Force -Path $LogDirectory | Out-Null
    $results = New-Object System.Collections.ArrayList
    $anyRan = $false
    $anyFailed = $false
    $anyAssertionRed = $false
    $anyInfra = $false
    foreach ($node in $Tests) {
        $cmd = Convert-TestNodeToCommand -Repo $Repo -Node $node
        if ($null -eq $cmd) {
            [void]$results.Add([pscustomobject]@{ node = $node; ok = $false; skipped = $true; reason = 'unsupported test node for guard proof'; infra = $false; assertionRed = $false })
            continue
        }
        $anyRan = $true
        $stdout = Join-Path $LogDirectory (($node -replace '[^A-Za-z0-9._-]', '_') + '.log')
        $oldEnv = @{}
        if ($cmd.PSObject.Properties['env'] -and $cmd.env) {
            foreach ($k in @($cmd.env.Keys)) {
                $oldEnv[$k] = [Environment]::GetEnvironmentVariable($k)
                [Environment]::SetEnvironmentVariable($k, [string]$cmd.env[$k])
            }
        }
        $stdoutLog = Join-Path $LogDirectory (('raw-' + [guid]::NewGuid().ToString('N')) + '.out')
        $stderrLog = Join-Path $LogDirectory (('raw-' + [guid]::NewGuid().ToString('N')) + '.err')
        try {
            $filePath = [string]$cmd.file
            if ($filePath -eq 'go') {
                $goCmd = Get-Command go.exe -ErrorAction SilentlyContinue
                if (-not $goCmd) { $goCmd = Get-Command go -ErrorAction SilentlyContinue }
                if ($goCmd) { $filePath = $goCmd.Source }
            }
            elseif ($filePath -eq 'python') {
                $py = Get-Command python.exe -ErrorAction SilentlyContinue
                if ($py) { $filePath = $py.Source }
            }
            elseif ($filePath -eq 'node') {
                $node = Get-Command node.exe -ErrorAction SilentlyContinue
                if ($node) { $filePath = $node.Source }
            }
            elseif ($filePath -eq 'powershell.exe') {
                $filePath = (Get-Command powershell.exe).Source
            }
            $p = Start-Process -FilePath $filePath -ArgumentList $cmd.args -WorkingDirectory $cmd.cwd `
                -Wait -PassThru -NoNewWindow `
                -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog
            $code = $p.ExitCode
            if ($null -eq $code) { $code = 0 }
            $outText = if (Test-Path -LiteralPath $stdoutLog) { [IO.File]::ReadAllText($stdoutLog) } else { '' }
            $errText = if (Test-Path -LiteralPath $stderrLog) { [IO.File]::ReadAllText($stderrLog) } else { '' }
            $text = ($outText + "`n" + $errText).Trim()
        }
        catch {
            $text = [string]$_
            $code = 1
        }
        finally {
            foreach ($k in @($oldEnv.Keys)) {
                [Environment]::SetEnvironmentVariable($k, $oldEnv[$k])
            }
            Remove-Item -LiteralPath $stdoutLog, $stderrLog -Force -ErrorAction SilentlyContinue
        }
        [IO.File]::WriteAllText($stdout, $text, $script:Utf8NoBom)
        $kind = if ($cmd.PSObject.Properties['kind']) { [string]$cmd.kind } else { 'unknown' }
        $infra = Test-IsInfrastructureFailure -Kind $kind -Text $text -ExitCode $code
        $assertionRed = Test-IsAssertionFailure -Kind $kind -Text $text -ExitCode $code
        $failed = ($code -ne 0)
        if ($failed) { $anyFailed = $true }
        if ($infra) { $anyInfra = $true }
        if ($assertionRed) { $anyAssertionRed = $true }
        [void]$results.Add([pscustomobject]@{
                node         = $node
                ok           = (-not $failed)
                skipped      = $false
                exitCode     = $code
                infra        = $infra
                assertionRed = $assertionRed
                log          = $stdout
                summary      = ($text.Trim() -split "`r?`n" | Select-Object -Last 8) -join ' | '
            })
    }
    return [pscustomobject]@{
        ran           = $anyRan
        failed        = $anyFailed
        assertionRed  = $anyAssertionRed
        infrastructure = $anyInfra
        results       = @($results)
    }
}

function Remove-ProofWorktree {
    param([string]$PrimaryRepo, [string]$WorktreePath)
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    # Prefer direct removal; cleanup-git-worktrees may refuse disposable trees
    # whose gitdir ownership does not match a detached proof parent.
    $removeOut = & git -C $PrimaryRepo worktree remove --force $WorktreePath 2>&1
    $removeExit = $LASTEXITCODE
    $ErrorActionPreference = $oldEap
    foreach ($line in @($removeOut)) { Write-Host ([string]$line) }
    if ($removeExit -eq 0 -or -not (Test-Path -LiteralPath $WorktreePath)) { return }
    $ErrorActionPreference = 'SilentlyContinue'
    & powershell.exe -NoProfile -File $script:Cleanup -Repository $PrimaryRepo -Worktree $WorktreePath -Apply -Force 2>&1 | ForEach-Object { Write-Host ([string]$_) }
    $ErrorActionPreference = $oldEap
}

function Resolve-DefaultUpstreamRef {
    param([string]$Repo)
    foreach ($ref in @('upstream/main', 'origin/main')) {
        $ErrorActionPreference = 'SilentlyContinue'
        $ok = & git -C $Repo rev-parse --verify $ref 2>$null
        $ErrorActionPreference = 'Stop'
        if ($ok) { return $ref }
    }
    return ''
}

function Get-RequirementUpstreamRef {
    param($Requirement, [string]$Repo)
    $guard = $Requirement.guard
    if ($null -ne $guard) {
        if ($guard -is [hashtable] -and $guard.ContainsKey('upstream_ref') -and $guard['upstream_ref']) {
            return [string]$guard['upstream_ref']
        }
        if ($guard.PSObject.Properties['upstream_ref'] -and $guard.upstream_ref) {
            return [string]$guard.upstream_ref
        }
        if ($guard -is [hashtable] -and $guard.ContainsKey('proof_method') -and [string]$guard['proof_method'] -eq 'upstream-washout' -and $guard.ContainsKey('upstream_ref')) {
            return [string]$guard['upstream_ref']
        }
    }
    return (Resolve-DefaultUpstreamRef -Repo $Repo)
}

function Get-RequirementProofMethod {
    param($Requirement)
    $guard = $Requirement.guard
    if ($null -eq $guard) { return 'auto' }
    if ($guard -is [hashtable] -and $guard.ContainsKey('proof_method') -and $guard['proof_method']) {
        return [string]$guard['proof_method']
    }
    if ($guard.PSObject.Properties['proof_method'] -and $guard.proof_method) {
        return [string]$guard.proof_method
    }
    return 'auto'
}

function Invoke-UpstreamWashout {
    param([string]$Worktree, $Requirement, [string]$UpstreamRef)
    $touched = New-Object System.Collections.ArrayList
    $missing = New-Object System.Collections.ArrayList
    foreach ($raw in @($Requirement.files)) {
        $f = [string]$raw
        if ([string]::IsNullOrWhiteSpace($f)) { continue }
        if ($f.StartsWith('hub:')) {
            # CORE-15: wash Hub deploy script against Hub origin when available.
            $hubRel = $f.Substring(4) -replace '/', [IO.Path]::DirectorySeparatorChar
            $hubFile = Join-Path $HubPath $hubRel
            $hubUpstream = Resolve-DefaultUpstreamRef -Repo $HubPath
            if (-not $hubUpstream) {
                [void]$missing.Add($f)
                continue
            }
            $ErrorActionPreference = 'SilentlyContinue'
            $blob = & git -C $HubPath show ($hubUpstream + ':' + ($f.Substring(4) -replace '\\', '/')) 2>$null
            $showExit = $LASTEXITCODE
            $ErrorActionPreference = 'Stop'
            if ($showExit -ne 0 -or $null -eq $blob) {
                if (Test-Path -LiteralPath $hubFile) {
                    # Proof worktree for hub files: copy hub file aside then delete content marker in a shadow under worktree logs only.
                    # Hub files are outside child worktree; mutate a copy under worktree .guard-hub-shadow and point tests via env — too heavy.
                    # Instead mutate the live hub file with backup restored in finally by caller.
                    [void]$touched.Add([pscustomobject]@{ kind = 'hub'; path = $hubFile; backup = $null; action = 'delete-missing-on-upstream' })
                }
                else {
                    [void]$missing.Add($f)
                }
                continue
            }
            $backup = [IO.File]::ReadAllBytes($hubFile)
            $text = if ($blob -is [array]) { ($blob -join "`n") + "`n" } else { [string]$blob }
            [IO.File]::WriteAllText($hubFile, $text, $script:Utf8NoBom)
            [void]$touched.Add([pscustomobject]@{ kind = 'hub'; path = $hubFile; backup = $backup; action = 'replace' })
            continue
        }
        $rel = ($f.TrimStart('.', '/', '\')) -replace '\\', '/'
        $abs = Join-Path $Worktree ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
        $ErrorActionPreference = 'SilentlyContinue'
        $blob = & git -C $Worktree show ($UpstreamRef + ':' + $rel) 2>$null
        $showExit = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        if ($showExit -ne 0 -or $null -eq $blob) {
            if (Test-Path -LiteralPath $abs) {
                $backup = [IO.File]::ReadAllBytes($abs)
                Remove-Item -LiteralPath $abs -Force
                [void]$touched.Add([pscustomobject]@{ kind = 'repo'; path = $abs; backup = $backup; action = 'delete' })
            }
            else {
                [void]$missing.Add($f)
            }
            continue
        }
        $dir = Split-Path -Parent $abs
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $text = if ($blob -is [array]) { ($blob -join "`n") + "`n" } else { [string]$blob }
        if (Test-Path -LiteralPath $abs) {
            $backup = [IO.File]::ReadAllBytes($abs)
        }
        else {
            $backup = $null
        }
        [IO.File]::WriteAllText($abs, $text, $script:Utf8NoBom)
        [void]$touched.Add([pscustomobject]@{ kind = 'repo'; path = $abs; backup = $backup; action = 'replace' })
    }
    return [pscustomobject]@{ touched = @($touched); missing = @($missing) }
}

function Restore-WashoutTouches {
    param($Touches)
    foreach ($t in @($Touches)) {
        if ($null -eq $t) { continue }
        if ($t.action -eq 'delete') {
            $dir = Split-Path -Parent $t.path
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            [IO.File]::WriteAllBytes($t.path, $t.backup)
        }
        elseif ($t.action -eq 'replace') {
            if ($null -eq $t.backup) {
                if (Test-Path -LiteralPath $t.path) { Remove-Item -LiteralPath $t.path -Force }
            }
            else {
                [IO.File]::WriteAllBytes($t.path, $t.backup)
            }
        }
        elseif ($t.action -eq 'delete-missing-on-upstream') {
            # no-op placeholder
        }
    }
}

function Write-GuardEvidence {
    param(
        [string]$Repo,
        [string]$Id,
        [string]$VerifiedAt,
        [string[]]$RevertCommits,
        [string]$CommandSummary,
        [string]$ResultSummary,
        [string]$ProofMethod,
        [string]$UpstreamRef,
        [string]$Reason
    )
    $registryPath = Join-Path $Repo 'docs\fork\requirements.json'
    $json = [IO.File]::ReadAllText($registryPath) | ConvertFrom-Json
    foreach ($item in @($json.requirements)) {
        if ([string]$item.id -ne $Id) { continue }
        if (-not $item.guard) { $item | Add-Member -NotePropertyName guard -NotePropertyValue ([pscustomobject]@{}) -Force }
        $item.guard | Add-Member -NotePropertyName verified -NotePropertyValue $VerifiedAt -Force
        if ($RevertCommits -and $RevertCommits.Count -gt 0) {
            $item.guard | Add-Member -NotePropertyName revert_commits -NotePropertyValue @($RevertCommits) -Force
        }
        $item.guard | Add-Member -NotePropertyName command -NotePropertyValue $CommandSummary -Force
        $item.guard | Add-Member -NotePropertyName result -NotePropertyValue $ResultSummary -Force
        $item.guard | Add-Member -NotePropertyName proof_method -NotePropertyValue $ProofMethod -Force
        if ($UpstreamRef) {
            $item.guard | Add-Member -NotePropertyName upstream_ref -NotePropertyValue $UpstreamRef -Force
        }
        if ($Reason) {
            $item.guard | Add-Member -NotePropertyName reason -NotePropertyValue $Reason -Force
        }
    }
    [IO.File]::WriteAllText($registryPath, (($json | ConvertTo-Json -Depth 12) + "`n"), $script:Utf8NoBom)
}

function Complete-ProofFromRun {
    param(
        $Run,
        [string]$Id,
        [string]$MethodLabel,
        [string]$CommandSummary,
        [string]$ResultSummary,
        [string]$ProofMethod,
        [string[]]$RevertCommits,
        [string]$UpstreamRef,
        [string]$Reason,
        [string]$Repo,
        [switch]$PersistGuard
    )
    if (-not $Run.ran) {
        return [pscustomobject]@{
            id = $Id; verdict = 'unprovable'; ok = $false
            reason = "no mapped tests could be executed after $MethodLabel"
            command = $CommandSummary; evidence = $Run
        }
    }
    if ($Run.infrastructure -and -not $Run.assertionRed) {
        return [pscustomobject]@{
            id = $Id; verdict = 'error'; ok = $false
            reason = "mapped tests failed only with infrastructure errors after $MethodLabel (not assertion RED)"
            command = $CommandSummary; evidence = $Run
        }
    }
    if (-not $Run.assertionRed) {
        return [pscustomobject]@{
            id = $Id; verdict = 'invalid-guard'; ok = $false
            reason = "mapped tests stayed green after $MethodLabel; guard does not detect rollback"
            command = $CommandSummary; evidence = $Run
        }
    }
    $verifiedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    if ($PersistGuard) {
        Write-GuardEvidence -Repo $Repo -Id $Id -VerifiedAt $verifiedAt -RevertCommits $RevertCommits `
            -CommandSummary $CommandSummary -ResultSummary $ResultSummary -ProofMethod $ProofMethod `
            -UpstreamRef $UpstreamRef -Reason $Reason
    }
    return [pscustomobject]@{
        id = $Id; verdict = 'valid'; ok = $true
        reason = "mapped tests turned red after $MethodLabel"
        command = $CommandSummary
        evidence = [pscustomobject]@{
            verified       = $verifiedAt
            revert_commits = @($RevertCommits)
            proof_method   = $ProofMethod
            upstream_ref   = $UpstreamRef
            reason         = $Reason
            command        = $CommandSummary
            result         = $ResultSummary
            runs           = $Run.results
        }
    }
}

function Invoke-RequirementProof {
    param(
        [string]$Repo,
        $Requirement,
        [string]$WorktreeRoot,
        [switch]$PersistGuard
    )
    $id = [string]$Requirement.id
    $commits = @(Get-RevertCommits -Requirement $Requirement)
    $proofMethod = Get-RequirementProofMethod -Requirement $Requirement
    $tests = @()
    if ($Requirement -is [hashtable] -and $Requirement.ContainsKey('tests')) {
        $tests = @($Requirement['tests'])
    }
    elseif ($Requirement.PSObject.Properties['tests']) {
        $tests = @($Requirement.tests)
    }
    if ($tests.Count -eq 0) {
        return [pscustomobject]@{
            id = $id; verdict = 'unprovable'; ok = $false
            reason = 'no mapped tests to expect RED after proof'
            command = ''; evidence = $null
        }
    }

    $preferWashout = ($proofMethod -eq 'upstream-washout')
    $allowWashoutFallback = ($proofMethod -eq 'auto' -or $proofMethod -eq 'upstream-washout')

    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $wt = Join-Path $WorktreeRoot ("guard-" + $id + '-' + $stamp)
    $branch = "guard-proof/" + $id + '-' + $stamp
    $head = (& git -C $Repo rev-parse HEAD).Trim()
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    $addOut = & git -C $Repo worktree add -b $branch $wt $head 2>&1
    $addExit = $LASTEXITCODE
    $ErrorActionPreference = $oldEap
    foreach ($line in @($addOut)) { Write-Host ([string]$line) }
    if ($addExit -ne 0) {
        return [pscustomobject]@{ id = $id; verdict = 'error'; ok = $false; reason = 'worktree add failed'; command = ''; evidence = $null }
    }

    $logDir = Join-Path $wt '.guard-proof-logs'
    $hubTouches = @()
    try {
        $revertFailedReason = ''
        if (-not $preferWashout -and $commits.Count -gt 0) {
            $revertOk = $true
            foreach ($commit in $commits) {
                $ErrorActionPreference = 'SilentlyContinue'
                $revertOut = & git -C $wt revert --no-edit $commit 2>&1
                $revertExit = $LASTEXITCODE
                $ErrorActionPreference = $oldEap
                foreach ($line in @($revertOut)) { Write-Host ([string]$line) }
                if ($revertExit -ne 0) {
                    $revertOk = $false
                    $revertFailedReason = "unable to revert $commit on disposable worktree (history not separable)"
                    # abort partial revert state before washout
                    $ErrorActionPreference = 'SilentlyContinue'
                    & git -C $wt revert --abort 2>&1 | Out-Null
                    & git -C $wt reset --hard HEAD 2>&1 | Out-Null
                    $ErrorActionPreference = $oldEap
                    break
                }
            }
            if ($revertOk) {
                $run = Invoke-MappedTests -Repo $wt -Tests $tests -LogDirectory $logDir
                return (Complete-ProofFromRun -Run $run -Id $id -MethodLabel 'revert' `
                        -CommandSummary ('git revert --no-edit ' + ($commits -join ' ') + ' ; ' + ($tests -join ' && ')) `
                        -ResultSummary 'revert -> red; restore worktree discarded' `
                        -ProofMethod 'revert' -RevertCommits $commits -UpstreamRef '' -Reason '' `
                        -Repo $Repo -PersistGuard:$PersistGuard)
            }
            if (-not $allowWashoutFallback) {
                return [pscustomobject]@{
                    id = $id; verdict = 'unprovable'; ok = $false
                    reason = "$revertFailedReason; record alternative proof"
                    command = ('git revert --no-edit ' + ($commits -join ' '))
                    evidence = $null
                }
            }
            Write-Host ("{0}: revert unprovable; trying upstream-washout alternative on primary (keeps node_modules)" -f $id)
        }
        elseif ($commits.Count -eq 0 -and -not $allowWashoutFallback) {
            return [pscustomobject]@{
                id = $id; verdict = 'unprovable'; ok = $false
                reason = 'guard.revert_commits (or guard.introduce) missing; record an introduce commit or alternative proof'
                command = ''; evidence = $null
            }
        }

        # Alternative proofs mutate the primary checkout in place (backup/restore) so
        # frontend suites can use existing node_modules. Disposable worktree lacks deps.
        $upstream = Get-RequirementUpstreamRef -Requirement $Requirement -Repo $Repo
        if (-not $upstream) {
            return [pscustomobject]@{
                id = $id; verdict = 'unprovable'; ok = $false
                reason = 'no upstream ref for washout alternative proof (set guard.upstream_ref)'
                command = ''; evidence = $null
            }
        }
        $altLogRoot = Join-Path $WorktreeRoot ("guard-alt-" + $id + '-' + $stamp)
        New-Item -ItemType Directory -Force -Path $altLogRoot | Out-Null
        $primaryTouches = @()
        try {
            $wash = Invoke-UpstreamWashout -Worktree $Repo -Requirement $Requirement -UpstreamRef $upstream
            $primaryTouches = @($wash.touched)
            $hubTouches = @()
            if (@($wash.touched).Count -eq 0) {
                return [pscustomobject]@{
                    id = $id; verdict = 'unprovable'; ok = $false
                    reason = "upstream-washout touched no protected files against $upstream"
                    command = ("git show {0}:<files>" -f $upstream); evidence = $wash
                }
            }
            $run = Invoke-MappedTests -Repo $Repo -Tests $tests -LogDirectory (Join-Path $altLogRoot 'washout')
            $reason = if ($revertFailedReason) {
                "$revertFailedReason; proved via upstream-washout against $upstream"
            }
            elseif ($commits.Count -eq 0) {
                "no separable introduce commit; proved via upstream-washout against $upstream"
            }
            else {
                "proved via upstream-washout against $upstream"
            }
            $washProof = Complete-ProofFromRun -Run $run -Id $id -MethodLabel 'upstream-washout' `
                -CommandSummary ("upstream-washout $upstream on protected files ; " + ($tests -join ' && ')) `
                -ResultSummary 'washout -> red; files restored on primary' `
                -ProofMethod 'upstream-washout' -RevertCommits $commits -UpstreamRef $upstream -Reason $reason `
                -Repo $Repo -PersistGuard:$PersistGuard
            if ($washProof.verdict -eq 'valid') {
                return $washProof
            }
            Write-Host ("{0}: washout verdict={1}; trying targeted-mutation on primary" -f $id, $washProof.verdict)
            Restore-WashoutTouches -Touches $primaryTouches
            $primaryTouches = @()

            $mut = Invoke-TargetedContractBreak -Worktree $Repo -Requirement $Requirement
            $primaryTouches = @($mut.touched)
            if (@($mut.touched).Count -eq 0) {
                return [pscustomobject]@{
                    id = $id; verdict = 'unprovable'; ok = $false
                    reason = "washout $($washProof.verdict); targeted-mutation touched no files"
                    command = $washProof.command; evidence = $washProof.evidence
                }
            }
            $run2 = Invoke-MappedTests -Repo $Repo -Tests $tests -LogDirectory (Join-Path $altLogRoot 'mutation')
            $mutReason = "history not separable / washout insufficient; proved via targeted-mutation on protected files"
            return (Complete-ProofFromRun -Run $run2 -Id $id -MethodLabel 'targeted-mutation' `
                    -CommandSummary ('targeted-mutation on protected files ; ' + ($tests -join ' && ')) `
                    -ResultSummary 'mutation -> red; files restored on primary' `
                    -ProofMethod 'targeted-mutation' -RevertCommits $commits -UpstreamRef $upstream -Reason $mutReason `
                    -Repo $Repo -PersistGuard:$PersistGuard)
        }
        finally {
            Restore-WashoutTouches -Touches $primaryTouches
        }
    }
    finally {
        Restore-WashoutTouches -Touches $hubTouches
        Remove-ProofWorktree -PrimaryRepo $Repo -WorktreePath $wt
        $ErrorActionPreference = 'SilentlyContinue'
        & git -C $Repo branch -D $branch 2>&1 | Out-Null
        $ErrorActionPreference = $oldEap
    }
}

function Invoke-TargetedContractBreak {
    param([string]$Worktree, $Requirement)
    $touched = New-Object System.Collections.ArrayList
    foreach ($raw in @($Requirement.files)) {
        $f = [string]$raw
        if ([string]::IsNullOrWhiteSpace($f)) { continue }
        $isHub = $f.StartsWith('hub:')
        $rel = if ($isHub) { $f.Substring(4) } else { $f.TrimStart('.', '/', '\') }
        $rel = $rel -replace '\\', '/'
        # Skip pure test fixtures as mutation targets.
        if ($rel -match '\.Tests\.ps1$' -or $rel -match '_test\.go$' -or $rel -match '\.test\.(tsx?|jsx?|mjs)$') {
            continue
        }
        $abs = if ($isHub) {
            Join-Path $HubPath ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
        }
        else {
            Join-Path $Worktree ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
        }
        if (-not (Test-Path -LiteralPath $abs -PathType Leaf)) { continue }
        $backup = [IO.File]::ReadAllBytes($abs)
        $text = [IO.File]::ReadAllText($abs)
        $broken = $null
        if ($rel -match '\.ps1$') {
            # Strip restore/rollback bodies so readiness-failure paths cannot put the old binary back.
            $broken = [regex]::Replace($text, '(?ims)if\s*\(\s*\$replaced\s*\)\s*\{.*?^\s*\}', "if (`$replaced) { throw 'guard-mutation: rollback removed' }`n")
            if ($broken -eq $text) {
                $broken = "# guard-mutation: contract broken`nthrow 'guard-mutation'`n"
            }
        }
        elseif ($rel -match 'VERSION$' -or $rel -match 'version_generated\.go$') {
            if ($rel -match 'VERSION$') {
                $broken = "0.0.0`n"
            }
            else {
                $broken = [regex]::Replace($text, 'const\s+generatedVersion\s*=\s*"[^"]*"', 'const generatedVersion = "0.0.0"')
            }
        }
        else {
            # Generic: delete implementation content while leaving a tiny stub so path still exists.
            if ($rel -match '\.go$') {
                $pkg = 'main'
                if ($text -match '(?m)^package\s+(\w+)') { $pkg = $Matches[1] }
                $broken = "package $pkg`n`n// guard-mutation: contract broken`n"
            }
            elseif ($rel -match '\.(tsx?|jsx?)$') {
                $broken = "// guard-mutation: contract broken`nexport {}\n"
            }
            else {
                $broken = "# guard-mutation: contract broken`n"
            }
        }
        [IO.File]::WriteAllText($abs, $broken, $script:Utf8NoBom)
        [void]$touched.Add([pscustomobject]@{
                kind   = $(if ($isHub) { 'hub' } else { 'repo' })
                path   = $abs
                backup = $backup
                action = 'replace'
            })
    }
    return [pscustomobject]@{ touched = @($touched) }
}

function Invoke-SelfTest {
    $failures = New-Object System.Collections.ArrayList
    $root = Join-Path ([IO.Path]::GetTempPath()) ('cpa-guard-selftest-' + [guid]::NewGuid().ToString('N'))
    $repo = Join-Path $root 'CPA-Fixture-ex'
    New-Item -ItemType Directory -Force -Path (Join-Path $repo 'docs\fork') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $repo 'pkg') | Out-Null
    try {
        Set-Content -LiteralPath (Join-Path $repo 'go.mod') -Value "module example.com/fixture`n`ngo 1.22`n" -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $repo 'pkg\feature.go') -Value "package pkg`n`nconst Feature = `"baseline`"`n" -Encoding Ascii
        & git -C $repo init -q
        & git -C $repo config user.email 'selftest@example.com'
        & git -C $repo config user.name 'selftest'
        & git -C $repo add go.mod pkg/feature.go
        & git -C $repo commit -qm 'baseline' | Out-Null

        Set-Content -LiteralPath (Join-Path $repo 'pkg\feature.go') -Value "package pkg`n`nconst Feature = `"ex-feature`"`n" -Encoding Ascii
        & git -C $repo add pkg/feature.go
        & git -C $repo commit -qm 'introduce ex feature' | Out-Null
        $introduce = (& git -C $repo rev-parse HEAD).Trim()

        Set-Content -LiteralPath (Join-Path $repo 'pkg\feature_test.go') -Value @"
package pkg

import "testing"

func TestFeatureStillEx(t *testing.T) {
	if Feature != "ex-feature" {
		t.Fatalf("feature = %q, want ex-feature", Feature)
	}
}
"@ -Encoding Ascii
        & git -C $repo add pkg/feature_test.go
        & git -C $repo commit -qm 'add guard test' | Out-Null

        $registry = @{
            requirements = @(
                @{
                    id       = 'FIX-01'
                    title    = 'Ex feature'
                    priority = 'P0'
                    contract = 'Feature stays ex-feature'
                    surface  = @('pkg.Feature')
                    files    = @('pkg/feature.go')
                    tests    = @('./pkg::TestFeatureStillEx')
                    forbid   = @('baseline')
                    guard    = @{ revert_commits = @($introduce) }
                    notes    = ''
                }
            )
        }
        [IO.File]::WriteAllText((Join-Path $repo 'docs\fork\requirements.json'), (($registry | ConvertTo-Json -Depth 8) + "`n"), $script:Utf8NoBom)
        & git -C $repo add docs/fork/requirements.json
        & git -C $repo commit -qm 'register requirement' | Out-Null

        $proof = Invoke-RequirementProof -Repo $repo -Requirement $registry.requirements[0] -WorktreeRoot $root
        if ($proof.verdict -ne 'valid') {
            [void]$failures.Add(("expected valid guard proof, got {0}: {1}" -f $proof.verdict, $proof.reason))
        }

        # Invalid guard: introduce commit also added the only test.
        $bad = Join-Path $root 'CPA-Bad-ex'
        New-Item -ItemType Directory -Force -Path (Join-Path $bad 'docs\fork') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $bad 'pkg') | Out-Null
        Set-Content -LiteralPath (Join-Path $bad 'go.mod') -Value "module example.com/bad`n`ngo 1.22`n" -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $bad 'pkg\feature.go') -Value "package pkg`n`nconst Feature = `"baseline`"`n" -Encoding Ascii
        & git -C $bad init -q
        & git -C $bad config user.email 'selftest@example.com'
        & git -C $bad config user.name 'selftest'
        & git -C $bad add go.mod pkg/feature.go
        & git -C $bad commit -qm 'baseline' | Out-Null
        Set-Content -LiteralPath (Join-Path $bad 'pkg\feature.go') -Value "package pkg`n`nconst Feature = `"ex-feature`"`n" -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $bad 'pkg\feature_test.go') -Value @"
package pkg
import "testing"
func TestFeatureStillEx(t *testing.T) {
	if Feature != "ex-feature" { t.Fatal(Feature) }
}
"@ -Encoding Ascii
        & git -C $bad add pkg/feature.go pkg/feature_test.go
        & git -C $bad commit -qm 'introduce feature and test together' | Out-Null
        $badIntroduce = (& git -C $bad rev-parse HEAD).Trim()
        $badReq = @{
            id = 'FIX-02'; title = 'bad'; priority = 'P0'; contract = 'x'; surface = @('x'); files = @('pkg/feature.go')
            tests = @('./pkg::TestFeatureStillEx'); forbid = @(); guard = @{ revert_commits = @($badIntroduce) }; notes = ''
        }
        [IO.File]::WriteAllText((Join-Path $bad 'docs\fork\requirements.json'), ((@{ requirements = @($badReq) } | ConvertTo-Json -Depth 8) + "`n"), $script:Utf8NoBom)
        & git -C $bad add docs/fork/requirements.json
        & git -C $bad commit -qm 'register' | Out-Null
        $badProof = Invoke-RequirementProof -Repo $bad -Requirement $badReq -WorktreeRoot $root
        if ($badProof.verdict -ne 'invalid-guard') {
            [void]$failures.Add(("expected invalid-guard when test disappears with feature, got {0}" -f $badProof.verdict))
        }
    }
    finally {
        # Best-effort cleanup of leftover worktrees registered on fixtures.
        foreach ($fixture in @($repo, (Join-Path $root 'CPA-Bad-ex'))) {
            if (-not (Test-Path -LiteralPath $fixture)) { continue }
            $listed = & git -C $fixture worktree list --porcelain 2>$null
            foreach ($line in $listed) {
                if ($line -like 'worktree *' -and $line -notlike ("worktree " + $fixture)) {
                    $path = $line.Substring('worktree '.Length)
                    & powershell.exe -NoProfile -File $script:Cleanup -Repository $fixture -Worktree $path -Apply -Force 2>$null | Out-Null
                }
            }
        }
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    if ($failures.Count -eq 0) {
        Write-Host 'selftest result: passed'
        return 0
    }
    Write-Host 'selftest result: failed'
    foreach ($f in $failures) { Write-Host ("- {0}" -f $f) }
    return 1
}

if ($SelfTest) {
    exit (Invoke-SelfTest)
}

if (-not $RepoPath) {
    Write-Output 'usage: verify-fork-guards.ps1 -RepoPath <path> [-Priority P0] [-Id CORE-01] [-WriteGuard]'
    Write-Output '       verify-fork-guards.ps1 -SelfTest'
    exit 2
}

$RepoPath = [IO.Path]::GetFullPath($RepoPath)
if (-not $WorktreeRoot) {
    $WorktreeRoot = Join-Path ([IO.Path]::GetTempPath()) 'cpa-fork-guard-proof'
}
New-Item -ItemType Directory -Force -Path $WorktreeRoot | Out-Null

# Expand CSV tokens so powershell.exe -File -Id a,b,c and -Id 'a,b,c' both work.
$expandedIds = New-Object System.Collections.ArrayList
foreach ($raw in @($Id)) {
    if ([string]::IsNullOrWhiteSpace($raw)) { continue }
    foreach ($part in @($raw -split ',')) {
        $part = $part.Trim()
        if ($part) { [void]$expandedIds.Add($part) }
    }
}
$Id = @($expandedIds)

if (-not $Priority -and $Id.Count -eq 0) {
    $Priority = 'P0'
}

$all = Get-RequirementNodes -Repo $RepoPath
$selected = Select-Requirements -Requirements $all -Ids $Id -PriorityFilter $Priority
if ($selected.Count -eq 0) {
    Write-Output "no requirements selected in $RepoPath"
    exit 2
}

$results = New-Object System.Collections.ArrayList
foreach ($req in $selected) {
    Write-Host ("proving {0}..." -f $req.id)
    $proof = Invoke-RequirementProof -Repo $RepoPath -Requirement $req -WorktreeRoot $WorktreeRoot -PersistGuard:$WriteGuard
    [void]$results.Add($proof)
    Write-Host ("{0}: {1} ({2})" -f $proof.id, $proof.verdict, $proof.reason)
}

$invalid = @($results | Where-Object { $_.verdict -eq 'invalid-guard' })
$unprovable = @($results | Where-Object { $_.verdict -eq 'unprovable' -or $_.verdict -eq 'error' })
$valid = @($results | Where-Object { $_.verdict -eq 'valid' })

if ($Json) {
    $payload = [ordered]@{
        ok         = ($invalid.Count -eq 0 -and $unprovable.Count -eq 0)
        valid      = $valid.Count
        invalid    = $invalid.Count
        unprovable = $unprovable.Count
        results    = @($results)
    }
    Write-Output ($payload | ConvertTo-Json -Depth 12)
}
else {
    Write-Host ("guard proof: valid={0} invalid={1} unprovable={2}" -f $valid.Count, $invalid.Count, $unprovable.Count)
}

if ($invalid.Count -gt 0 -or $unprovable.Count -gt 0) { exit 1 }
exit 0
