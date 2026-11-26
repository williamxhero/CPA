<#
.SYNOPSIS
    Pester 3.4 tests for the resource catalog identity helpers, the seal repair
    tool and the identity guard.

.DESCRIPTION
    Every test builds its own fixture under $env:TEMP: a config file with two
    providers, one auth JSON that owns a resource id which the config also
    mentions, a catalog.json with matching records, a random seal.key, the gate
    floor ledger inside the state directory and the gate anchor beside the
    config. Only fake keys are used, and no Windows service is ever started or
    stopped: the service probe is mocked.

    Run with: powershell -File ops\tests\run-tests.ps1
#>

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent (Split-Path -Parent $here)
$script:libPath = Join-Path $repoRoot 'ops\lib\CatalogIdentity.ps1'
$script:repairScript = Join-Path $repoRoot 'ops\catalog-seal-repair.ps1'
$script:guardScript = Join-Path $repoRoot 'ops\catalog-identity-guard.ps1'

. $script:libPath

#region fixture helpers

function New-FixtureSealKey {
    $key = New-Object byte[] 32
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try {
        $rng.GetBytes($key)
    }
    finally {
        $rng.Dispose()
    }
    return , $key
}

function New-FixtureRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$FileSeal,
        [Parameter(Mandatory = $true)][string]$Kind,
        [Parameter(Mandatory = $true)][string]$Family,
        [bool]$Blocked = $false,
        [bool]$Deleted = $false
    )

    return [ordered]@{
        file_seal       = $FileSeal
        target          = [ordered]@{
            resource_id        = $Id
            incarnation        = ([guid]::NewGuid()).ToString()
            identity_version   = 2
            credential_version = 1
            config_version     = 1
            membership_version = 1
        }
        credential_seal = ('a' * 64)
        config_seal     = ('b' * 64)
        membership_seal = ('c' * 64)
        deleted         = $Deleted
        blocked         = $Blocked
        kind            = $Kind
        family          = $Family
    }
}

function New-CatalogFixture {
    <#
    .SYNOPSIS
        Build a temporary catalog fixture.
    .PARAMETER Variant
        Drifted (default) stale seals and blocked records; Healthy correct seals;
        Blocked correct seals but blocked records; Deleted correct seals but a
        deleted in-use record.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [ValidateSet('Drifted', 'Healthy', 'Blocked', 'Deleted')][string]$Variant = 'Drifted',
        [switch]$OmitStateGateFloor,
        [switch]$OmitGateAnchor,
        [switch]$OmitSealKey
    )

    $ids = [pscustomobject]@{
        ProviderA  = 'a1000000-0000-4000-8000-00000000000a'
        ProviderB  = 'a1000000-0000-4000-8000-00000000000b'
        Credential = 'a1000000-0000-4000-8000-00000000000c'
        Orphan     = 'a1000000-0000-4000-8000-0000000000ff'
    }

    $authDir = Join-Path $Root 'auths'
    $stateDir = Join-Path $Root '.resource-catalog'
    foreach ($dir in @($Root, $authDir, $stateDir)) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }

    $configPath = Join-Path $Root 'config.yaml'
    $configText = @"
config-version: 1
resource-catalog:
    enabled: true
    state-dir: .resource-catalog
oauth:
    auth-dir: $authDir
providers:
    - name: fixture-alpha
      type: codex
      keys:
        - api-key: fake-alpha-key
          resource-id: $($ids.ProviderA)
    - name: fixture-beta
      type: openai-compatibility
      keys:
        - api-key: fake-beta-key
          resource-id: $($ids.ProviderB)
      quota-resource-bindings:
        - resource-id: $($ids.Credential)
"@
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($configPath, ($configText -replace "`r`n", "`n"), $utf8)

    $authFile = Join-Path $authDir 'fixture-credential.json'
    $authText = '{"type":"codex","api-key":"fake-credential-key","resource_id":"' + $ids.Credential + '"}'
    [System.IO.File]::WriteAllText($authFile, $authText, $utf8)

    $keyPath = Join-Path $stateDir 'seal.key'
    $key = New-FixtureSealKey
    if (-not $OmitSealKey) {
        [System.IO.File]::WriteAllBytes($keyPath, $key)
    }

    $gateFloorPath = Join-Path $stateDir 'gate-floor-v1'
    if (-not $OmitStateGateFloor) {
        [System.IO.File]::WriteAllText($gateFloorPath, "independent-gate-v1`n", $utf8)
    }

    $gateAnchorPath = $configPath + '.gate-floor-v1'
    if (-not $OmitGateAnchor) {
        $anchorText = '{"data":{"version":1,"instance_id":"99999999-8888-4777-8666-555555555555","instance_incarnation":"44444444-3333-4222-8111-000000000000","gateRevision":128},"seal":"' + ('d' * 64) + '"}'
        [System.IO.File]::WriteAllText($gateAnchorPath, $anchorText, $utf8)
    }

    $configSeal = Get-CatalogFileSeal -Key $key -Path $configPath
    $authSeal = Get-CatalogFileSeal -Key $key -Path $authFile
    $staleSeal = 'f' * 64

    $records = [ordered]@{}
    switch ($Variant) {
        'Drifted' {
            $records[$ids.ProviderA] = New-FixtureRecord -Id $ids.ProviderA -FileSeal $staleSeal -Kind 'provider' -Family 'codex' -Blocked $true -Deleted $false
            $records[$ids.ProviderB] = New-FixtureRecord -Id $ids.ProviderB -FileSeal $staleSeal -Kind 'provider' -Family 'openai-compatibility' -Blocked $true -Deleted $true
            $records[$ids.Credential] = New-FixtureRecord -Id $ids.Credential -FileSeal $staleSeal -Kind 'credential' -Family 'codex' -Blocked $true -Deleted $false
            $records[$ids.Orphan] = New-FixtureRecord -Id $ids.Orphan -FileSeal $staleSeal -Kind 'provider' -Family 'codex' -Blocked $true -Deleted $true
        }
        'Healthy' {
            $records[$ids.ProviderA] = New-FixtureRecord -Id $ids.ProviderA -FileSeal $configSeal -Kind 'provider' -Family 'codex'
            $records[$ids.ProviderB] = New-FixtureRecord -Id $ids.ProviderB -FileSeal $configSeal -Kind 'provider' -Family 'openai-compatibility'
            $records[$ids.Credential] = New-FixtureRecord -Id $ids.Credential -FileSeal $authSeal -Kind 'credential' -Family 'codex'
            $records[$ids.Orphan] = New-FixtureRecord -Id $ids.Orphan -FileSeal $staleSeal -Kind 'provider' -Family 'codex' -Blocked $true -Deleted $true
        }
        'Blocked' {
            $records[$ids.ProviderA] = New-FixtureRecord -Id $ids.ProviderA -FileSeal $configSeal -Kind 'provider' -Family 'codex' -Blocked $true
            $records[$ids.ProviderB] = New-FixtureRecord -Id $ids.ProviderB -FileSeal $configSeal -Kind 'provider' -Family 'openai-compatibility'
            $records[$ids.Credential] = New-FixtureRecord -Id $ids.Credential -FileSeal $authSeal -Kind 'credential' -Family 'codex' -Blocked $true
            $records[$ids.Orphan] = New-FixtureRecord -Id $ids.Orphan -FileSeal $staleSeal -Kind 'provider' -Family 'codex' -Blocked $true -Deleted $true
        }
        'Deleted' {
            $records[$ids.ProviderA] = New-FixtureRecord -Id $ids.ProviderA -FileSeal $configSeal -Kind 'provider' -Family 'codex'
            $records[$ids.ProviderB] = New-FixtureRecord -Id $ids.ProviderB -FileSeal $configSeal -Kind 'provider' -Family 'openai-compatibility' -Deleted $true
            $records[$ids.Credential] = New-FixtureRecord -Id $ids.Credential -FileSeal $authSeal -Kind 'credential' -Family 'codex'
            $records[$ids.Orphan] = New-FixtureRecord -Id $ids.Orphan -FileSeal $staleSeal -Kind 'provider' -Family 'codex' -Blocked $true -Deleted $true
        }
    }

    $sourceFiles = @($configPath, $authFile)
    $state = [ordered]@{
        gates                = [ordered]@{
            native_refreshes = @([ordered]@{ revision = 128; slots = @() })
        }
        gate_seal            = ('d' * 64)
        format               = 1
        instance_id          = '99999999-8888-4777-8666-555555555555'
        instance_incarnation = '44444444-3333-4222-8111-000000000000'
        revision             = 7
        records              = $records
        source_seal          = (Get-CatalogSourceSeal -Key $key -Files $sourceFiles)
    }

    $catalogPath = Join-Path $stateDir 'catalog.json'
    Write-CatalogState -Path $catalogPath -State $state

    return [pscustomobject]@{
        Root           = $Root
        Variant        = $Variant
        ConfigPath     = $configPath
        AuthDir        = $authDir
        AuthFile       = $authFile
        StateDir       = $stateDir
        CatalogPath    = $catalogPath
        SealKeyPath    = $keyPath
        GateFloorPath  = $gateFloorPath
        GateAnchorPath = $gateAnchorPath
        BackupRoot     = (Join-Path $Root '.catalog-backups')
        Key            = $key
        Ids            = $ids
        ConfigSeal     = $configSeal
        AuthSeal       = $authSeal
        StaleSeal      = $staleSeal
    }
}

function New-FixtureRoot {
    $root = Join-Path $env:TEMP ('cpa-catalog-tests\' + ([guid]::NewGuid()).ToString('n'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    return $root
}

function Remove-FixtureRoot {
    param([string]$Root)
    if ($Root -and (Test-Path -LiteralPath $Root)) {
        Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-TreeFingerprint {
    param([Parameter(Mandatory = $true)][string]$Root)

    if (-not (Test-Path -LiteralPath $Root)) { return '' }
    $parts = New-Object 'System.Collections.Generic.List[string]'
    $files = Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Sort-Object -Property FullName
    foreach ($file in $files) {
        $relative = $file.FullName.Substring($Root.Length)
        $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        [void]$parts.Add($relative + '=' + $hash)
    }
    return ($parts -join ';')
}

function Get-FixtureCatalogState {
    param([Parameter(Mandatory = $true)]$Fixture)
    return (Read-CatalogState -Path $Fixture.CatalogPath)
}

function Get-FixtureRecord {
    param(
        [Parameter(Mandatory = $true)]$Fixture,
        [Parameter(Mandatory = $true)][string]$Id
    )
    $state = Get-FixtureCatalogState -Fixture $Fixture
    return $state.records.$Id
}

function Get-ReportText {
    param($Lines)
    return (@($Lines) -join "`n")
}

#endregion

Describe 'CatalogIdentity helpers' {
    BeforeEach {
        $script:helperRoot = New-FixtureRoot
    }
    AfterEach {
        Remove-FixtureRoot -Root $script:helperRoot
    }

    It 'derives volume:index:creation physical identity and changes when the file is replaced' {
        $path = Join-Path $script:helperRoot 'sample.bin'
        [System.IO.File]::WriteAllText($path, 'first')

        $identity = Get-CatalogFileIdentity -Path $path
        $identity | Should Match '^\d+:\d+:\d+:\d+:\d+$'
        (Get-CatalogFileIdentity -Path $path) | Should Be $identity

        Remove-Item -LiteralPath $path -Force
        [System.IO.File]::WriteAllText($path, 'second')
        (Get-CatalogFileIdentity -Path $path) | Should Not Be $identity
    }

    It 'hashes with HMAC-SHA256 (RFC 4231 test case 2)' {
        $key = New-Object byte[] 20
        for ($i = 0; $i -lt $key.Length; $i++) { $key[$i] = 0x0b }
        $mac = Get-CatalogHmacHex -Key $key -Bytes ([System.Text.Encoding]::ASCII.GetBytes('Hi There'))
        $mac | Should Be 'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7'
    }

    It 'escapes JSON strings for the source seal input' {
        (ConvertTo-CatalogJsonString -Value 'C:\a"b') | Should Be '"C:\\a\"b"'
    }

    It 'computes source_seal independent of file order' {
        $key = New-FixtureSealKey
        $one = Join-Path $script:helperRoot 'one.txt'
        $two = Join-Path $script:helperRoot 'two.txt'
        [System.IO.File]::WriteAllText($one, 'one')
        [System.IO.File]::WriteAllText($two, 'two')

        $forward = Get-CatalogSourceSeal -Key $key -Files @($one, $two)
        $reverse = Get-CatalogSourceSeal -Key $key -Files @($two, $one)
        $forward | Should Match '^[0-9a-f]{64}$'
        $reverse | Should Be $forward
    }

    It 'writes catalog state as UTF-8 without BOM and leaves no temp file behind' {
        $fixture = New-CatalogFixture -Root (New-FixtureRoot)
        try {
            $state = Get-FixtureCatalogState -Fixture $fixture
            $state.records.($fixture.Ids.ProviderA).kind | Should Be 'provider'

            $bytes = [System.IO.File]::ReadAllBytes($fixture.CatalogPath)
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should Be $false

            $leftovers = @(Get-ChildItem -LiteralPath $fixture.StateDir -Force -Filter '.catalog.json.tmp-*')
            $leftovers.Count | Should Be 0
        }
        finally {
            Remove-FixtureRoot -Root $fixture.Root
        }
    }
}

Describe 'catalog-seal-repair' {
    BeforeEach {
        $script:repairFixture = New-CatalogFixture -Root (New-FixtureRoot)
        $script:repairReport = New-Object 'System.Collections.Generic.List[string]'
        Mock Write-CatalogReport { param($Message) [void]$script:repairReport.Add([string]$Message) }
        Mock Test-CatalogServiceRunning { return $false }
    }
    AfterEach {
        Remove-FixtureRoot -Root $script:repairFixture.Root
    }

    It 'reports the plan and writes nothing without -Apply' {
        $before = Get-TreeFingerprint -Root $script:repairFixture.Root
        $output = @(. $script:repairScript -ConfigPath $script:repairFixture.ConfigPath)
        $code = $output[-1]

        $code | Should Be 0
        $text = Get-ReportText -Lines $script:repairReport
        $text | Should Match 'records total: 4'
        $text | Should Match 'records to patch: 3'
        $text | Should Match 'records unchanged: 1'
        $text | Should Match 'unresolved \(no owner, left untouched\): 1'
        $text | Should Match ([regex]::Escape('a1000000-0000-4000-8000-0000000000ff'))
        $text | Should Match ([regex]::Escape('provider codex -> ' + $script:repairFixture.ConfigPath))
        (Get-TreeFingerprint -Root $script:repairFixture.Root) | Should Be $before
    }

    It 'repairs drifted and blocked records and is idempotent' {
        $fx = $script:repairFixture
        $before = Get-FixtureCatalogState -Fixture $fx
        $targetBefore = $before.records.($fx.Ids.ProviderA).target | ConvertTo-Json -Depth 10 -Compress
        $protectedBefore = @{
            Key      = (Get-FileHash -LiteralPath $fx.SealKeyPath).Hash
            Floor    = (Get-FileHash -LiteralPath $fx.GateFloorPath).Hash
            Anchor   = (Get-FileHash -LiteralPath $fx.GateAnchorPath).Hash
            Revision = $before.revision
            Instance = $before.instance_id
            GateSeal = $before.gate_seal
            Gates    = $before.gates | ConvertTo-Json -Depth 10 -Compress
        }

        $firstOutput = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $firstOutput[-1] | Should Be 0

        $after = Get-FixtureCatalogState -Fixture $fx
        $after.records.($fx.Ids.ProviderA).file_seal | Should Be $fx.ConfigSeal
        $after.records.($fx.Ids.ProviderA).blocked | Should Be $false
        $after.records.($fx.Ids.ProviderB).file_seal | Should Be $fx.ConfigSeal
        $after.records.($fx.Ids.ProviderB).blocked | Should Be $false
        ($after.records.($fx.Ids.ProviderA).target | ConvertTo-Json -Depth 10 -Compress) | Should Be $targetBefore
        $after.revision | Should Be $protectedBefore.Revision
        $after.instance_id | Should Be $protectedBefore.Instance
        $after.gate_seal | Should Be $protectedBefore.GateSeal
        ($after.gates | ConvertTo-Json -Depth 10 -Compress) | Should Be $protectedBefore.Gates
        (Get-FileHash -LiteralPath $fx.SealKeyPath).Hash | Should Be $protectedBefore.Key
        (Get-FileHash -LiteralPath $fx.GateFloorPath).Hash | Should Be $protectedBefore.Floor
        (Get-FileHash -LiteralPath $fx.GateAnchorPath).Hash | Should Be $protectedBefore.Anchor

        $sourceFiles = @(Get-CatalogSourceFiles -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $after.source_seal | Should Be (Get-CatalogSourceSeal -Key $fx.Key -Files $sourceFiles)

        $backups = @(Get-ChildItem -LiteralPath $fx.BackupRoot -Directory)
        $backups.Count | Should Be 1
        (Test-Path -LiteralPath (Join-Path $backups[0].FullName 'catalog.json')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backups[0].FullName 'seal.key')) | Should Be $true
        (Test-Path -LiteralPath (Join-Path $backups[0].FullName 'config.yaml.gate-floor-v1')) | Should Be $true

        # second run must report zero patches and must not write
        $script:repairReport.Clear() | Out-Null
        $catalogBefore = (Get-FileHash -LiteralPath $fx.CatalogPath).Hash
        $secondOutput = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $secondOutput[-1] | Should Be 0
        (Get-ReportText -Lines $script:repairReport) | Should Match 'patched=0'
        (Get-FileHash -LiteralPath $fx.CatalogPath).Hash | Should Be $catalogBefore
        @(Get-ChildItem -LiteralPath $fx.BackupRoot -Directory).Count | Should Be 1
    }

    It 'clears deleted=true on a record whose source file still exists' {
        $fx = $script:repairFixture
        (Get-FixtureRecord -Fixture $fx -Id $fx.Ids.ProviderB).deleted | Should Be $true

        $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $output[-1] | Should Be 0

        $record = Get-FixtureRecord -Fixture $fx -Id $fx.Ids.ProviderB
        $record.deleted | Should Be $false
        $record.blocked | Should Be $false
        $record.file_seal | Should Be $fx.ConfigSeal
    }

    It 'treats the auth JSON as the owner when the config also names the id' {
        $fx = $script:repairFixture
        $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $output[-1] | Should Be 0

        $record = Get-FixtureRecord -Fixture $fx -Id $fx.Ids.Credential
        $record.file_seal | Should Be $fx.AuthSeal
        ($record.file_seal -eq $fx.ConfigSeal) | Should Be $false
        (Get-ReportText -Lines $script:repairReport) | Should Match ([regex]::Escape('credential codex -> ' + $fx.AuthFile))
    }

    It 'leaves records without an owner untouched' {
        $fx = $script:repairFixture
        $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $output[-1] | Should Be 0

        $record = Get-FixtureRecord -Fixture $fx -Id $fx.Ids.Orphan
        $record.file_seal | Should Be $fx.StaleSeal
        $record.blocked | Should Be $true
        $record.deleted | Should Be $true
    }

    It 'refuses to run while the catalog service is running' {
        $fx = $script:repairFixture
        Mock Test-CatalogServiceRunning { return $true }
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $output[-1] | Should Be 2

        (Get-ReportText -Lines $script:repairReport) | Should Match 'is Running'
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before
        (Test-Path -LiteralPath $fx.BackupRoot) | Should Be $false
    }

    It 'fails the precondition when the gate floor ledger inside the state directory is missing' {
        $root = New-FixtureRoot
        try {
            $fx = New-CatalogFixture -Root $root -OmitStateGateFloor
            $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
            $output[-1] | Should Be 2
            (Get-ReportText -Lines $script:repairReport) | Should Match 'gate-floor-v1'
        }
        finally {
            Remove-FixtureRoot -Root $root
        }
    }

    It 'repairs the deleted-in-use variant and leaves the catalog healthy' {
        $root = New-FixtureRoot
        try {
            $fx = New-CatalogFixture -Root $root -Variant Deleted
            $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
            $output[-1] | Should Be 0
            (Get-FixtureRecord -Fixture $fx -Id $fx.Ids.ProviderB).deleted | Should Be $false
        }
        finally {
            Remove-FixtureRoot -Root $root
        }
    }
}

Describe 'catalog-identity-guard' {
    BeforeEach {
        $script:guardRoot = New-FixtureRoot
        $script:guardReport = New-Object 'System.Collections.Generic.List[string]'
        Mock Write-CatalogReport { param($Message) [void]$script:guardReport.Add([string]$Message) }
    }
    AfterEach {
        Remove-FixtureRoot -Root $script:guardRoot
    }

    It 'reports healthy and writes nothing' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 0

        $text = Get-ReportText -Lines $script:guardReport
        $text | Should Match 'catalog identity healthy'
        $text | Should Match 'drift=0'
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before
    }

    It 'reports drift and exits 1 without writing' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Drifted
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 1

        $text = Get-ReportText -Lines $script:guardReport
        $text | Should Match ([regex]::Escape('drift: ' + $fx.ConfigPath))
        $text | Should Match 'recorded=ffffffffffff'
        $text | Should Match 'records=2'
        $text | Should Match 'blocked in-use records: 3'
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before
    }

    It 'reports blocked in-use records with correct seals and exits 1' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Blocked
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 1

        $text = Get-ReportText -Lines $script:guardReport
        $text | Should Match 'drift=0'
        $text | Should Match 'blocked_in_use=2'
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before
    }

    It 'reports a deleted in-use record and exits 1' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Deleted
        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 1
        (Get-ReportText -Lines $script:guardReport) | Should Match 'deleted in-use records: 1'
    }

    It 'fails with exit code 2 when the gate floor ledger inside the state directory is missing' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy -OmitStateGateFloor
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 2

        $text = Get-ReportText -Lines $script:guardReport
        $text | Should Match 'gate floor ledger missing'
        $text | Should Match 'gate-floor-v1'
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before
    }

    It 'fails with exit code 2 when the gate anchor beside the config is missing' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy -OmitGateAnchor
        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 2
        (Get-ReportText -Lines $script:guardReport) | Should Match 'gate anchor missing'
    }

    It 'fails with exit code 2 when seal.key is missing' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy -OmitSealKey
        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 2
        (Get-ReportText -Lines $script:guardReport) | Should Match 'seal key missing'
    }

    It 'fails with exit code 2 when the config file is missing' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy
        Remove-Item -LiteralPath $fx.ConfigPath -Force
        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 2
        (Get-ReportText -Lines $script:guardReport) | Should Match 'config file not found'
    }
}
