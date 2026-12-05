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
        # git worktree progress is written to stderr; do not treat it as a terminating error.
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $output = & powershell.exe -NoProfile -File $script:tool -SelfTest 2>&1 | Out-String
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prev
        if ($code -ne 0) {
            throw "SelfTest exit=$code output=$output"
        }
    }
}
