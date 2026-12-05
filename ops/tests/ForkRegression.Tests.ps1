<#
    Pester 3.4 tests for ops/run-fork-regression.ps1 (CPA #125).
#>

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'ops\run-fork-regression.ps1'))) {
    $repoRoot = Split-Path -Parent $PSScriptRoot
}
$script:runner = Join-Path $repoRoot 'ops\run-fork-regression.ps1'
$script:l2Lib = Join-Path $repoRoot 'ops\lib\ForkRegressionL2.ps1'

Describe 'run-fork-regression.ps1' {
    It 'SelfTest passes' {
        $output = & powershell.exe -NoProfile -File $script:runner -SelfTest 2>&1 | Out-String
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            throw "SelfTest exit=$code output=$output"
        }
    }

    It 'declares Core and Manager L2 jobs' {
        . $script:l2Lib
        # Get-L2JobsForRepository returns ,$array — wrapping with @() nests it.
        $coreJobs = Get-L2JobsForRepository -RepoPath (Join-Path $repoRoot 'CPA-Core-ex') -HubPath $repoRoot
        $managerJobs = Get-L2JobsForRepository -RepoPath (Join-Path $repoRoot 'CPA-Manager-Plus-ex') -HubPath $repoRoot
        if ($coreJobs -isnot [System.Array]) { $coreJobs = @($coreJobs) }
        if ($managerJobs -isnot [System.Array]) { $managerJobs = @($managerJobs) }
        if (@($coreJobs | Where-Object { $_.id -eq 'core-go' }).Count -ne 1) {
            throw 'missing core-go L2 job'
        }
        $requiredManager = @('manager-go', 'manager-web-test', 'manager-qwen-packaged', 'manager-windows-rollback', 'manager-providers-go')
        foreach ($id in $requiredManager) {
            if (@($managerJobs | Where-Object { $_.id -eq $id }).Count -ne 1) {
                throw "missing Manager L2 job: $id"
            }
        }
    }

    It 'records Playwright as SKIP not PASS' {
        . $script:l2Lib
        $jobs = Get-L2JobsForRepository -RepoPath (Join-Path $repoRoot 'CPA-Usage-Keeper-ex') -HubPath $repoRoot
        if ($jobs -isnot [System.Array]) { $jobs = @($jobs) }
        $e2e = @($jobs | Where-Object { $_.id -eq 'keeper-playwright' })
        if ($e2e.Count -ne 1 -or -not $e2e[0].skipReason) {
            throw 'keeper-playwright must be declared with skipReason'
        }
    }
}
