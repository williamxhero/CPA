<#
    Pester 3.4 tests for ops/run-fork-regression.ps1 (CPA #125).
#>

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'ops\run-fork-regression.ps1'))) {
    $repoRoot = Split-Path -Parent $PSScriptRoot
}
$script:runner = Join-Path $repoRoot 'ops\run-fork-regression.ps1'

Describe 'run-fork-regression.ps1' {
    It 'SelfTest passes' {
        $output = & powershell.exe -NoProfile -File $script:runner -SelfTest 2>&1 | Out-String
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            throw "SelfTest exit=$code output=$output"
        }
    }

    It 'refuses unfinished L2 with non-zero exit' {
        $outDir = Join-Path ([IO.Path]::GetTempPath()) ('cpa-l2-' + [guid]::NewGuid().ToString('N'))
        try {
            & powershell.exe -NoProfile -File $script:runner -Stage l2 -Repos CPA-Core-ex -HubPath $repoRoot -OutDir $outDir 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) {
                throw 'L2 stage exited 0 before adapters were wired'
            }
            $summaryPath = Join-Path $outDir 'summary.json'
            if (-not (Test-Path -LiteralPath $summaryPath)) {
                throw "missing summary: $summaryPath"
            }
            $summary = Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            if ($summary.ok) {
                throw 'summary.ok should be false for unfinished L2'
            }
        }
        finally {
            Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
