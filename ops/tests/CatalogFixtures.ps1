<#
.SYNOPSIS
    Shared fixtures for the resource catalog identity and guard hook tests.

.DESCRIPTION
    Dot-source this file after ops\lib\CatalogIdentity.ps1. Every fixture lives
    under $env:TEMP, uses a random fake seal key, and never starts or stops the
    catalog service. The caller removes it with Remove-FixtureRoot.
#>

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
        deleted in-use record; Ambiguous one id that the config mentions twice
        and a second auth JSON also mentions, so no source file owns it uniquely.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [ValidateSet('Drifted', 'Healthy', 'Blocked', 'Deleted', 'Ambiguous')][string]$Variant = 'Drifted',
        [switch]$OmitStateGateFloor,
        [switch]$OmitGateAnchor,
        [switch]$OmitSealKey
    )

    $ids = [pscustomobject]@{
        ProviderA      = 'a1000000-0000-4000-8000-00000000000a'
        ProviderB      = 'a1000000-0000-4000-8000-00000000000b'
        Credential     = 'a1000000-0000-4000-8000-00000000000c'
        Ambiguous      = 'a1000000-0000-4000-8000-0000000000d1'
        AmbiguousOwner = 'a1000000-0000-4000-8000-0000000000d2'
        Orphan         = 'a1000000-0000-4000-8000-0000000000ff'
    }

    $authDir = Join-Path $Root 'auths'
    $stateDir = Join-Path $Root '.resource-catalog'
    foreach ($dir in @($Root, $authDir, $stateDir)) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }

    $configPath = Join-Path $Root 'config.yaml'
    $extraProviders = ''
    if ($Variant -eq 'Ambiguous') {
        $extraProviders = @"
    - name: fixture-gamma
      type: codex
      keys:
        - api-key: fake-gamma-key
          resource-id: $($ids.AmbiguousOwner)
      quota-resource-bindings:
        - resource-id: $($ids.Ambiguous)
        - resource-id: $($ids.Ambiguous)
"@
    }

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
$extraProviders
"@
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($configPath, ($configText -replace "`r`n", "`n"), $utf8)

    $authFile = Join-Path $authDir 'fixture-credential.json'
    $authText = '{"type":"codex","api-key":"fake-credential-key","resource_id":"' + $ids.Credential + '"}'
    [System.IO.File]::WriteAllText($authFile, $authText, $utf8)

    # The ambiguous variant mentions one id twice in the config and once more in
    # a second auth JSON whose root resource_id is a different id, so the id is
    # in use (two source files) but no source file owns it uniquely.
    $ambiguousAuthFile = $null
    if ($Variant -eq 'Ambiguous') {
        $ambiguousAuthFile = Join-Path $authDir 'fixture-ambiguous.json'
        $ambiguousAuthText = '{"type":"codex","api-key":"fake-ambiguous-key","resource_id":"' + $ids.AmbiguousOwner + '","quota_resources":[{"resource_id":"' + $ids.Ambiguous + '"}]}'
        [System.IO.File]::WriteAllText($ambiguousAuthFile, $ambiguousAuthText, $utf8)
    }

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
        'Ambiguous' {
            $records[$ids.ProviderA] = New-FixtureRecord -Id $ids.ProviderA -FileSeal $configSeal -Kind 'provider' -Family 'codex'
            $records[$ids.ProviderB] = New-FixtureRecord -Id $ids.ProviderB -FileSeal $configSeal -Kind 'provider' -Family 'openai-compatibility'
            $records[$ids.Credential] = New-FixtureRecord -Id $ids.Credential -FileSeal $authSeal -Kind 'credential' -Family 'codex'
            # Sealed with the stale seal on purpose: the guard must never compare
            # a seal for a record it cannot assign to one file.
            $records[$ids.Ambiguous] = New-FixtureRecord -Id $ids.Ambiguous -FileSeal $staleSeal -Kind 'provider' -Family 'codex'
            $records[$ids.Orphan] = New-FixtureRecord -Id $ids.Orphan -FileSeal $staleSeal -Kind 'provider' -Family 'codex' -Blocked $true -Deleted $true
        }
    }

    $sourceFiles = @($configPath, $authFile)
    if ($ambiguousAuthFile) { $sourceFiles = @($configPath, $authFile, $ambiguousAuthFile) }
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
        Root              = $Root
        Variant           = $Variant
        ConfigPath        = $configPath
        AuthDir           = $authDir
        AuthFile          = $authFile
        AmbiguousAuthFile = $ambiguousAuthFile
        StateDir          = $stateDir
        CatalogPath       = $catalogPath
        SealKeyPath       = $keyPath
        GateFloorPath     = $gateFloorPath
        GateAnchorPath    = $gateAnchorPath
        BackupRoot        = (Join-Path $Root '.catalog-backups')
        Key               = $key
        Ids               = $ids
        ConfigSeal        = $configSeal
        AuthSeal          = $authSeal
        StaleSeal         = $staleSeal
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
