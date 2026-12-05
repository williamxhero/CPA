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

function Convert-TestNodeToCommand {
    param([string]$Repo, [string]$Node)
    $node = [string]$Node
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
        }
    }
    if ($right.StartsWith('pester:') -or $left.EndsWith('.ps1')) {
        $file = Join-Path $Repo ($left -replace '/', [IO.Path]::DirectorySeparatorChar)
        return [pscustomobject]@{
            file = 'powershell.exe'
            args = @('-NoProfile', '-File', (Join-Path $HubPath 'ops\tests\run-tests.ps1'), '-Path', $file)
            cwd  = $(if ($Repo) { $Repo } else { $HubPath })
            note = $node
        }
    }
    if ($left -match '\.(tsx?|jsx?|mjs|cjs)$') {
        # Frontend nodes are executed by the owning package test runner in L2.
        # For guard proof, run the file through npm test when package.json exists.
        $pkgDir = $Repo
        if (Test-Path -LiteralPath (Join-Path $Repo 'web\package.json')) {
            $pkgDir = Join-Path $Repo 'web'
        }
        return [pscustomobject]@{
            file = 'npm'
            args = @('run', 'test', '--', $left)
            cwd  = $pkgDir
            note = $node
        }
    }
    # Go package::TestName
    $pkg = './' + ($left.TrimStart('.', '/', '\')) -replace '\\', '/'
    if ($pkg -eq './') { $pkg = './...' }
    $testName = ($right -split '/')[0]
    return [pscustomobject]@{
        file = 'go'
        args = @('test', $pkg, '-count=1', '-run', ("^{0}$" -f [regex]::Escape($testName)))
        cwd  = $Repo
        note = $node
    }
}

function Invoke-MappedTests {
    param([string]$Repo, [string[]]$Tests, [string]$LogDirectory)
    New-Item -ItemType Directory -Force -Path $LogDirectory | Out-Null
    $results = New-Object System.Collections.ArrayList
    $anyRan = $false
    $anyFailed = $false
    foreach ($node in $Tests) {
        $cmd = Convert-TestNodeToCommand -Repo $Repo -Node $node
        if ($null -eq $cmd) {
            [void]$results.Add([pscustomobject]@{ node = $node; ok = $false; skipped = $true; reason = 'unsupported test node for guard proof' })
            continue
        }
        $anyRan = $true
        $stdout = Join-Path $LogDirectory (($node -replace '[^A-Za-z0-9._-]', '_') + '.log')
        Push-Location $cmd.cwd
        try {
            $output = & $cmd.file @($cmd.args) 2>&1
            $code = $LASTEXITCODE
            if ($null -eq $code) { $code = 0 }
        }
        catch {
            $output = $_
            $code = 1
        }
        finally {
            Pop-Location
        }
        $text = ($output | Out-String)
        [IO.File]::WriteAllText($stdout, $text, $script:Utf8NoBom)
        $failed = ($code -ne 0)
        if ($failed) { $anyFailed = $true }
        [void]$results.Add([pscustomobject]@{
                node     = $node
                ok       = (-not $failed)
                skipped  = $false
                exitCode = $code
                log      = $stdout
                summary  = ($text.Trim() -split "`r?`n" | Select-Object -Last 8) -join ' | '
            })
    }
    return [pscustomobject]@{
        ran      = $anyRan
        failed   = $anyFailed
        results  = @($results)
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

function Invoke-RequirementProof {
    param(
        [string]$Repo,
        $Requirement,
        [string]$WorktreeRoot,
        [switch]$PersistGuard
    )
    $id = [string]$Requirement.id
    $commits = @(Get-RevertCommits -Requirement $Requirement)
    if ($commits.Count -eq 0) {
        return [pscustomobject]@{
            id        = $id
            verdict   = 'unprovable'
            ok        = $false
            reason    = 'guard.revert_commits (or guard.introduce) missing; record an introduce commit or alternative proof'
            command   = ''
            evidence  = $null
        }
    }
    $tests = @()
    if ($Requirement -is [hashtable] -and $Requirement.ContainsKey('tests')) {
        $tests = @($Requirement['tests'])
    }
    elseif ($Requirement.PSObject.Properties['tests']) {
        $tests = @($Requirement.tests)
    }
    if ($tests.Count -eq 0) {
        return [pscustomobject]@{
            id      = $id
            verdict = 'unprovable'
            ok      = $false
            reason  = 'no mapped tests to expect RED after revert'
            command = ''
            evidence = $null
        }
    }

    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $wt = Join-Path $WorktreeRoot ("guard-" + $id + '-' + $stamp)
    $branch = "guard-proof/" + $id + '-' + $stamp
    $head = (& git -C $Repo rev-parse HEAD).Trim()
    # git progress/errors on stderr become ErrorRecords under 2>&1; keep SilentlyContinue.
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
    try {
        foreach ($commit in $commits) {
            $ErrorActionPreference = 'SilentlyContinue'
            $revertOut = & git -C $wt revert --no-edit $commit 2>&1
            $revertExit = $LASTEXITCODE
            $ErrorActionPreference = $oldEap
            foreach ($line in @($revertOut)) { Write-Host ([string]$line) }
            if ($revertExit -ne 0) {
                return [pscustomobject]@{
                    id      = $id
                    verdict = 'unprovable'
                    ok      = $false
                    reason  = "unable to revert $commit on disposable worktree (history not separable); record alternative proof"
                    command = ("git revert --no-edit " + ($commits -join ' '))
                    evidence = $null
                }
            }
        }

        $run = Invoke-MappedTests -Repo $wt -Tests $tests -LogDirectory $logDir
        if (-not $run.ran) {
            return [pscustomobject]@{
                id      = $id
                verdict = 'unprovable'
                ok      = $false
                reason  = 'no mapped tests could be executed after revert'
                command = ($tests -join '; ')
                evidence = $run
            }
        }
        if (-not $run.failed) {
            return [pscustomobject]@{
                id      = $id
                verdict = 'invalid-guard'
                ok      = $false
                reason  = 'mapped tests stayed green after revert; guard does not detect rollback'
                command = ($tests -join '; ')
                evidence = $run
            }
        }

        $verifiedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
        $commandSummary = 'git revert --no-edit ' + ($commits -join ' ') + ' ; ' + ($tests -join ' && ')
        $resultSummary = 'revert -> red; restore worktree discarded'
        if ($PersistGuard) {
            $registryPath = Join-Path $Repo 'docs\fork\requirements.json'
            $json = [IO.File]::ReadAllText($registryPath) | ConvertFrom-Json
            foreach ($item in @($json.requirements)) {
                if ([string]$item.id -ne $id) { continue }
                if (-not $item.guard) { $item | Add-Member -NotePropertyName guard -NotePropertyValue ([pscustomobject]@{}) -Force }
                $item.guard | Add-Member -NotePropertyName verified -NotePropertyValue $verifiedAt -Force
                $item.guard | Add-Member -NotePropertyName revert_commits -NotePropertyValue @($commits) -Force
                $item.guard | Add-Member -NotePropertyName command -NotePropertyValue $commandSummary -Force
                $item.guard | Add-Member -NotePropertyName result -NotePropertyValue $resultSummary -Force
            }
            [IO.File]::WriteAllText($registryPath, (($json | ConvertTo-Json -Depth 12) + "`n"), $script:Utf8NoBom)
        }

        return [pscustomobject]@{
            id      = $id
            verdict = 'valid'
            ok      = $true
            reason  = 'mapped tests turned red after revert'
            command = $commandSummary
            evidence = [pscustomobject]@{
                verified       = $verifiedAt
                revert_commits = @($commits)
                command        = $commandSummary
                result         = $resultSummary
                runs           = $run.results
            }
        }
    }
    finally {
        Remove-ProofWorktree -PrimaryRepo $Repo -WorktreePath $wt
        $ErrorActionPreference = 'SilentlyContinue'
        & git -C $Repo branch -D $branch 2>&1 | Out-Null
        $ErrorActionPreference = $oldEap
    }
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
