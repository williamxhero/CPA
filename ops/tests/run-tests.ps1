<#
.SYNOPSIS
    Run the offline operations test suite and exit with its failure count.

.DESCRIPTION
    Uses Pester 3.4 (the version shipped with Windows PowerShell 5.1). Exit code
    equals the number of failed tests, so a green run exits 0.

.EXAMPLE
    powershell -File ops\tests\run-tests.ps1
#>

[CmdletBinding()]
param(
    [string[]]$Path
)

$ErrorActionPreference = 'Stop'

if (-not $Path) {
    $Path = @(
        (Join-Path $PSScriptRoot 'CatalogIdentity.Tests.ps1'),
        (Join-Path $PSScriptRoot 'CatalogGuardHook.Tests.ps1'),
        (Join-Path $PSScriptRoot 'CatalogWindow.Tests.ps1'),
        (Join-Path $PSScriptRoot 'ForkRequirements.Tests.ps1'),
        (Join-Path $PSScriptRoot 'ForkRegression.Tests.ps1'),
        (Join-Path $PSScriptRoot 'ForkGuards.Tests.ps1'),
        (Join-Path $PSScriptRoot 'DeployLocalCpaCore.Tests.ps1')
    )
}
foreach ($file in @($Path)) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        Write-Host "test file not found: $file"
        exit 1
    }
}

$result = Invoke-Pester -Path $Path -PassThru

if ($null -eq $result) {
    Write-Host 'pester did not return a result object'
    exit 1
}

Write-Host ("pester: total={0} passed={1} failed={2} skipped={3} path={4}" -f `
        $result.TotalCount, $result.PassedCount, $result.FailedCount, $result.SkippedCount, ($Path -join '; '))

exit $result.FailedCount
