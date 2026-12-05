<#
    Pester 3.4 tests for ops/verify-fork-guards.ps1 (CPA #126).
#>

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'ops\verify-fork-guards.ps1'))) {
    $repoRoot = Split-Path -Parent $PSScriptRoot
}
$script:tool = Join-Path $repoRoot 'ops\verify-fork-guards.ps1'

Describe 'verify-fork-guards.ps1' {
    It 'SelfTest passes' {
        $output = & powershell.exe -NoProfile -File $script:tool -SelfTest 2>&1 | Out-String
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            throw "SelfTest exit=$code output=$output"
        }
    }
}
