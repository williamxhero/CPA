<#
.SYNOPSIS
    Pester 3.4 tests for the fork requirements registry checker.

.DESCRIPTION
    Every test builds a throw-away child repository under $env:TEMP with a
    docs/fork/requirements.json registry, a Go test, a front-end test, a
    protected file and a retired requirement. No child repository from the
    workspace is read and no compiler or test runner is invoked.

    Run with: powershell -File ops\tests\run-tests.ps1
#>

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent (Split-Path -Parent $here)
$script:checker = Join-Path $repoRoot 'ops\check-fork-requirements.ps1'

function New-ForkRequirementsFixture {
    param([string]$Name = 'CPA-Fixture')

    $root = Join-Path ([IO.Path]::GetTempPath()) ('cpa-fork-requirements-' + [guid]::NewGuid().ToString('N'))
    $repo = Join-Path $root $Name
    $registryDir = Join-Path $repo 'docs\fork'
    $goDir = Join-Path $repo 'internal\sample'
    $webDir = Join-Path $repo 'web\src'
    foreach ($dir in @($registryDir, $goDir, $webDir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $registryPath = Join-Path $registryDir 'requirements.json'
    $renderPath = Join-Path $registryDir 'REQUIREMENTS.md'
    $protectedPath = Join-Path $registryDir 'protected.md'
    $goPath = Join-Path $goDir 'sample.go'
    $goTestPath = Join-Path $goDir 'sample_test.go'
    $webTestPath = Join-Path $webDir 'sample.test.ts'

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($protectedPath, "# Protected`n`nDo not delete this contract fixture.`n", $utf8)
    [IO.File]::WriteAllText($goPath, "package sample`n`nfunc Sample() string { return `"sample`" }`n", $utf8)
    [IO.File]::WriteAllText($goTestPath, @'
package sample

import "testing"

// fork-requirement: FIX-01
func TestSampleGuard(t *testing.T) {
	if Sample() != "sample" {
		t.Fatal("sample changed")
	}
}
'@, $utf8)
    [IO.File]::WriteAllText($webTestPath, @'
/* fork-requirement: FIX-02 */
import { describe, it } from 'vitest'

describe('sample suite', () => {
  it('renders sample', () => {})
})
'@, $utf8)

    $registry = [ordered]@{
        requirements = @(
            [ordered]@{
                id       = 'FIX-01'
                title    = 'Sample guard'
                priority = 'P0'
                contract = 'The sample contract stays local to the fork.'
                surface  = @('internal/sample')
                files    = @('internal/sample/sample.go', 'docs/fork/protected.md')
                tests    = @('./internal/sample::TestSampleGuard')
                forbid   = @('UPSTREAM_LEGACY_BALANCE_TOKEN')
                guard    = [ordered]@{ verified = '2026-12-02'; revert_commits = @('abc1234') }
                notes    = ''
            }
            [ordered]@{
                id       = 'FIX-02'
                title    = 'Sample panel'
                priority = 'P1'
                contract = 'The sample panel keeps rendering.'
                surface  = @('web/src')
                files    = @('web/src/sample.test.ts')
                tests    = @('web/src/sample.test.ts::sample suite > renders sample')
                forbid   = @('UPSTREAM_OLD_PANEL_TOKEN')
                guard    = [ordered]@{ verified = '' }
                notes    = ''
            }
            [ordered]@{
                id       = 'FIX-03'
                title    = 'Manual deployment smoke'
                priority = 'P2'
                contract = 'Deployment smoke remains documented.'
                surface  = @('ops')
                files    = @('docs/fork/protected.md')
                tests    = @()
                forbid   = @()
                guard    = [ordered]@{}
                notes    = 'manual: run the deployment smoke on a Windows host'
            }
            [ordered]@{
                id       = 'FIX-04'
                title    = 'Retired route'
                priority = 'P2'
                contract = 'Removed route stays removed.'
                surface  = @('web')
                files    = @()
                tests    = @()
                forbid   = @()
                guard    = [ordered]@{}
                notes    = 'retired in commit abc1234; deleted route handler and its tests'
                retired  = $true
            }
        )
    }

    [IO.File]::WriteAllText($registryPath, (($registry | ConvertTo-Json -Depth 12) + "`n"), $utf8)

    return [pscustomobject]@{
        Root         = $root
        Repo         = $repo
        RegistryPath = $registryPath
        RenderPath   = $renderPath
        ProtectedPath = $protectedPath
        GoPath       = $goPath
        GoTestPath   = $goTestPath
        WebTestPath  = $webTestPath
    }
}

function Remove-ForkRequirementsFixture {
    param($Fixture)
    if ($Fixture -and (Test-Path -LiteralPath $Fixture.Root)) {
        Remove-Item -LiteralPath $Fixture.Root -Recurse -Force
    }
}

function Invoke-ForkRequirementsChecker {
    param(
        [string]$RepoPath,
        [string]$HubPath,
        [switch]$Render,
        [switch]$SelfTest,
        [switch]$Json
    )

    $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:checker)
    if ($RepoPath) { $arguments += @('-RepoPath', $RepoPath) }
    if ($HubPath) { $arguments += @('-HubPath', $HubPath) }
    if ($Render) { $arguments += '-Render' }
    if ($SelfTest) { $arguments += '-SelfTest' }
    if ($Json) { $arguments += '-Json' }

    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = Join-Path $PSHOME 'powershell.exe'
    $info.Arguments = ($arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
        }
    }
    finally { $process.Dispose() }
}

function Set-ForkRequirementField {
    param($Fixture, [string]$Field, $Value, [int]$Index = 0)
    $json = [IO.File]::ReadAllText($Fixture.RegistryPath) | ConvertFrom-Json
    $json.requirements[$Index].$Field = $Value
    [IO.File]::WriteAllText($Fixture.RegistryPath, ($json | ConvertTo-Json -Depth 12))
}

function Write-ForkFixtureFile {
    param([string]$Root, [string]$Path, [string]$Text)
    $fullPath = Join-Path $Root $Path
    [IO.Directory]::CreateDirectory((Split-Path -Parent $fullPath)) | Out-Null
    [IO.File]::WriteAllText($fullPath, $Text)
    return $fullPath
}

function Assert-ForkFailure {
    param($Result, [string]$Id, [string]$File, [string]$Reason)
    $Result.ExitCode | Should Be 1
    $summary = $Result.Output | ConvertFrom-Json
    $summary.failureCount | Should Be 1
    $failure = $summary.repositories[0].failures[0]
    $failure.id | Should Be $Id
    $failure.file | Should Be $File
    $failure.reason | Should Match ('^' + [regex]::Escape($Reason))
}

Describe 'check-fork-requirements.ps1' {
    BeforeEach {
        $script:fixture = New-ForkRequirementsFixture
    }
    AfterEach {
        Remove-ForkRequirementsFixture -Fixture $script:fixture
    }

    It 'renders the markdown view and then passes the consistency check' {
        $render = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo -Render
        $render.ExitCode | Should Be 0
        (Test-Path -LiteralPath $script:fixture.RenderPath -PathType Leaf) | Should Be $true

        $markdown = [IO.File]::ReadAllText($script:fixture.RenderPath)
        $markdown | Should Match '\| ID \| Priority \| Contract \| Tests \| Guard \|'
        $markdown | Should Match '\| FIX-01 \| P0 \|'
        $markdown | Should Match '\| FIX-04 \| P2 \|'
        $markdown | Should Match 'retired'

        $check = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $check.ExitCode | Should Be 0
        $check.Output | Should Match 'ok'
    }

    It 'fails when a mapped test node is missing from the source' {
        $text = [IO.File]::ReadAllText($script:fixture.GoTestPath) -replace 'func TestSampleGuard\(', 'func TestSampleGuardRenamed('
        [IO.File]::WriteAllText($script:fixture.GoTestPath, $text)

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'FIX-01'
        $result.Output | Should Match 'reason=test node not found'
    }

    It 'fails when the fork-requirement marker is missing from the mapped test file' {
        $text = [IO.File]::ReadAllText($script:fixture.GoTestPath) -replace '// fork-requirement: FIX-01', '// marker removed'
        [IO.File]::WriteAllText($script:fixture.GoTestPath, $text)

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'FIX-01'
        $result.Output | Should Match 'reason=fork-requirement marker missing'
    }

    It 'fails when a protected file is deleted' {
        Remove-Item -LiteralPath $script:fixture.ProtectedPath -Force

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'FIX-01'
        $result.Output | Should Match 'reason=file missing'
    }

    It 'fails when a forbid pattern matches a tracked or existing text file' {
        Add-Content -LiteralPath $script:fixture.GoPath -Value 'const UPSTREAM_LEGACY_BALANCE_TOKEN = "regressed"'

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'FIX-01'
        $result.Output | Should Match 'reason=forbid pattern matched'
        $result.Output | Should Match 'sample\.go:\d+'
    }

    It 'runs forbid regexes as written, including word boundaries, character classes and escapes' {
        $fixture = $script:fixture
        Set-ForkRequirementField $fixture forbid @('\bofficial_balance\b', 'legacy[0-9]FEATURE', 'prefix\x5Froute')
        Set-ForkRequirementField $fixture forbid @('(?i)obsolete(?-i:Route)') -Index 1
        [IO.File]::WriteAllText($fixture.GoPath, "official_balances legacyXFEATURE prefix-route OBSOLETEROUTE`n")
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0

        [IO.File]::AppendAllText($fixture.GoPath, "official_balance legacy7FEATURE prefix_route OBSOLETERoute`n")
        $result = Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json
        $result.ExitCode | Should Be 1
        $failures = ($result.Output | ConvertFrom-Json).repositories[0].failures
        ($failures.reason -join '; ') | Should Be 'forbid pattern matched: \bofficial_balance\b; forbid pattern matched: legacy[0-9]FEATURE; forbid pattern matched: prefix\x5Froute; forbid pattern matched: (?i)obsolete(?-i:Route)'
        ($failures.file | Select-Object -Unique) | Should Be 'internal/sample/sample.go:2'
    }

    It 'fails when the rendered view is stale' {
        $render = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo -Render
        $render.ExitCode | Should Be 0

        Set-ForkRequirementField -Fixture $script:fixture -Field 'contract' -Value 'Changed contract that needs a re-render.'

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'FIX-01'
        $result.Output | Should Match 'reason=rendered view is stale'
    }

    It 'fails with the repository and path when the registry is missing' {
        Remove-Item -LiteralPath $script:fixture.RegistryPath -Force

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'CPA-Fixture'
        $result.Output | Should Match 'requirements registry missing'
        $result.Output | Should Match 'requirements\.json'
    }

    It 'rejects an empty requirements array even with Render' {
        [IO.File]::WriteAllText($script:fixture.RegistryPath, '{"requirements":[]}')
        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo -Render -Json
        $result.ExitCode | Should Be 1
        $failure = ($result.Output | ConvertFrom-Json).repositories[0].failures[0]
        $failure.file | Should Be 'docs/fork/requirements.json'
        $failure.reason | Should Be 'requirements must not be empty'
    }

    It 'reports an empty ID by row and rejects lowercase and non-ASCII IDs' {
        $fixture = $script:fixture
        Set-ForkRequirementField $fixture id ''
        Set-ForkRequirementField $fixture id 'fix-02' -Index 1
        Set-ForkRequirementField $fixture id ('FIX-0' + [char]0x0663) -Index 2
        $result = Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render -Json
        $result.ExitCode | Should Be 1
        $failures = ($result.Output | ConvertFrom-Json).repositories[0].failures
        $failures[0].id | Should Be '(requirement #1)'
        $failures[0].file | Should Be 'docs/fork/requirements.json'
        $failures[0].reason | Should Be 'invalid id: must not be empty'
        ($failures | Where-Object { $_.reason -like 'invalid id:*expected*' }).Count | Should Be 2
    }

    It 'requires a forbid rule for an active P0 but not a retired P0' {
        $fixture = $script:fixture
        Set-ForkRequirementField $fixture priority 'P0' -Index 3
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0
        Set-ForkRequirementField $fixture forbid @()
        $result = Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json
        $result.ExitCode | Should Be 1
        $failures = ($result.Output | ConvertFrom-Json).repositories[0].failures
        $failures.Count | Should Be 1
        $failures[0].id | Should Be 'FIX-01'
        $failures[0].reason | Should Be 'forbid must not be empty: active P0 requires at least one pattern'

        $json = [IO.File]::ReadAllText($fixture.RegistryPath) | ConvertFrom-Json
        $json.requirements[0].PSObject.Properties.Remove('forbid')
        [IO.File]::WriteAllText($fixture.RegistryPath, ($json | ConvertTo-Json -Depth 12))
        $missing = Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json
        $missing.ExitCode | Should Be 1
        ($missing.Output | ConvertFrom-Json).repositories[0].failures[0].reason | Should Be 'missing field: forbid'
    }

    It 'fails a P2 requirement with no tests unless notes carry a manual reason' {
        $json = [IO.File]::ReadAllText($script:fixture.RegistryPath) | ConvertFrom-Json
        $json.requirements[2].notes = 'no automated coverage yet'
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($script:fixture.RegistryPath, (($json | ConvertTo-Json -Depth 12) + "`n"), $utf8)

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'FIX-03'
        $result.Output | Should Match 'reason=manual reason missing'
    }

    It 'fails a retired requirement without deletion evidence in notes' {
        $json = [IO.File]::ReadAllText($script:fixture.RegistryPath) | ConvertFrom-Json
        $json.requirements[3].notes = 'this requirement was removed'
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($script:fixture.RegistryPath, (($json | ConvertTo-Json -Depth 12) + "`n"), $utf8)

        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo
        $result.ExitCode | Should Not Be 0
        $result.Output | Should Match 'FIX-04'
        $result.Output | Should Match 'reason=retired notes missing deletion evidence'
    }

    It 'maps a unittest method to its TestCase class, not another class or a docstring' {
        $fixture = $script:fixture
        $file = 'ops/windows/test_deploy_plugin.py'
        Set-ForkRequirementField $fixture tests @("${file}::unittest:DeploymentTests.test_rollback_restores_hash_and_records_result")
        $source = @'
import unittest

# fork-requirement: FIX-01
class DeploymentTests(unittest.TestCase):
    def test_rollback_restores_hash_and_records_result(self):
        pass

    def test_other(self):
        """
    def test_rollback_restores_hash_and_records_result(self):
        """
        pass

class OtherTests(unittest.TestCase):
    def test_rollback_restores_hash_and_records_result(self):
        pass
'@
        $testFile = Write-ForkFixtureFile $fixture.Repo $file $source
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0
        [IO.File]::WriteAllText($testFile, $source.Replace('# fork-requirement: FIX-01', '# removed'))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-01' $file 'fork-requirement marker missing'
        [IO.File]::WriteAllText($testFile, ($source -creplace '(?s)    def test_rollback_restores_hash_and_records_result\(self\):\r?\n        pass(?=\s+def test_other)', ''))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-01' $file 'test node not found in source'
    }

    It 'maps a Qwen script Case declared by ValidateSet and rejects a removed case' {
        $fixture = $script:fixture
        $file = 'ops/tests/refresh-qwen-quota.test.ps1'
        Set-ForkRequirementField $fixture tests @("${file}::case:BudgetMaximum")
        $source = @'
# fork-requirement: FIX-01
param(
    [Parameter(Mandatory=$true)][string]$ArtifactDirectory,
    [ValidateSet('Success','BudgetMaximum')][string]$Case='Success'
)
if($Case -eq 'BudgetMaximum') { '60s' }
'@
        $testFile = Write-ForkFixtureFile $fixture.Repo $file $source
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0
        [IO.File]::WriteAllText($testFile, $source.Replace('# fork-requirement: FIX-01', '# removed'))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-01' $file 'fork-requirement marker missing'
        [IO.File]::WriteAllText($testFile, $source.Replace(",'BudgetMaximum'", ''))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-01' $file 'test node not found in source'
    }

    It 'maps a local Pester It declaration and does not accept strings as nodes' {
        $fixture = $script:fixture
        $file = 'ops/tests/Deployment.Tests.ps1'
        Set-ForkRequirementField $fixture tests @("${file}::pester:restores the old binary")
        $source = @'
# fork-requirement: FIX-01
Describe 'deployment' {
    It 'restores the old binary' { $true | Should Be $true }
}
$decoy = "It 'restores the old binary' {}"
'@
        $testFile = Write-ForkFixtureFile $fixture.Repo $file $source
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0
        [IO.File]::WriteAllText($testFile, ($source -replace '(?m)^    It .*$', ''))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-01' $file 'test node not found in source'
    }

    It 'resolves only CORE-15 hub anchors using the operator-supplied hub, without scanning the hub for forbid' {
        $fixture = $script:fixture
        $hub = Join-Path $fixture.Root 'separate/hub'
        $file = 'ops/tests/DeployLocalCpaCore.Tests.ps1'
        $scriptFile = 'ops/deploy-local-cpa-core.ps1'
        $source = @'
# fork-requirement: CORE-15
Describe 'Core deployment' {
    It 'rolls back an unready binary' { $true | Should Be $true }
}
'@
        $testFile = Write-ForkFixtureFile $hub $file $source
        $protected = Write-ForkFixtureFile $hub $scriptFile '# UPSTREAM_LEGACY_BALANCE_TOKEN lives outside Core'
        Set-ForkRequirementField $fixture id 'CORE-15'
        Set-ForkRequirementField $fixture files @("hub:$scriptFile")
        Set-ForkRequirementField $fixture tests @("hub:${file}::pester:rolls back an unready binary")
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -HubPath $hub -Render).ExitCode | Should Be 0

        [IO.File]::WriteAllText($testFile, $source.Replace('# fork-requirement: CORE-15', '# removed'))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -HubPath $hub -Json) 'CORE-15' "hub:$file" 'fork-requirement marker missing'
        [IO.File]::WriteAllText($testFile, $source.Replace('rolls back an unready binary', 'renamed'))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -HubPath $hub -Json) 'CORE-15' "hub:$file" 'test node not found in source'
        [IO.File]::WriteAllText($testFile, $source)
        Remove-Item -LiteralPath $protected
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -HubPath $hub -Json) 'CORE-15' "hub:$scriptFile" 'file missing'

        $outside = Write-ForkFixtureFile $hub 'ops/private.ps1' $source
        Set-ForkRequirementField $fixture files @('hub:ops/private.ps1')
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -HubPath $hub -Json) 'CORE-15' 'hub:ops/private.ps1' 'hub path not allowed'
        Set-ForkRequirementField $fixture tests @("hub:${file}::pester:rolls back an unready binary") -Index 1
        $denied = (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -HubPath $hub -Render -Json).Output | ConvertFrom-Json
        $foreign = $denied.repositories[0].failures | Where-Object { $_.id -eq 'FIX-02' }
        $foreign.reason | Should Match '^hub path not allowed'
    }

    It 'rejects local traversal and absolute test paths even when the external targets exist' {
        $fixture = $script:fixture
        $path = Write-ForkFixtureFile $fixture.Root 'outside/guard_test.go' "// fork-requirement: FIX-01`nfunc TestEscape(t *testing.T) {}"
        Set-ForkRequirementField $fixture files @('../outside/guard_test.go')
        Set-ForkRequirementField $fixture tests @((Split-Path -Parent $path) + '::TestEscape')
        $result = Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render -Json
        $result.ExitCode | Should Be 1
        $failures = ($result.Output | ConvertFrom-Json).repositories[0].failures
        $failures.Count | Should Be 2
        @($failures | Where-Object { $_.reason -like 'path must stay inside*' }).Count | Should Be 2
    }

    It 'does not treat an empty hub workspace as a successful all check' {
        $result = Invoke-ForkRequirementsChecker -RepoPath all -HubPath (Join-Path $script:fixture.Root 'missing-hub')
        $result.ExitCode | Should Be 2
        $result.Output | Should Match 'no CPA-\* directories found under HubPath'
    }

    It 'does not cross a nested repository for forbid or local mappings' {
        $fixture = $script:fixture
        $path = Write-ForkFixtureFile $fixture.Repo 'inner/sample_test.go' "// fork-requirement: FIX-01`nfunc TestInner(t *testing.T) {} // UPSTREAM_LEGACY_BALANCE_TOKEN"
        $gitFile = Write-ForkFixtureFile $fixture.Repo 'inner/.git' 'gitdir: /not-used'
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0
        Set-ForkRequirementField $fixture tests @('inner::TestInner')
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render -Json) 'FIX-01' 'inner' 'path must stay inside'
    }

    It 'requires the web case to be a direct child of the exact named suite' {
        $fixture = $script:fixture
        $file = 'web/src/sample.test.ts'
        $source = @'
/* fork-requirement: FIX-02 */
describe('sample suite', () => {
  it('renders sample', () => {})
})
describe('neighbor suite', () => {
  it('renders sample', () => {})
})
'@
        [IO.File]::WriteAllText($fixture.WebTestPath, $source)
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0
        [IO.File]::WriteAllText($fixture.WebTestPath, $source.Replace('/* fork-requirement: FIX-02 */', 'const example = "/* fork-requirement: FIX-02 */"'))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-02' $file 'fork-requirement marker missing'
        $declaration = "  it('renders sample', () => {})"
        [IO.File]::WriteAllText($fixture.WebTestPath, $source.Remove($source.IndexOf($declaration), $declaration.Length))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-02' $file 'test node not found in source'
        [IO.File]::WriteAllText($fixture.WebTestPath, $source.Replace("describe('sample suite'", "describe('wrong suite'"))
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Json) 'FIX-02' $file 'test node not found in source'
    }

    It 'does not count web test text in comments, strings, helpers or a different nesting level' {
        $fixture = $script:fixture
        $file = 'web/src/sample.test.ts'
        [IO.File]::WriteAllText($fixture.WebTestPath, @'
/* fork-requirement: FIX-02 */
const snippet = `
describe('sample suite', () => {
  it('renders sample', () => {})
})`
describe('sample suite', () => {
  // it('renders sample', () => {})
  /*
  it('renders sample', () => {})
  */
  const source = "it('renders sample', () => {})"
  function helper() {
    it('renders sample', () => {})
  }
  describe('nested', () => {
    it('renders sample', () => {})
  })
})
it('renders sample', () => {})
'@)
        Assert-ForkFailure (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render -Json) 'FIX-02' $file 'test node not found in source'
        Set-ForkRequirementField $fixture tests @("${file}::sample suite > nested > renders sample") -Index 1
        (Invoke-ForkRequirementsChecker -RepoPath $fixture.Repo -Render).ExitCode | Should Be 0
    }

    It 'emits parseable JSON with repository and failure details' {
        (Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo -Render).ExitCode | Should Be 0
        $result = Invoke-ForkRequirementsChecker -RepoPath $script:fixture.Repo -Json
        $result.ExitCode | Should Be 0
        $summary = $result.Output | ConvertFrom-Json
        $summary.ok | Should Be $true
        @($summary.repositories).Count | Should Be 1
        $summary.repositories[0].repository | Should Be 'CPA-Fixture'
        $summary.repositories[0].failures.Count | Should Be 0
    }

    It 'runs the built-in self test with five red scenarios and one green scenario' {
        $result = Invoke-ForkRequirementsChecker -SelfTest
        $result.ExitCode | Should Be 0
        $result.Output | Should Match 'selftest \[test-node-missing\]: PASS'
        $result.Output | Should Match 'selftest \[fork-requirement-marker-missing\]: PASS'
        $result.Output | Should Match 'selftest \[protected-file-missing\]: PASS'
        $result.Output | Should Match 'selftest \[forbid-match\]: PASS'
        $result.Output | Should Match 'selftest \[render-stale\]: PASS'
        $result.Output | Should Match 'selftest \[valid-registry\]: PASS'
        $result.Output | Should Match 'selftest result: 6 passed, 0 failed'
    }
}
