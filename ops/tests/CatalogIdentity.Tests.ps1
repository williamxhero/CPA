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

# Known-answer vectors use this fixed key: the 32 bytes 0x00..0x1f.
$script:knownAnswerKey = [byte[]](0..31)

# The source_seal known answer needs fixed file paths, because the absolute path
# of every source file is part of the seal input. This literal directory is the
# one the vector below was computed for; the test is skipped when it cannot be
# created, because the literal value then cannot apply.
$script:knownAnswerDir = 'C:\Windows\Temp\cpa-catalog-known-answer'
$script:knownAnswerAvailable = $false
try {
    New-Item -ItemType Directory -Path $script:knownAnswerDir -Force -ErrorAction Stop | Out-Null
    $script:knownAnswerAvailable = $true
}
catch {
    $script:knownAnswerAvailable = $false
}

. $script:libPath
. (Join-Path $PSScriptRoot 'CatalogFixtures.ps1')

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

    It 'writes catalog state as UTF-8 without BOM and leaves no scratch file behind' {
        $fixture = New-CatalogFixture -Root (New-FixtureRoot)
        try {
            $state = Get-FixtureCatalogState -Fixture $fixture
            $state.records.($fixture.Ids.ProviderA).kind | Should Be 'provider'

            $bytes = [System.IO.File]::ReadAllBytes($fixture.CatalogPath)
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should Be $false

            # A second write must leave the state directory holding exactly the
            # expected entries: the catalog state, the seal key and the gate
            # floor ledger, and nothing else.
            Write-CatalogState -Path $fixture.CatalogPath -State $state
            $entries = @(Get-ChildItem -LiteralPath $fixture.StateDir -Force | ForEach-Object { $_.Name } | Sort-Object)
            ($entries -join ',') | Should Be 'catalog.json,gate-floor-v1,seal.key'

            $rewritten = [System.IO.File]::ReadAllBytes($fixture.CatalogPath)
            ($rewritten[0] -eq 0xEF -and $rewritten[1] -eq 0xBB -and $rewritten[2] -eq 0xBF) | Should Be $false
        }
        finally {
            Remove-FixtureRoot -Root $fixture.Root
        }
    }
}

Describe 'catalog identity known-answer vectors' {
    It 'computes file_seal from an independent literal HMAC-SHA256 vector' {
        # Independent known-answer vector. Expected value computed once outside
        # this repository with raw .NET HMACSHA256 (no helper of this module):
        #   key      = bytes 0x00..0x1f
        #   identity = 1234567890:111:222:333:444
        #   seal     = hex(HMAC_SHA256(key, ascii(identity)))
        Mock Get-CatalogFileIdentity { return '1234567890:111:222:333:444' }

        $seal = Get-CatalogFileSeal -Key $script:knownAnswerKey -Path 'not-read-because-the-identity-is-stubbed'
        $seal | Should Be 'eeaea3ad312d28351993c9cdf4aedec6990edb36c8ffb8ddbe587de26448cd7c'
    }

    It 'computes source_seal from an independent literal vector over two fixed files' -Skip:(-not $script:knownAnswerAvailable) {
        # Independent known-answer vector over the two literal source files
        # C:\Windows\Temp\cpa-catalog-known-answer\a.txt (content 'alpha',
        # identity 1:2:3:4:5) and b.txt (content 'beta', identity 6:7:8:9:10),
        # with the same key as the vector above. Computed once outside this
        # repository from the documented algorithm with raw .NET HMACSHA256 and
        # hand-built JSON, never with the helpers under test:
        #   fileSeal    = hex(HMAC(key, ascii(identity)))
        #   contentSeal = hex(HMAC(key, fileBytes))
        #   leaf        = hex(HMAC(key, utf8('["<fileSeal>","<contentSeal>"]')))
        #   source_seal = hex(HMAC(key, utf8(json({path: leaf}) ordinalsorted)))
        Mock Get-CatalogFileIdentity {
            param($Path)
            if ($Path -like '*a.txt') { return '1:2:3:4:5' }
            return '6:7:8:9:10'
        }

        $ascii = New-Object System.Text.ASCIIEncoding
        $fileA = Join-Path $script:knownAnswerDir 'a.txt'
        $fileB = Join-Path $script:knownAnswerDir 'b.txt'
        try {
            [System.IO.File]::WriteAllBytes($fileA, $ascii.GetBytes('alpha'))
            [System.IO.File]::WriteAllBytes($fileB, $ascii.GetBytes('beta'))

            $seal = Get-CatalogSourceSeal -Key $script:knownAnswerKey -Files @($fileA, $fileB)
            $seal | Should Be '1b8ac767dba63d4d558db3c1ac1fec4aabb3855ca193612c86df6cd54eaaed0e'
        }
        finally {
            if (Test-Path -LiteralPath $script:knownAnswerDir) {
                Remove-Item -LiteralPath $script:knownAnswerDir -Recurse -Force -ErrorAction SilentlyContinue
            }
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

    It 'returns 2 and reports a load failure when seal.key is empty' {
        $fx = $script:repairFixture
        [System.IO.File]::WriteAllBytes($fx.SealKeyPath, (New-Object byte[] 0))
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $output[-1] | Should Be 2

        $text = Get-ReportText -Lines $script:repairReport
        $text | Should Match 'precondition failed: catalog seal key: file is empty'
        $text | Should Not Match 'self-check failed'
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before
        (Test-Path -LiteralPath $fx.BackupRoot) | Should Be $false
    }

    It 'returns 2 and reports a load failure when catalog.json is truncated' {
        $fx = $script:repairFixture
        [System.IO.File]::WriteAllText($fx.CatalogPath, '{"records":')

        $output = @(. $script:repairScript -ConfigPath $fx.ConfigPath -Apply)
        $output[-1] | Should Be 2
        (Get-ReportText -Lines $script:repairReport) | Should Match 'precondition failed: catalog state: not valid JSON'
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
        $text = Get-ReportText -Lines $script:guardReport
        $text | Should Match 'deleted in-use records: 1'
        $text | Should Match 'not ready in-use records: 1'
    }

    It 'counts an ambiguous in-use record, prints it and exits 1' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Ambiguous
        $before = Get-TreeFingerprint -Root $fx.Root

        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 1

        $text = Get-ReportText -Lines $script:guardReport
        $text | Should Match 'catalog identity not ready'
        $text | Should Match 'ambiguous in-use records: 1'
        $text | Should Match ([regex]::Escape('ambiguous: ' + $fx.Ids.Ambiguous))
        $text | Should Match ([regex]::Escape($fx.ConfigPath))
        $text | Should Match ([regex]::Escape($fx.AmbiguousAuthFile))
        $text | Should Match 'not ready in-use records: 1'
        $text | Should Match 'not_ready=1'

        # The stale-sealed, blocked and deleted record whose id no source file
        # mentions must not leak into any counter. Nor may the ambiguous record
        # be reported as drift: the guard has no seal to compare it against.
        $text | Should Not Match 'blocked in-use records:'
        $text | Should Not Match 'deleted in-use records:'
        $text | Should Not Match 'drift: '
        (Get-TreeFingerprint -Root $fx.Root) | Should Be $before
    }

    It 'ignores a record whose id appears in no source file and stays healthy' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy

        # The fixture's Orphan record is blocked, deleted and stale sealed, but no
        # source file mentions its id, so it is not in use and must be ignored.
        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 0

        $text = Get-ReportText -Lines $script:guardReport
        $text | Should Match 'catalog identity healthy'
        $text | Should Match 'in_use=3'
        $text | Should Match 'not_ready=0'
        $text | Should Not Match 'ambiguous in-use records:'
        $text | Should Not Match ([regex]::Escape($fx.Ids.Orphan))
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

    It 'fails with exit code 2 when seal.key is empty' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy
        [System.IO.File]::WriteAllBytes($fx.SealKeyPath, (New-Object byte[] 0))

        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 2
        (Get-ReportText -Lines $script:guardReport) | Should Match 'precondition failed: catalog seal key: file is empty'
    }

    It 'fails with exit code 2 when catalog.json is truncated' {
        $fx = New-CatalogFixture -Root $script:guardRoot -Variant Healthy
        [System.IO.File]::WriteAllText($fx.CatalogPath, '{"records":')

        $output = @(. $script:guardScript -ConfigPath $fx.ConfigPath -AuthDir $fx.AuthDir)
        $output[-1] | Should Be 2
        (Get-ReportText -Lines $script:guardReport) | Should Match 'precondition failed: catalog state: not valid JSON'
    }
}
