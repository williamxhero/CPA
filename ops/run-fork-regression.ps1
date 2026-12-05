<#
.SYNOPSIS
    Run the CPA fork regression gate across child repositories.

.DESCRIPTION
    Executes the merge-after gate in stages:

      l1    static requirement traceability (ops/check-fork-requirements.ps1)
      l2    full per-repo test suites (not yet wired in this slice)
      blast protected-file intersection against an upstream...HEAD diff
      all   l1 then blast (l2 stays explicit until wired)

    Writes runtime/regression/<UTC>/summary.{json,md}. Failures exit non-zero.
    -SelfTest covers L1 red/green routing and blast mapping with fixtures.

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
    [switch]$Json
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

function New-UtcStamp {
    return (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
}

function Resolve-RepoPaths {
    param([string[]]$Entries, [string]$Hub)
    $resolved = New-Object System.Collections.ArrayList
    foreach ($entry in $Entries) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        if ($entry -eq 'all') {
            $dirs = @(Get-ChildItem -LiteralPath $Hub -Directory -Filter 'CPA-*' -Force -ErrorAction SilentlyContinue | Sort-Object Name)
            foreach ($d in $dirs) { [void]$resolved.Add($d.FullName) }
            continue
        }
        if ($entry -match '[\\/]' -or [IO.Path]::IsPathRooted($entry)) {
            [void]$resolved.Add([IO.Path]::GetFullPath($entry))
            continue
        }
        [void]$resolved.Add([IO.Path]::GetFullPath((Join-Path $Hub $entry)))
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
    $args = @('-NoProfile', '-File', $script:Checker, '-HubPath', $Hub, '-Json')
    foreach ($repo in $RepoPaths) {
        $args += @('-RepoPath', $repo)
    }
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
    foreach ($candidate in @('upstream/main', 'origin/main')) {
        & git -C $Repo rev-parse --verify $candidate 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { return $candidate }
    }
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
        foreach ($req in @(Read-RegistryFiles -Repo $repo)) {
            foreach ($file in @($req.files)) {
                $norm = ([string]$file).Replace('\', '/')
                if ($norm -like 'hub:*') { continue }
                if ($changedSet.ContainsKey($norm)) {
                    [void]$hit.Add([pscustomobject]@{ id = $req.id; title = $req.title; file = $norm })
                    [void]$impacted.Add([pscustomobject]@{ repository = $name; id = $req.id; title = $req.title; file = $norm })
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
            [void]$lines.Add(('- note: {0}' -f $stage.reason))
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
        # L1 correctness stays in check-fork-requirements.ps1 -SelfTest.
        # This runner SelfTest checks blast mapping and that L2 stays unfinished.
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

        $checkerSelf = & powershell.exe -NoProfile -File $script:Checker -SelfTest
        if ($LASTEXITCODE -ne 0) {
            [void]$failures.Add('L1 checker SelfTest failed')
        }

        # l2 must remain explicitly unfinished in this slice
        $l2Probe = & powershell.exe -NoProfile -File $PSCommandPath -Stage l2 -Repos CPA-Core-ex -HubPath $HubPath -OutDir (Join-Path $tempRoot 'out') 2>&1
        if ($LASTEXITCODE -eq 0) {
            [void]$failures.Add('l2 stage unexpectedly exited 0 before wiring')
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

$repoPaths = Resolve-RepoPaths -Entries $Repos -Hub $HubPath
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
            $result = [pscustomobject]@{
                stage    = 'l2'
                exitCode = 2
                ok       = $false
                reason   = 'L2 full-suite runner is not wired in this slice; use -Stage l1|blast until child suite adapters land (#125)'
            }
            $ok = $false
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
