<#
.SYNOPSIS
    Pester 3.4 tests for the post-start catalog identity guard hook.

.DESCRIPTION
    Every test builds a catalog fixture under $env:TEMP (fake seal key, no
    Windows service is started or stopped) and then calls the hook, which runs
    the real guard in a child Windows PowerShell process and appends its report
    to a log file.

    Run with: powershell -File ops\tests\run-tests.ps1
#>

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent (Split-Path -Parent $here)

. (Join-Path $repoRoot 'ops\lib\CatalogIdentity.ps1')
. (Join-Path $PSScriptRoot 'CatalogFixtures.ps1')
. (Join-Path $repoRoot 'ops\lib\CatalogGuardHook.ps1')

Describe 'CatalogGuardHook' {
    BeforeEach {
        $script:hookRoot = New-FixtureRoot
    }
    AfterEach {
        Remove-FixtureRoot -Root $script:hookRoot
    }

    It 'returns 0 and logs the exit code and healthy summary for a healthy catalog' {
        $fx = New-CatalogFixture -Root $script:hookRoot -Variant Healthy
        $logPath = Join-Path $script:hookRoot 'logs\deploy.log'

        $exit = Invoke-CatalogGuardAfterStart -RepoRoot $repoRoot -LogPath $logPath -ConfigPath $fx.ConfigPath
        $exit | Should Be 0

        (Test-Path -LiteralPath $logPath -PathType Leaf) | Should Be $true
        $log = [System.IO.File]::ReadAllText($logPath)
        $log | Should Match 'catalog identity guard after start'
        $log | Should Match 'exit code: 0'
        $log | Should Match 'catalog identity healthy'
    }

    It 'returns 1 and logs the drift report for a drifted catalog' {
        $fx = New-CatalogFixture -Root $script:hookRoot -Variant Drifted
        $logPath = Join-Path $script:hookRoot 'logs\deploy.log'

        $exit = Invoke-CatalogGuardAfterStart -RepoRoot $repoRoot -LogPath $logPath -ConfigPath $fx.ConfigPath
        $exit | Should Be 1

        $log = [System.IO.File]::ReadAllText($logPath)
        $log | Should Match 'exit code: 1'
        $log | Should Match 'catalog identity drift detected'
        $log | Should Match 'drifted records: 3'
    }

    It 'returns 2 and says so in the log when the guard script is missing' {
        $fakeRepo = Join-Path $script:hookRoot 'fake-repo'
        New-Item -ItemType Directory -Path $fakeRepo -Force | Out-Null
        $logPath = Join-Path $script:hookRoot 'logs\missing.log'

        $exit = Invoke-CatalogGuardAfterStart -RepoRoot $fakeRepo -LogPath $logPath
        $exit | Should Be 2

        (Test-Path -LiteralPath $logPath -PathType Leaf) | Should Be $true
        $log = [System.IO.File]::ReadAllText($logPath)
        $log | Should Match 'exit code: 2'
        $log | Should Match 'guard script not found'
        $log | Should Match ([regex]::Escape((Join-Path $fakeRepo 'ops\catalog-identity-guard.ps1')))
    }

    It 'creates the log directory when it does not exist' {
        $fx = New-CatalogFixture -Root $script:hookRoot -Variant Healthy
        $logDir = Join-Path $script:hookRoot 'deep\logs\guard'
        $logPath = Join-Path $logDir 'after-start.log'
        (Test-Path -LiteralPath $logDir) | Should Be $false

        $exit = Invoke-CatalogGuardAfterStart -RepoRoot $repoRoot -LogPath $logPath -ConfigPath $fx.ConfigPath
        $exit | Should Be 0

        (Test-Path -LiteralPath $logDir -PathType Container) | Should Be $true
        (Test-Path -LiteralPath $logPath -PathType Leaf) | Should Be $true
    }
}
