# L2 suite adapters for ops/run-fork-regression.ps1 (CPA #125).
# Dot-sourced by the runner; not executed alone.

function Get-ForkRegressionBaseline {
    param([string]$HubPath)
    $path = Join-Path $HubPath 'ops\regression-baseline.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return [pscustomobject]@{ failures = @() }
    }
    return ([IO.File]::ReadAllText($path) | ConvertFrom-Json)
}

function Read-ForkRequirementTests {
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
        $tests = @()
        if ($req.PSObject.Properties['tests']) { $tests = @($req.tests) }
        $files = @()
        if ($req.PSObject.Properties['files']) { $files = @($req.files) }
        [void]$rows.Add([pscustomobject]@{
                id    = [string]$req.id
                title = [string]$req.title
                tests = $tests
                files = $files
            })
    }
    return ,@($rows)
}

function Resolve-CoreSourceForL2 {
    param([string]$HubPath, [string]$Preferred)
    if ($Preferred -and (Test-Path -LiteralPath (Join-Path $Preferred 'sdk\pluginapi') -PathType Container)) {
        return [IO.Path]::GetFullPath($Preferred)
    }
    if ($env:CPA_COMPATIBLE_CORE_SOURCE) {
        $fromEnv = [IO.Path]::GetFullPath($env:CPA_COMPATIBLE_CORE_SOURCE)
        if (Test-Path -LiteralPath (Join-Path $fromEnv 'sdk\pluginapi') -PathType Container) {
            return $fromEnv
        }
    }
    $default = Join-Path $HubPath 'CPA-Core-ex'
    if (Test-Path -LiteralPath (Join-Path $default 'sdk\pluginapi') -PathType Container) {
        return [IO.Path]::GetFullPath($default)
    }
    return ''
}

function New-L2Job {
    param(
        [string]$Id,
        [string]$Repository,
        [string]$Name,
        [string]$WorkingDirectory,
        [string]$File,
        [string[]]$ArgumentList,
        [hashtable]$Environment = @{},
        [string]$SkipReason = '',
        [string]$Kind = 'command'
    )
    return [pscustomobject]@{
        id                = $Id
        repository        = $Repository
        name              = $Name
        workingDirectory  = $WorkingDirectory
        file              = $File
        argumentList      = @($ArgumentList)
        environment       = $Environment
        skipReason        = $SkipReason
        kind              = $Kind
    }
}

function Get-L2JobsForRepository {
    param(
        [string]$RepoPath,
        [string]$HubPath,
        [string]$CoreSource = ''
    )
    $name = [IO.Path]::GetFileName($RepoPath.TrimEnd('\', '/'))
    $jobs = New-Object System.Collections.ArrayList
    $core = Resolve-CoreSourceForL2 -HubPath $HubPath -Preferred $CoreSource

    switch -Regex ($name) {
        '^CPA-Core-ex$' {
            [void]$jobs.Add((New-L2Job -Id 'core-go' -Repository $name -Name 'go test ./...' -WorkingDirectory $RepoPath -File 'go' -ArgumentList @('test', './...')))
        }
        '^CPA-Manager-Plus-ex$' {
            $server = Join-Path $RepoPath 'apps\manager-server'
            $qwenEnv = @{}
            $qwenCanonical = ''
            $receiptPath = Join-Path $RepoPath 'providers\qwen\CPA_QWEN_SOURCE.json'
            $wantedCommit = ''
            if (Test-Path -LiteralPath $receiptPath -PathType Leaf) {
                try {
                    $receipt = [IO.File]::ReadAllText($receiptPath) | ConvertFrom-Json
                    if ($receipt.canonical -and $receipt.canonical.commit) {
                        $wantedCommit = [string]$receipt.canonical.commit
                    }
                }
                catch { $wantedCommit = '' }
            }
            foreach ($candidate in @(
                    $env:CPA_QWEN_CANONICAL_SOURCE,
                    (Join-Path $HubPath 'CPA-Qwen'),
                    (Join-Path (Split-Path -Parent $HubPath) 'CPA-Qwen')
                )) {
                if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Container)) { continue }
                $full = [IO.Path]::GetFullPath($candidate)
                if ($wantedCommit) {
                    $head = (& git -C $full rev-parse HEAD 2>$null)
                    if (-not $head) { continue }
                    if (-not $head.StartsWith($wantedCommit) -and $wantedCommit -ne $head.Trim()) {
                        # allow full SHA equality only
                        if (([string]$head).Trim().ToLowerInvariant() -ne $wantedCommit.ToLowerInvariant()) { continue }
                    }
                }
                $qwenCanonical = $full
                break
            }
            if ($qwenCanonical) { $qwenEnv['CPA_QWEN_CANONICAL_SOURCE'] = $qwenCanonical }
            if ($core) { $qwenEnv['CPA_COMPATIBLE_CORE_SOURCE'] = $core }
            [void]$jobs.Add((New-L2Job -Id 'manager-go' -Repository $name -Name 'manager-server go test ./...' -WorkingDirectory $server -File 'go' -ArgumentList @('test', './...')))
            [void]$jobs.Add((New-L2Job -Id 'manager-web-test' -Repository $name -Name 'npm run test:web' -WorkingDirectory $RepoPath -File 'npm' -ArgumentList @('run', 'test:web')))
            [void]$jobs.Add((New-L2Job -Id 'manager-lint' -Repository $name -Name 'npm run lint' -WorkingDirectory $RepoPath -File 'npm' -ArgumentList @('run', 'lint')))
            [void]$jobs.Add((New-L2Job -Id 'manager-typecheck' -Repository $name -Name 'npm run type-check' -WorkingDirectory $RepoPath -File 'npm' -ArgumentList @('run', 'type-check')))
            [void]$jobs.Add((New-L2Job -Id 'manager-build' -Repository $name -Name 'npm run build' -WorkingDirectory $RepoPath -File 'npm' -ArgumentList @('run', 'build')))
            [void]$jobs.Add((New-L2Job -Id 'manager-qwen-packaged' -Repository $name -Name 'packaged Qwen quota node test' -WorkingDirectory $RepoPath -File 'node' -ArgumentList @('--test', 'tests/providers/qwenPackagedQuota.test.mjs') -Environment $qwenEnv))
            [void]$jobs.Add((New-L2Job -Id 'manager-windows-rollback' -Repository $name -Name 'windows deploy rolled-back fixture' -WorkingDirectory $RepoPath -File 'powershell.exe' -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', 'tests/windows/deploy-cpamp.test.ps1', '-Case', 'rolled-back')))
            [void]$jobs.Add((New-L2Job -Id 'manager-providers-go' -Repository $name -Name 'npm run test:providers' -WorkingDirectory $RepoPath -File 'npm' -ArgumentList @('run', 'test:providers') -Environment $qwenEnv))
        }
        '^CPA-OpenCode-ex$' {
            [void]$jobs.Add((New-L2Job -Id 'opencode-go' -Repository $name -Name 'go test ./...' -WorkingDirectory $RepoPath -File 'go' -ArgumentList @('test', './...')))
            $py = Join-Path $RepoPath 'ops\windows\test_deploy_plugin.py'
            if (Test-Path -LiteralPath $py -PathType Leaf) {
                [void]$jobs.Add((New-L2Job -Id 'opencode-python-deploy' -Repository $name -Name 'python ops/windows/test_deploy_plugin.py' -WorkingDirectory $RepoPath -File 'python' -ArgumentList @('ops/windows/test_deploy_plugin.py')))
            }
        }
        '^CPA-Qwen$' {
            if (-not $core) {
                [void]$jobs.Add((New-L2Job -Id 'qwen-go' -Repository $name -Name 'check-go.py test' -WorkingDirectory $RepoPath -File 'python' -ArgumentList @('scripts/check-go.py') -SkipReason 'CPA_COMPATIBLE_CORE_SOURCE / Hub CPA-Core-ex missing plugin SDK'))
            }
            else {
                [void]$jobs.Add((New-L2Job -Id 'qwen-go' -Repository $name -Name 'check-go.py test' -WorkingDirectory $RepoPath -File 'python' -ArgumentList @('scripts/check-go.py', '--core-source', $core, '--mode', 'test')))
            }
        }
        '^CPA-Usage-Keeper-ex$' {
            [void]$jobs.Add((New-L2Job -Id 'keeper-go' -Repository $name -Name 'go test ./...' -WorkingDirectory $RepoPath -File 'go' -ArgumentList @('test', './...') -Environment @{ CGO_ENABLED = '1' }))
            $web = Join-Path $RepoPath 'web'
            [void]$jobs.Add((New-L2Job -Id 'keeper-web-test' -Repository $name -Name 'vitest run' -WorkingDirectory $web -File 'npm' -ArgumentList @('run', 'test')))
            [void]$jobs.Add((New-L2Job -Id 'keeper-lint' -Repository $name -Name 'eslint' -WorkingDirectory $web -File 'npm' -ArgumentList @('run', 'lint')))
            [void]$jobs.Add((New-L2Job -Id 'keeper-typecheck' -Repository $name -Name 'tsc --noEmit' -WorkingDirectory $web -File 'npm' -ArgumentList @('run', 'typecheck')))
            [void]$jobs.Add((New-L2Job -Id 'keeper-build' -Repository $name -Name 'vite build' -WorkingDirectory $web -File 'npm' -ArgumentList @('run', 'build')))
            [void]$jobs.Add((New-L2Job -Id 'keeper-playwright' -Repository $name -Name 'playwright e2e' -WorkingDirectory $web -File 'npm' -ArgumentList @('run', 'test:e2e') -SkipReason 'Playwright/e2e excluded from default L2; record as SKIP'))
        }
        default {
            $hubTests = Join-Path $RepoPath 'ops\tests\run-tests.ps1'
            if (Test-Path -LiteralPath $hubTests -PathType Leaf) {
                $envMap = @{}
                foreach ($candidate in @(
                        (Join-Path $HubPath 'CPA-Manager-Plus-ex\node_modules\typescript\lib\typescript.js'),
                        (Join-Path $HubPath 'CPA-Usage-Keeper-ex\web\node_modules\typescript\lib\typescript.js')
                    )) {
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                        $envMap['CPA_L1_TYPESCRIPT'] = $candidate
                        break
                    }
                }
                [void]$jobs.Add((New-L2Job -Id 'hub-pester' -Repository 'CPA-Hub' -Name 'ops/tests/run-tests.ps1' -WorkingDirectory $RepoPath -File 'powershell.exe' -ArgumentList @('-NoProfile', '-File', 'ops/tests/run-tests.ps1') -Environment $envMap))
            }
        }
    }
    return ,@($jobs)
}

function Parse-FailedTestNames {
    param([string]$LogText)
    $names = New-Object System.Collections.Generic.HashSet[string]
    if (-not $LogText) { return @() }
    foreach ($line in ($LogText -split "`r?`n")) {
        if ($line -match '--- FAIL: ([^\s(]+)') {
            [void]$names.Add($Matches[1])
            continue
        }
        if ($line -match '"Action"\s*:\s*"fail".*"Test"\s*:\s*"([^"]+)"' -or $line -match '"Test"\s*:\s*"([^"]+)".*"Action"\s*:\s*"fail"') {
            [void]$names.Add($Matches[1])
            continue
        }
        # go test final package line sometimes omits Test; ignore
        if ($line -match 'FAIL:\s+([A-Za-z0-9_/\.-]+)::([A-Za-z0-9_\./-]+)') {
            [void]$names.Add($Matches[2])
            continue
        }
        if ($line -match '\b(Test[A-Za-z0-9_]+)\b.*\bFAIL\b' -or $line -match '\bFAIL\b.*\b(Test[A-Za-z0-9_]+)\b') {
            [void]$names.Add($Matches[1])
        }
    }
    return @($names)
}

function Map-FailuresToRequirements {
    param(
        [string]$RepoPath,
        [string[]]$FailedTests,
        [string]$JobName
    )
    $reqs = @(Read-ForkRequirementTests -Repo $RepoPath)
    $mapped = New-Object System.Collections.ArrayList
    $unmapped = New-Object System.Collections.ArrayList
    foreach ($failed in $FailedTests) {
        $hits = New-Object System.Collections.ArrayList
        foreach ($req in $reqs) {
            foreach ($node in @($req.tests)) {
                $nodeText = [string]$node
                if ($nodeText -eq $failed -or $nodeText.EndsWith("::$failed") -or $nodeText.Contains($failed)) {
                    [void]$hits.Add([pscustomobject]@{
                            id    = $req.id
                            title = $req.title
                            test  = $nodeText
                            files = @($req.files)
                        })
                }
            }
        }
        if ($hits.Count -eq 0) {
            [void]$unmapped.Add([pscustomobject]@{ test = $failed; job = $JobName })
        }
        else {
            foreach ($hit in $hits) { [void]$mapped.Add($hit) }
        }
    }
    return [pscustomobject]@{ mapped = @($mapped); unmapped = @($unmapped) }
}

function Test-BaselineAllows {
    param($Baseline, [string]$Repository, [string]$JobId, [string]$FailureKey)
    if ($null -eq $Baseline -or -not $Baseline.failures) { return $false }
    foreach ($entry in @($Baseline.failures)) {
        if ([string]$entry.repository -ne $Repository) { continue }
        if ($entry.PSObject.Properties['job'] -and [string]$entry.job -and [string]$entry.job -ne $JobId) { continue }
        $key = [string]$entry.failure
        if (-not $key) { $key = [string]$entry.test }
        if ($key -and ($key -eq $FailureKey -or $FailureKey -like "*$key*")) {
            if (-not $entry.issue -or -not $entry.reason) { return $false }
            return $true
        }
    }
    return $false
}

function Invoke-L2Job {
    param(
        $Job,
        [string]$LogDirectory
    )
    New-Item -ItemType Directory -Force -Path $LogDirectory | Out-Null
    $stdout = Join-Path $LogDirectory ($Job.id + '.stdout.log')
    $stderr = Join-Path $LogDirectory ($Job.id + '.stderr.log')
    $started = Get-Date
    if ($Job.skipReason) {
        return [pscustomobject]@{
            id               = $Job.id
            repository       = $Job.repository
            name             = $Job.name
            ok               = $true
            skipped          = $true
            skipReason       = $Job.skipReason
            exitCode         = 0
            seconds          = 0
            stdoutPath       = $stdout
            stderrPath       = $stderr
            failedTests      = @()
            mapped           = @()
            unmapped         = @()
            baselineAllowed  = @()
            gateFailure      = $false
        }
    }

    $envPairs = @{}
    foreach ($key in [System.Environment]::GetEnvironmentVariables().Keys) {
        $envPairs[$key] = [System.Environment]::GetEnvironmentVariable($key)
    }
    if ($Job.environment) {
        foreach ($key in $Job.environment.Keys) {
            $envPairs[$key] = [string]$Job.environment[$key]
        }
    }

    $argLine = ($Job.argumentList | ForEach-Object { $_ }) -join ' '
    $cmd = $Job.file
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $cmd
    $psi.Arguments = ($Job.argumentList | ForEach-Object {
            $a = [string]$_
            if ($a -match '[\s"]') { return '"' + ($a -replace '"', '\"') + '"' }
            return $a
        }) -join ' '
    $psi.WorkingDirectory = $Job.workingDirectory
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    foreach ($key in $envPairs.Keys) {
        try { $psi.Environment[$key] = $envPairs[$key] } catch { }
    }
    # Prefer PowerShell call for reliability with npm/go on Windows
    $outBuilder = New-Object System.Text.StringBuilder
    $errBuilder = New-Object System.Text.StringBuilder
    $exit = 1
    try {
        Push-Location $Job.workingDirectory
        foreach ($key in $Job.environment.Keys) {
            Set-Item -Path ("Env:{0}" -f $key) -Value ([string]$Job.environment[$key])
        }
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $output = & $Job.file @($Job.argumentList) 2>&1
        $exit = $LASTEXITCODE
        if ($null -eq $exit) { $exit = 0 }
        $ErrorActionPreference = $oldEap
        foreach ($line in @($output)) {
            [void]$outBuilder.AppendLine([string]$line)
        }
    }
    catch {
        $exit = 1
        [void]$errBuilder.AppendLine([string]$_)
    }
    finally {
        Pop-Location
    }
    $text = $outBuilder.ToString()
    $errText = $errBuilder.ToString()
    [IO.File]::WriteAllText($stdout, $text, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($stderr, $errText, [Text.UTF8Encoding]::new($false))
    $seconds = [Math]::Round(((Get-Date) - $started).TotalSeconds, 3)
    $failed = @(Parse-FailedTestNames -LogText ($text + "`n" + $errText))
    if ($exit -ne 0 -and $failed.Count -eq 0) {
        $failed = @("job:$($Job.id)")
    }
    return [pscustomobject]@{
        id              = $Job.id
        repository      = $Job.repository
        name            = $Job.name
        ok              = ($exit -eq 0)
        skipped         = $false
        skipReason      = ''
        exitCode        = $exit
        seconds         = $seconds
        stdoutPath      = $stdout
        stderrPath      = $stderr
        failedTests     = $failed
        command         = "$($Job.file) $argLine"
        mapped          = @()
        unmapped        = @()
        baselineAllowed = @()
        gateFailure     = ($exit -ne 0)
    }
}

function Invoke-L2Stage {
    param(
        [string[]]$RepoPaths,
        [string]$HubPath,
        [string]$OutDir,
        [string]$CoreSource = '',
        $Baseline = $null,
        [scriptblock]$JobFilter = $null
    )
    if (-not $Baseline) {
        $Baseline = Get-ForkRegressionBaseline -HubPath $HubPath
    }
    $logRoot = Join-Path $OutDir 'l2'
    New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
    $jobResults = New-Object System.Collections.ArrayList
    $gateFailed = $false

    foreach ($repo in $RepoPaths) {
        # Get-L2JobsForRepository returns ,$array — do not wrap with @() or it nests.
        $jobs = Get-L2JobsForRepository -RepoPath $repo -HubPath $HubPath -CoreSource $CoreSource
        if ($null -eq $jobs) { $jobs = @() }
        elseif ($jobs -isnot [System.Array]) { $jobs = @($jobs) }
        if ($JobFilter) {
            $jobs = @($jobs | Where-Object { & $JobFilter $_ })
        }
        foreach ($job in $jobs) {
            $result = Invoke-L2Job -Job $job -LogDirectory (Join-Path $logRoot ([string]$job.repository))
            if (-not $result.skipped -and -not $result.ok) {
                $map = Map-FailuresToRequirements -RepoPath $repo -FailedTests $result.failedTests -JobName $result.name
                $result.mapped = $map.mapped
                $result.unmapped = $map.unmapped
                $allowed = New-Object System.Collections.ArrayList
                $stillFail = $false
                foreach ($failed in $result.failedTests) {
                    if (Test-BaselineAllows -Baseline $Baseline -Repository $job.repository -JobId $job.id -FailureKey $failed) {
                        [void]$allowed.Add($failed)
                    }
                    else {
                        $stillFail = $true
                    }
                }
                $result.baselineAllowed = @($allowed)
                $result.gateFailure = $stillFail
                if ($stillFail) { $gateFailed = $true }
            }
            elseif ($result.skipped) {
                $result.gateFailure = $false
            }
            [void]$jobResults.Add($result)
            $status = if ($result.skipped) { 'SKIP' } elseif ($result.ok) { 'PASS' } elseif (-not $result.gateFailure) { 'BASELINE' } else { 'FAIL' }
            Write-Host ("L2 [{0}] {1}: {2} ({3}s)" -f $result.repository, $result.name, $status, $result.seconds)
        }
    }

    return [pscustomobject]@{
        stage      = 'l2'
        exitCode   = $(if ($gateFailed) { 1 } else { 0 })
        ok         = (-not $gateFailed)
        jobs       = @($jobResults)
        skipped    = @($jobResults | Where-Object { $_.skipped })
        failed     = @($jobResults | Where-Object { $_.gateFailure })
    }
}
