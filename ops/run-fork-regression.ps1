<#
.SYNOPSIS
    Run the CPA fork regression gate across child repositories.

.DESCRIPTION
    Executes the merge-after gate in stages:

      l1    static requirement traceability (ops/check-fork-requirements.ps1)
      l2    full per-repo test suites (Go/web/lint/typecheck/build + special nodes)
      blast protected-file intersection against an upstream...HEAD diff
      all   l1, blast, then l2

    Writes runtime/regression/<UTC>/summary.{json,md}. Failures exit non-zero.
    Known local-only failures may be listed in ops/regression-baseline.json with
    issue + reason. SKIP jobs are recorded explicitly and never counted as PASS.
    -SelfTest covers blast mapping and L2 fail→requirement-ID mapping with fixtures.

.PARAMETER Stage
    l1 | l2 | blast | all

.PARAMETER Repos
    all or a CSV / array of CPA-* names or absolute paths.

.PARAMETER UpstreamRef
    Diff base for blast (default: upstream/main when present, else origin/main).

.PARAMETER HubPath
    Hub checkout that owns ops/ and child CPA-* directories.

.PARAMETER OutDir
    Optional summary directory. Default: <HubPath>/runtime/regression/<UTC>.

.PARAMETER SelfTest
    Fixture expectations for the runner itself.

.PARAMETER Json
    Emit the summary JSON to stdout in addition to writing files.

.EXAMPLE
    powershell -File ops\run-fork-regression.ps1 -Stage l1 -Repos all
    powershell -File ops\run-fork-regression.ps1 -SelfTest
#>
[CmdletBinding()]
param(
    [ValidateSet('l1', 'l2', 'blast', 'all')]
    [string]$Stage = 'l1',
    [string[]]$Repos = @('all'),
    [string]$UpstreamRef = '',
    [string]$HubPath = '',
    [string]$OutDir = '',
    [switch]$SelfTest,
    [switch]$Json,
    [string]$CoreSource = ''
)

$ErrorActionPreference = 'Stop'
$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)

if (-not $HubPath) {
    $HubPath = Split-Path -Parent $PSScriptRoot
}
$HubPath = [IO.Path]::GetFullPath($HubPath)
$script:Checker = Join-Path $PSScriptRoot 'check-fork-requirements.ps1'
if (-not (Test-Path -LiteralPath $script:Checker -PathType Leaf)) {
    throw "missing L1 checker: $script:Checker"
}
$script:L2Lib = Join-Path $PSScriptRoot 'lib\ForkRegressionL2.ps1'
if (-not (Test-Path -LiteralPath $script:L2Lib -PathType Leaf)) {
    throw "missing L2 adapter library: $script:L2Lib"
}
. $script:L2Lib

function New-UtcStamp {
    return (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
}

function Resolve-RepoPaths {
    param([string[]]$Entries, [string]$Hub, [switch]$IncludeHub)
    $resolved = New-Object System.Collections.ArrayList
    foreach ($rawEntry in $Entries) {
        if ([string]::IsNullOrWhiteSpace($rawEntry)) { continue }
        foreach ($entry in @($rawEntry -split ',')) {
            $entry = $entry.Trim()
            if ([string]::IsNullOrWhiteSpace($entry)) { continue }
            if ($entry -eq 'all') {
                $dirs = @(Get-ChildItem -LiteralPath $Hub -Directory -Filter 'CPA-*' -Force -ErrorAction SilentlyContinue | Sort-Object Name)
                foreach ($d in $dirs) { [void]$resolved.Add($d.FullName) }
                if ($IncludeHub) { [void]$resolved.Add($Hub) }
                continue
            }
            if ($entry -match '[\\/]' -or [IO.Path]::IsPathRooted($entry)) {
                [void]$resolved.Add([IO.Path]::GetFullPath($entry))
                continue
            }
            [void]$resolved.Add([IO.Path]::GetFullPath((Join-Path $Hub $entry)))
        }
    }
    $seen = @{}
    $unique = New-Object System.Collections.ArrayList
    foreach ($path in $resolved) {
        $key = $path.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$unique.Add($path)
    }
    return ,@($unique)
}

function Get-RepoName([string]$Path) {
    return [IO.Path]::GetFileName($Path.TrimEnd('\', '/'))
}

function Read-RegistryFiles {
    param([string]$Repo)
    $registryPath = Join-Path $Repo 'docs\fork\requirements.json'
    if (-not (Test-Path -LiteralPath $registryPath -PathType Leaf)) {
        return @()
    }
    $json = [IO.File]::ReadAllText($registryPath) | ConvertFrom-Json
    $rows = New-Object System.Collections.ArrayList
    foreach ($req in @($json.requirements)) {
        if ($null -eq $req) { continue }
        if ($req.PSObject.Properties['retired'] -and $req.retired) { continue }
        $files = @()
        if ($req.PSObject.Properties['files']) { $files = @($req.files) }
        [void]$rows.Add([pscustomobject]@{
                id    = [string]$req.id
                title = [string]$req.title
                files = $files
            })
    }
    return ,@($rows)
}

function Invoke-L1Stage {
    param([string[]]$RepoPaths, [string]$Hub)
    # powershell.exe -File cannot bind repeated -RepoPath; pass one CSV token.
    $repoCsv = ($RepoPaths | ForEach-Object { $_.TrimEnd('\', '/') }) -join ','
    $args = @('-NoProfile', '-File', $script:Checker, '-HubPath', $Hub, '-Json', '-RepoPath', $repoCsv)
    $raw = & powershell.exe @args 2>&1
    $exit = $LASTEXITCODE
    $text = ($raw | Out-String).Trim()
    $parsed = $null
    try { $parsed = $text | ConvertFrom-Json } catch { $parsed = $null }
    return [pscustomobject]@{
        stage      = 'l1'
        exitCode   = $exit
        ok         = ($exit -eq 0)
        raw        = $text
        summary    = $parsed
        startedUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
}

function Resolve-UpstreamRef {
    param([string]$Repo, [string]$Preferred)
    if ($Preferred) { return $Preferred }
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    foreach ($candidate in @('upstream/main', 'origin/main')) {
        & git -C $Repo rev-parse --verify $candidate 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $ErrorActionPreference = $oldEap
            return $candidate
        }
    }
    $ErrorActionPreference = $oldEap
    return ''
}

function Invoke-BlastStage {
    param([string[]]$RepoPaths, [string]$PreferredUpstream)
    $repos = New-Object System.Collections.ArrayList
    $impacted = New-Object System.Collections.ArrayList
    foreach ($repo in $RepoPaths) {
        $name = Get-RepoName $repo
        if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) {
            [void]$repos.Add([pscustomobject]@{ repository = $name; ok = $false; reason = 'not a git repository'; impacted = @() })
            continue
        }
        $upstream = Resolve-UpstreamRef -Repo $repo -Preferred $PreferredUpstream
        if (-not $upstream) {
            [void]$repos.Add([pscustomobject]@{ repository = $name; ok = $false; reason = 'upstream ref not found'; impacted = @() })
            continue
        }
        $changed = @(& git -C $repo diff --name-only "$upstream...HEAD" 2>$null)
        if ($LASTEXITCODE -ne 0) {
            [void]$repos.Add([pscustomobject]@{ repository = $name; ok = $false; reason = "git diff failed against $upstream"; impacted = @() })
            continue
        }
        $changedSet = @{}
        foreach ($path in $changed) {
            if ($path) { $changedSet[$path.Replace('\', '/')] = $true }
        }
        $hit = New-Object System.Collections.ArrayList
        # Read-RegistryFiles returns ,$array — do not wrap with @() or id/title nest.
        $reqs = Read-RegistryFiles -Repo $repo
        if ($null -eq $reqs) { $reqs = @() }
        elseif ($reqs -isnot [System.Array]) { $reqs = @($reqs) }
        foreach ($req in $reqs) {
            foreach ($file in @($req.files)) {
                $norm = ([string]$file).Replace('\', '/')
                if ($norm -like 'hub:*') { continue }
                if ($changedSet.ContainsKey($norm)) {
                    [void]$hit.Add([pscustomobject]@{ id = [string]$req.id; title = [string]$req.title; file = $norm })
                    [void]$impacted.Add([pscustomobject]@{ repository = $name; id = [string]$req.id; title = [string]$req.title; file = $norm })
                }
            }
        }
        [void]$repos.Add([pscustomobject]@{
                repository = $name
                ok         = $true
                upstream   = $upstream
                changed    = @($changed)
                impacted   = @($hit)
            })
    }
    return [pscustomobject]@{
        stage     = 'blast'
        exitCode  = 0
        ok        = $true
        repositories = @($repos)
        impacted  = @($impacted)
    }
}

function Write-Summary {
    param($Summary, [string]$Directory)
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    $jsonPath = Join-Path $Directory 'summary.json'
    $mdPath = Join-Path $Directory 'summary.md'
    $json = ($Summary | ConvertTo-Json -Depth 12)
    [IO.File]::WriteAllText($jsonPath, ($json + "`n"), $script:Utf8NoBom)

    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('# Fork regression summary')
    [void]$lines.Add('')
    [void]$lines.Add(('- ok: {0}' -f $Summary.ok))
    [void]$lines.Add(('- stage: {0}' -f $Summary.stage))
    [void]$lines.Add(('- generated: {0}' -f $Summary.generatedUtc))
    [void]$lines.Add('')
    foreach ($stage in @($Summary.stages)) {
        [void]$lines.Add(('## {0}' -f $stage.stage))
        [void]$lines.Add('')
        [void]$lines.Add(('- ok: {0}' -f $stage.ok))
        [void]$lines.Add(('- exit: {0}' -f $stage.exitCode))
        if ($stage.stage -eq 'l1' -and $stage.summary) {
            [void]$lines.Add(('- failureCount: {0}' -f $stage.summary.failureCount))
        }
        if ($stage.stage -eq 'blast') {
            [void]$lines.Add(('- impacted: {0}' -f @($stage.impacted).Count))
            foreach ($hit in @($stage.impacted)) {
                [void]$lines.Add(('  - {0} {1} ({2})' -f $hit.repository, $hit.id, $hit.file))
            }
        }
        if ($stage.stage -eq 'l2') {
            [void]$lines.Add(('- jobs: {0}' -f @($stage.jobs).Count))
            [void]$lines.Add(('- failed: {0}' -f @($stage.failed).Count))
            [void]$lines.Add(('- skipped: {0}' -f @($stage.skipped).Count))
            foreach ($job in @($stage.jobs)) {
                $mark = if ($job.skipped) { 'SKIP' } elseif ($job.ok) { 'PASS' } elseif (-not $job.gateFailure) { 'BASELINE' } else { 'FAIL' }
                [void]$lines.Add(('  - [{0}] {1} {2} ({3}s)' -f $mark, $job.repository, $job.name, $job.seconds))
                foreach ($hit in @($job.mapped)) {
                    [void]$lines.Add(('    - requirement {0} ← {1}' -f $hit.id, $hit.test))
                }
                foreach ($miss in @($job.unmapped)) {
                    [void]$lines.Add(('    - unmapped failure: {0}' -f $miss.test))
                }
                if ($job.skipReason) {
                    [void]$lines.Add(('    - skip: {0}' -f $job.skipReason))
                }
            }
        }
        [void]$lines.Add('')
    }
    [IO.File]::WriteAllText($mdPath, (($lines -join "`n") + "`n"), $script:Utf8NoBom)
    return [pscustomobject]@{ json = $jsonPath; md = $mdPath }
}

function Invoke-SelfTest {
    $failures = New-Object System.Collections.ArrayList
    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('cpa-fork-regression-selftest-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    try {
        $fixtureRepo = Join-Path $tempRoot 'CPA-Fixture-ex'
        $src = Join-Path $fixtureRepo 'src'
        New-Item -ItemType Directory -Force -Path (Join-Path $fixtureRepo 'docs\fork') | Out-Null
        New-Item -ItemType Directory -Force -Path $src | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'guard.go') -Value "package guard`nconst Keep = 1`n" -Encoding Ascii
        $registry = @{
            requirements = @(
                @{
                    id       = 'FIX-01'
                    title    = 'Fixture'
                    priority = 'P0'
                    contract = 'fixture'
                    surface  = @('code')
                    files    = @('src/guard.go')
                    tests    = @('src/guard_test.go::TestKeep')
                    forbid   = @('UPSTREAM_LEGACY')
                    guard    = @{}
                    notes    = ''
                }
            )
        }
        [IO.File]::WriteAllText(
            (Join-Path $fixtureRepo 'docs\fork\requirements.json'),
            (($registry | ConvertTo-Json -Depth 8) + "`n"),
            $script:Utf8NoBom
        )
        & git -C $fixtureRepo init -q 2>$null | Out-Null
        & git -C $fixtureRepo config user.email 'selftest@example.com'
        & git -C $fixtureRepo config user.name 'selftest'
        & git -C $fixtureRepo add docs/fork/requirements.json src/guard.go
        & git -C $fixtureRepo commit -qm 'base' | Out-Null
        & git -C $fixtureRepo branch -M main
        & git -C $fixtureRepo checkout -qb feature
        Set-Content -LiteralPath (Join-Path $src 'guard.go') -Value "package guard`nconst Keep = 2`n" -Encoding Ascii
        & git -C $fixtureRepo add src/guard.go
        & git -C $fixtureRepo commit -qm 'change protected file' | Out-Null

        $blast = Invoke-BlastStage -RepoPaths @($fixtureRepo) -PreferredUpstream 'main'
        if (@($blast.impacted).Count -lt 1 -or $blast.impacted[0].id -ne 'FIX-01') {
            [void]$failures.Add('blast did not map the changed protected file to FIX-01')
        }

        & powershell.exe -NoProfile -File $script:Checker -SelfTest | Out-Null
        if ($LASTEXITCODE -ne 0) {
            [void]$failures.Add('L1 checker SelfTest failed')
        }

        # L2 red → requirement ID mapping via a fake failing command.
        $fakeFail = Join-Path $tempRoot 'fake-fail.ps1'
        Set-Content -LiteralPath $fakeFail -Value @'
Write-Output "--- FAIL: TestKeep (0.00s)"
Write-Output "FAIL"
exit 1
'@ -Encoding Ascii
        $redJob = New-L2Job -Id 'fixture-red' -Repository 'CPA-Fixture-ex' -Name 'fake fail' -WorkingDirectory $fixtureRepo -File 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $fakeFail)
        $redOut = Join-Path $tempRoot 'l2-red'
        $redResult = Invoke-L2Job -Job $redJob -LogDirectory $redOut
        $map = Map-FailuresToRequirements -RepoPath $fixtureRepo -FailedTests $redResult.failedTests -JobName $redResult.name
        if ($redResult.ok -or @($map.mapped | Where-Object { $_.id -eq 'FIX-01' }).Count -lt 1) {
            [void]$failures.Add('L2 red fixture did not map TestKeep to FIX-01')
        }

        $fakePass = Join-Path $tempRoot 'fake-pass.ps1'
        Set-Content -LiteralPath $fakePass -Value 'Write-Output "ok"; exit 0' -Encoding Ascii
        $greenJob = New-L2Job -Id 'fixture-green' -Repository 'CPA-Fixture-ex' -Name 'fake pass' -WorkingDirectory $fixtureRepo -File 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $fakePass)
        $greenResult = Invoke-L2Job -Job $greenJob -LogDirectory (Join-Path $tempRoot 'l2-green')
        if (-not $greenResult.ok) {
            [void]$failures.Add('L2 green fixture failed unexpectedly')
        }

        $baseline = [pscustomobject]@{
            failures = @(
                [pscustomobject]@{ repository = 'CPA-Fixture-ex'; job = 'fixture-red'; failure = 'TestKeep'; issue = 'https://github.com/williamxhero/CPA/issues/125'; reason = 'selftest baseline' }
            )
        }
        if (-not (Test-BaselineAllows -Baseline $baseline -Repository 'CPA-Fixture-ex' -JobId 'fixture-red' -FailureKey 'TestKeep')) {
            [void]$failures.Add('baseline allowlist did not match the fixture failure')
        }
    }
    finally {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    if ($failures.Count -eq 0) {
        Write-Host 'selftest result: passed'
        return 0
    }
    Write-Host 'selftest result: failed'
    foreach ($f in $failures) { Write-Host ("- {0}" -f $f) }
    return 1
}

if ($SelfTest) {
    exit (Invoke-SelfTest)
}

$includeHub = ($Stage -eq 'l2' -or $Stage -eq 'all')
$repoPaths = Resolve-RepoPaths -Entries $Repos -Hub $HubPath -IncludeHub:$includeHub
if ($repoPaths.Count -eq 0) {
    Write-Output 'usage: run-fork-regression.ps1 -Stage l1|l2|blast|all -Repos all|<csv> [-UpstreamRef <ref>]'
    Write-Output '       run-fork-regression.ps1 -SelfTest'
    exit 2
}

if (-not $OutDir) {
    $OutDir = Join-Path $HubPath ('runtime\regression\' + (New-UtcStamp))
}
$OutDir = [IO.Path]::GetFullPath($OutDir)

$stages = New-Object System.Collections.ArrayList
$ok = $true
$requested = @()
switch ($Stage) {
    'l1' { $requested = @('l1') }
    'l2' { $requested = @('l2') }
    'blast' { $requested = @('blast') }
    'all' { $requested = @('l1', 'blast', 'l2') }
}

foreach ($name in $requested) {
    switch ($name) {
        'l1' {
            $result = Invoke-L1Stage -RepoPaths $repoPaths -Hub $HubPath
            if (-not $result.ok) { $ok = $false }
            [void]$stages.Add($result)
        }
        'blast' {
            $result = Invoke-BlastStage -RepoPaths $repoPaths -PreferredUpstream $UpstreamRef
            if (-not $result.ok) { $ok = $false }
            [void]$stages.Add($result)
        }
        'l2' {
            $result = Invoke-L2Stage -RepoPaths $repoPaths -HubPath $HubPath -OutDir $OutDir -CoreSource $CoreSource
            if (-not $result.ok) { $ok = $false }
            [void]$stages.Add($result)
        }
    }
}

$summary = [ordered]@{
    ok            = $ok
    stage         = $Stage
    generatedUtc  = (Get-Date).ToUniversalTime().ToString('o')
    hubPath       = $HubPath
    repositories  = @($repoPaths | ForEach-Object { Get-RepoName $_ })
    stages        = @($stages)
}
$paths = Write-Summary -Summary $summary -Directory $OutDir
Write-Host ("summary: {0}" -f $paths.json)
Write-Host ("summary: {0}" -f $paths.md)

if ($Json) {
    $payload = ($summary | ConvertTo-Json -Depth 12)
    Write-Output $payload
}

if (-not $ok) { exit 1 }
exit 0
