<#
.SYNOPSIS
    Pester 3.4 tests for the catalog identity maintenance window
    (ops\repair-catalog-identity-window.ps1) and its stack control helpers
    (ops\lib\CpaStackControl.ps1).

.DESCRIPTION
    Every test builds its own fixture under $env:TEMP with the shared fixture
    builder and replaces every effectful helper before the window script is
    dot-sourced:

        Write-CatalogReport        captured into a list instead of the host
        Test-CatalogServiceRunning always false (the real machine runs the
                                   services; the window must not care)
        Get-CpaStackServiceState   fake statuses
        Stop-/Start-CpaStackService records the call, touches nothing
        Wait-CpaStackListenerDrain records the call, reports drained
        Wait-CpaStackReadiness     records the call, dequeues a fake result
        Invoke-CpaWindowRepair     records the call, runs the real repair tool
                                   in-process so the state really changes
        Invoke-CpaWindowGuard      records the call, returns a stubbed exit code

    No Windows service is started or stopped and no HTTP request is made.

    Run with: powershell -File ops\tests\run-tests.ps1
#>

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent (Split-Path -Parent $here)
$script:libPath = Join-Path $repoRoot 'ops\lib\CatalogIdentity.ps1'
$script:stackLibPath = Join-Path $repoRoot 'ops\lib\CpaStackControl.ps1'
$script:windowScript = Join-Path $repoRoot 'ops\repair-catalog-identity-window.ps1'
$script:repairScript = Join-Path $repoRoot 'ops\catalog-seal-repair.ps1'

. $script:libPath
. (Join-Path $repoRoot 'ops\tests\CatalogFixtures.ps1')

#region stubs

# Plain function overrides, defined before the window script is ever dot-sourced.
# The imports in ops\lib\CpaStackControl.ps1 only define a name when the caller
# has not defined it first, so these survive every import, and no Pester mock
# scope has to line up with the scope the window script happens to run in.
$script:windowCalls = New-Object 'System.Collections.Generic.List[string]'
$script:windowReport = New-Object 'System.Collections.Generic.List[string]'
$script:windowReadiness = New-Object 'System.Collections.Generic.Queue[object]'
$script:windowServiceStates = @{ LocalCPA = 'Running'; CPAUsageKeeper = 'Running'; LocalCPAManagerPlus = 'Running' }
$script:windowGuardExit = 0
$script:windowRepairExit = 0

function Write-CatalogReport {
    param([AllowEmptyString()][string]$Message = '')
    [void]$script:windowReport.Add([string]$Message)
}

function Test-CatalogServiceRunning {
    param([string]$Name = 'LocalCPA')
    return $false
}

function Get-CpaStackServiceState {
    param([Parameter(Mandatory = $true)][string]$Name)
    if ($script:windowServiceStates.ContainsKey($Name)) { return $script:windowServiceStates[$Name] }
    return 'NotInstalled'
}

function Stop-CpaStackService {
    param([Parameter(Mandatory = $true)][string]$Name)
    [void]$script:windowCalls.Add("stop:$Name")
    return 'Stopped'
}

function Start-CpaStackService {
    param([Parameter(Mandatory = $true)][string]$Name)
    [void]$script:windowCalls.Add("start:$Name")
    return 'Running'
}

function Wait-CpaStackListenerDrain {
    param([int[]]$Ports = @(8317, 8318, 18317), [int]$TimeoutSeconds = 30)
    [void]$script:windowCalls.Add('drain')
    return [pscustomobject]@{ Drained = $true; Listening = @() }
}

function Wait-CpaStackReadiness {
    param([object[]]$Checks = $null, [int]$TimeoutSeconds = 90)
    [void]$script:windowCalls.Add('readiness')
    if ($script:windowReadiness.Count -gt 0) { return $script:windowReadiness.Dequeue() }
    return [pscustomobject]@{ Ready = $true; Failed = @() }
}

function Invoke-CpaWindowRepair {
    param([string]$ConfigPath, [string]$StateDir, [string]$AuthDir, [string]$BackupRoot)

    [void]$script:windowCalls.Add('repair')
    if ($script:windowRepairExit -ne 0) {
        return [pscustomobject]@{ ExitCode = $script:windowRepairExit; Output = @('stub: repair failed') }
    }

    # Run the real repair tool in-process so the fixture state really changes;
    # its service probe is stubbed above, so it never sees the real service.
    # Dot-sourcing takes a splatted hashtable, not an argument array.
    $toolArguments = @{ ConfigPath = $ConfigPath; Apply = $true }
    if ($StateDir) { $toolArguments['StateDir'] = $StateDir }
    if ($AuthDir) { $toolArguments['AuthDir'] = $AuthDir }
    if ($BackupRoot) { $toolArguments['BackupRoot'] = $BackupRoot }
    $output = @(. $script:repairScript @toolArguments)

    $exitCode = 0
    if ($output.Count -gt 0 -and $output[-1] -is [int]) { $exitCode = $output[-1] }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = @($output | ForEach-Object { [string]$_ })
    }
}

function Invoke-CpaWindowGuard {
    param([string]$ConfigPath, [string]$StateDir, [string]$AuthDir)

    [void]$script:windowCalls.Add('guard')
    return [pscustomobject]@{
        ExitCode = $script:windowGuardExit
        Output   = @("stub guard exit=$($script:windowGuardExit)")
    }
}

function Reset-WindowStubs {
    $script:windowCalls.Clear()
    $script:windowReport.Clear()
    $script:windowReadiness.Clear()
    $script:windowServiceStates = @{ LocalCPA = 'Running'; CPAUsageKeeper = 'Running'; LocalCPAManagerPlus = 'Running' }
    $script:windowGuardExit = 0
    $script:windowRepairExit = 0
}

function Get-WindowBackupDir {
    param([string]$BackupRoot)
    $dirs = @(Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue | Sort-Object -Property Name)
    if ($dirs.Count -eq 0) { return $null }
    return $dirs[0].FullName
}

function Get-WindowJson {
    param([string]$BackupDir)
    return (Get-Content -LiteralPath (Join-Path $BackupDir 'window.json') -Raw | ConvertFrom-Json)
}

function Get-ReportCount {
    param([string]$Text, [string]$Label)
    foreach ($line in ($Text -split "`n")) {
        if ($line -match ('^' + [regex]::Escape($Label) + ': (-?\d+)$')) { return [int]$Matches[1] }
    }
    return -1
}

function Get-WindowCallList {
    return ($script:windowCalls -join ',')
}

#endregion

Describe 'repair-catalog-identity-window dry run' {
    BeforeEach {
        $script:windowRoot = New-FixtureRoot
        $script:windowFixture = New-CatalogFixture -Root $script:windowRoot
        $script:windowBackupRoot = Join-Path $script:windowRoot 'windows'
        Reset-WindowStubs
    }
    AfterEach {
        Remove-FixtureRoot -Root $script:windowRoot
    }

    It 'reports the plan and stops nothing' {
        $fx = $script:windowFixture
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:windowScript -ConfigPath $fx.ConfigPath -BackupRoot $script:windowBackupRoot)

        $output[-1] | Should Be 0
        $script:windowCalls.Count | Should Be 0
        (Test-Path -LiteralPath $script:windowBackupRoot) | Should Be $false
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before

        $text = Get-ReportText -Lines $script:windowReport
        $text | Should Match 'mode: dry-run'
        (Get-ReportCount -Text $text -Label 'records to patch') | Should Be 3
        (Get-ReportCount -Text $text -Label 'records unchanged') | Should Be 1
        (Get-ReportCount -Text $text -Label 'unresolved (no owner, left untouched)') | Should Be 1
        $text | Should Match 'service actions: stop LocalCPAManagerPlus, CPAUsageKeeper, LocalCPA'
        $text | Should Match 'start LocalCPA, CPAUsageKeeper, LocalCPAManagerPlus'
        $text | Should Match 'summary: mode=dry-run .*writes=0 stops=0'
    }

    It 'plans the same patch count as the repair tool itself' {
        $fx = $script:windowFixture

        $windowOutput = @(. $script:windowScript -ConfigPath $fx.ConfigPath -BackupRoot $script:windowBackupRoot)
        $windowOutput[-1] | Should Be 0
        $windowPatches = Get-ReportCount -Text (Get-ReportText -Lines $script:windowReport) -Label 'records to patch'

        $script:windowReport.Clear()
        $toolOutput = @(. $script:repairScript -ConfigPath $fx.ConfigPath -BackupRoot $fx.BackupRoot)
        $toolOutput[-1] | Should Be 0
        $toolPatches = Get-ReportCount -Text (Get-ReportText -Lines $script:windowReport) -Label 'records to patch'

        $windowPatches | Should Be 3
        $windowPatches | Should Be $toolPatches
    }
}

Describe 'repair-catalog-identity-window -Apply success' {
    BeforeEach {
        $script:windowRoot = New-FixtureRoot
        $script:windowFixture = New-CatalogFixture -Root $script:windowRoot
        $script:windowBackupRoot = Join-Path $script:windowRoot 'windows'
        Reset-WindowStubs
    }
    AfterEach {
        Remove-FixtureRoot -Root $script:windowRoot
    }

    It 'backs up, stops, repairs, starts, guards and records the window' {
        $fx = $script:windowFixture
        $configHash = (Get-FileHash -LiteralPath $fx.ConfigPath -Algorithm SHA256).Hash
        $authHash = (Get-FileHash -LiteralPath $fx.AuthFile -Algorithm SHA256).Hash

        $output = @(. $script:windowScript -ConfigPath $fx.ConfigPath -BackupRoot $script:windowBackupRoot -Apply)

        $output[-1] | Should Be 0
        (Get-WindowCallList) | Should Be ('stop:LocalCPAManagerPlus,stop:CPAUsageKeeper,stop:LocalCPA,drain,' +
            'repair,start:LocalCPA,start:CPAUsageKeeper,start:LocalCPAManagerPlus,readiness,guard')

        # the repair really changed the fixture state
        (Get-FixtureRecord -Fixture $fx -Id $fx.Ids.ProviderA).blocked | Should Be $false
        (Get-FixtureRecord -Fixture $fx -Id $fx.Ids.ProviderA).file_seal | Should Be $fx.ConfigSeal
        (Get-FixtureRecord -Fixture $fx -Id $fx.Ids.Credential).file_seal | Should Be $fx.AuthSeal

        # config.yaml and auths/*.json are reference copies, never written
        (Get-FileHash -LiteralPath $fx.ConfigPath -Algorithm SHA256).Hash | Should Be $configHash
        (Get-FileHash -LiteralPath $fx.AuthFile -Algorithm SHA256).Hash | Should Be $authHash

        $backupDir = Get-WindowBackupDir -BackupRoot $script:windowBackupRoot
        $backupDir | Should Not BeNullOrEmpty
        (Test-Path -LiteralPath (Join-Path $backupDir 'manifest.json')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backupDir 'config.yaml')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backupDir 'config.yaml.gate-floor-v1')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backupDir 'state\catalog.json')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backupDir 'state\seal.key')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backupDir 'auths\fixture-credential.json')) | Should Be $true

        $manifest = Get-Content -LiteralPath (Join-Path $backupDir 'manifest.json') -Raw | ConvertFrom-Json
        @($manifest.files).Count | Should Be 6
        foreach ($file in @($manifest.files)) {
            $file.Sha256 | Should Match '^[0-9a-f]{64}$'
            (Get-FileHash -LiteralPath (Join-Path $backupDir $file.File) -Algorithm SHA256).Hash.ToLowerInvariant() |
                Should Be $file.Sha256
        }

        $record = Get-WindowJson -BackupDir $backupDir
        $record.window | Should Be 'catalog-identity-repair-window'
        $record.rollback | Should Be $false
        $record.plan.to_patch | Should Be 3
        $record.plan.unchanged | Should Be 1
        $record.plan.unresolved | Should Be 1
        $record.repair.exit_code | Should Be 0
        $record.guard.exit_code | Should Be 0
        $record.services.before.LocalCPA | Should Be 'Running'
        $record.services.after.LocalCPAManagerPlus | Should Be 'Running'
        $record.failing_step | Should BeNullOrEmpty

        (Get-ReportText -Lines $script:windowReport) | Should Match 'window: ok .*rollback=false'
    }
}

Describe 'repair-catalog-identity-window rollback' {
    BeforeEach {
        $script:windowRoot = New-FixtureRoot
        $script:windowFixture = New-CatalogFixture -Root $script:windowRoot
        $script:windowBackupRoot = Join-Path $script:windowRoot 'windows'
        Reset-WindowStubs
    }
    AfterEach {
        Remove-FixtureRoot -Root $script:windowRoot
    }

    It 'restores the state when the guard fails' {
        $fx = $script:windowFixture
        $stateBefore = Get-TreeFingerprint -Root $fx.StateDir
        $script:windowGuardExit = 1

        $output = @(. $script:windowScript -ConfigPath $fx.ConfigPath -BackupRoot $script:windowBackupRoot -Apply)

        $output[-1] | Should Be 1
        # byte-identical state: the repair ran and was rolled back
        (Get-TreeFingerprint -Root $fx.StateDir) | Should Be $stateBefore
        (Get-FixtureRecord -Fixture $fx -Id $fx.Ids.ProviderA).blocked | Should Be $true

        # the stack was started again after the rollback
        (@($script:windowCalls | Where-Object { $_ -eq 'start:LocalCPA' })).Count | Should Be 2
        (@($script:windowCalls | Where-Object { $_ -eq 'start:LocalCPAManagerPlus' })).Count | Should Be 2

        $backupDir = Get-WindowBackupDir -BackupRoot $script:windowBackupRoot
        $record = Get-WindowJson -BackupDir $backupDir
        $record.rollback | Should Be $true
        $record.failing_step | Should Be 'guard'
        $record.repair.exit_code | Should Be 0
        $record.guard.exit_code | Should Be 1
        $record.restore | Should Be 'restored'
        $record.services_after_rollback | Should Be 'running'

        $text = Get-ReportText -Lines $script:windowReport
        $text | Should Match 'FAIL: window step=guard'
        $text | Should Match 'FAIL: rollback=true restore=restored services=running'
        $text | Should Match ([regex]::Escape($backupDir))
    }

    It 'restores the state when readiness fails after the start' {
        $fx = $script:windowFixture
        $stateBefore = Get-TreeFingerprint -Root $fx.StateDir
        $script:windowReadiness.Enqueue([pscustomobject]@{ Ready = $false; Failed = @('LocalCPA') })

        $output = @(. $script:windowScript -ConfigPath $fx.ConfigPath -BackupRoot $script:windowBackupRoot -Apply)

        $output[-1] | Should Be 1
        (Get-TreeFingerprint -Root $fx.StateDir) | Should Be $stateBefore
        (Get-FixtureRecord -Fixture $fx -Id $fx.Ids.ProviderA).blocked | Should Be $true
        (@($script:windowCalls | Where-Object { $_ -eq 'start:LocalCPA' })).Count | Should Be 2

        $backupDir = Get-WindowBackupDir -BackupRoot $script:windowBackupRoot
        $record = Get-WindowJson -BackupDir $backupDir
        $record.rollback | Should Be $true
        $record.failing_step | Should Be 'readiness'
        $record.restore | Should Be 'restored'
        $record.services_after_rollback | Should Be 'running'
        (Get-ReportText -Lines $script:windowReport) | Should Match 'FAIL: window step=readiness'
    }

    It 'restores the state when the repair tool fails' {
        $fx = $script:windowFixture
        $stateBefore = Get-TreeFingerprint -Root $fx.StateDir
        $script:windowRepairExit = 1

        $output = @(. $script:windowScript -ConfigPath $fx.ConfigPath -BackupRoot $script:windowBackupRoot -Apply)

        $output[-1] | Should Be 1
        (Get-TreeFingerprint -Root $fx.StateDir) | Should Be $stateBefore
        (@($script:windowCalls | Where-Object { $_ -eq 'start:LocalCPA' })).Count | Should Be 1
        (@($script:windowCalls | Where-Object { $_ -eq 'guard' })).Count | Should Be 0

        $backupDir = Get-WindowBackupDir -BackupRoot $script:windowBackupRoot
        $record = Get-WindowJson -BackupDir $backupDir
        $record.rollback | Should Be $true
        $record.failing_step | Should Be 'repair'
        $record.restore | Should Be 'restored'
        $record.services_after_rollback | Should Be 'running'
        (Get-ReportText -Lines $script:windowReport) | Should Match 'FAIL: window step=repair'
    }
}

Describe 'repair-catalog-identity-window preconditions' {
    AfterEach {
        Remove-FixtureRoot -Root $script:windowRoot
    }

    It 'takes no service action when there is nothing to patch' {
        $script:windowRoot = New-FixtureRoot
        $script:windowFixture = New-CatalogFixture -Root $script:windowRoot -Variant Healthy
        $script:windowBackupRoot = Join-Path $script:windowRoot 'windows'
        Reset-WindowStubs

        $output = @(. $script:windowScript -ConfigPath $script:windowFixture.ConfigPath -BackupRoot $script:windowBackupRoot -Apply)

        $output[-1] | Should Be 0
        # only the read-only guard run: no stop, no start, no drain, no readiness
        (@($script:windowCalls | Where-Object { $_ -ne 'guard' })).Count | Should Be 0
        (Test-Path -LiteralPath $script:windowBackupRoot) | Should Be $false
        (Get-ReportText -Lines $script:windowReport) | Should Match 'no-op: catalog identity already consistent'
    }

    It 'exits 2 before any service call when the gate anchor is missing' {
        $script:windowRoot = New-FixtureRoot
        $script:windowFixture = New-CatalogFixture -Root $script:windowRoot -OmitGateAnchor
        $script:windowBackupRoot = Join-Path $script:windowRoot 'windows'
        Reset-WindowStubs

        $output = @(. $script:windowScript -ConfigPath $script:windowFixture.ConfigPath -BackupRoot $script:windowBackupRoot -Apply)

        $output[-1] | Should Be 2
        $script:windowCalls.Count | Should Be 0
        (Test-Path -LiteralPath $script:windowBackupRoot) | Should Be $false
        (Get-ReportText -Lines $script:windowReport) | Should Match 'precondition failed: gate anchor missing'
    }

    It 'exits 2 before any service call when a service is not installed' {
        $script:windowRoot = New-FixtureRoot
        $script:windowFixture = New-CatalogFixture -Root $script:windowRoot
        $script:windowBackupRoot = Join-Path $script:windowRoot 'windows'
        Reset-WindowStubs
        $script:windowServiceStates = @{ LocalCPA = 'Running'; CPAUsageKeeper = 'Running' }

        $output = @(. $script:windowScript -ConfigPath $script:windowFixture.ConfigPath -BackupRoot $script:windowBackupRoot -Apply)

        $output[-1] | Should Be 2
        $script:windowCalls.Count | Should Be 0
        (Get-ReportText -Lines $script:windowReport) | Should Match 'precondition failed: Windows service not found: LocalCPAManagerPlus'
    }
}
