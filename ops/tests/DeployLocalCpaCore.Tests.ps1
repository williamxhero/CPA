# fork-requirement: CORE-15

$deployScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'deploy-local-cpa-core.ps1'

Describe 'Local Core deployment rollback (offline)' {
    It 'restores the old binary and restarts in order when replacement readiness fails' {
        # Use only fake service wrappers, listener checks and readiness. No
        # live services are touched and no sockets are opened.
        $root = Join-Path $TestDrive 'installation'
        $netstatStub = Join-Path $TestDrive 'netstat.exe'
        $core = Join-Path $root 'runtime\CPA-Core'
        $live = Join-Path $core 'app\cli-proxy-api.exe'
        $source = Join-Path $TestDrive 'candidate.exe'
        $serviceDir = Join-Path $root 'ops\cpa-windows-services\runtime'
        $keeperDir = Join-Path $root 'runtime\CPA-Usage-Keeper'
        $trace = Join-Path $TestDrive 'service-order.txt'
        foreach ($dir in @((Split-Path -Parent $live), $serviceDir, $keeperDir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        [IO.File]::WriteAllText($live, 'previous')
        [IO.File]::WriteAllText($source, 'replacement')
        $oldHash = (Get-FileHash -LiteralPath $live -Algorithm SHA256).Hash
        $sourceHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash

        $stubSource = Join-Path $TestDrive 'service-stub.cs'
        $stubExe = Join-Path $TestDrive 'service-stub.exe'
        [IO.File]::WriteAllText($stubSource, @'
using System;
using System.IO;
class ServiceStub {
    static int Main(string[] args) {
        string service = Path.GetFileNameWithoutExtension(Environment.GetCommandLineArgs()[0]);
        if (service == "netstat") return 0;
        string core = Environment.GetEnvironmentVariable("CPA_TEST_CORE");
        string content = File.ReadAllText(Path.Combine(core, @"app\cli-proxy-api.exe"));
        string[] backups = Directory.GetFiles(Path.Combine(core, "deploy-backups"), "cli-proxy-api.exe", SearchOption.AllDirectories);
        if (backups.Length != 1 || File.ReadAllText(backups[0]) != "previous") return 2;
        File.AppendAllLines(Environment.GetEnvironmentVariable("CPA_TEST_TRACE"), new[] { service + " " + args[0] + " " + content });
        return 0;
    }
}
'@)
        $compiler = [Diagnostics.ProcessStartInfo]::new(
            (Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe'),
            ('/nologo /target:exe /out:"{0}" "{1}"' -f $stubExe, $stubSource))
        $compiler.UseShellExecute = $false
        $compiler.CreateNoWindow = $true
        $compiler.RedirectStandardInput = $true
        $compiler.RedirectStandardOutput = $true
        $compiler.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($compiler)
        try {
            $process.StandardInput.Close()
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            if ($process.ExitCode -ne 0) { throw "Fixture compiler failed: $($stdout.Result) $($stderr.Result)" }
        } finally { $process.Dispose() }
        foreach ($stub in @("$serviceDir\LocalCPA.exe", "$serviceDir\LocalCPAManagerPlus.exe", "$keeperDir\CPAUsageKeeperService.exe", $netstatStub)) {
            Copy-Item -LiteralPath $stubExe -Destination $stub
        }

        function Join-Path($Path, $ChildPath) {
            if ($Path -eq $env:SystemRoot -and $ChildPath -eq 'System32\netstat.exe') { return $netstatStub }
            Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath
        }
        function Invoke-WebRequest($Uri, [switch]$UseBasicParsing, $TimeoutSec) {
            $content = [IO.File]::ReadAllText($live)
            [IO.File]::AppendAllText($trace, "probe $Uri $content`r`n")
            if ($content -eq 'replacement') { return [pscustomobject]@{ StatusCode = 503 } }
            return [pscustomobject]@{ StatusCode = 200 }
        }
        $deployClock = @{ Now = [DateTime]::new(2026, 1, 2) }
        function Start-Sleep($Seconds, $Milliseconds) {
            # Make an unsuccessful readiness poll exhaust its deadline immediately.
            $deployClock.Now = $deployClock.Now.AddMinutes(2)
        }
        function Get-Date($Format) {
            if ($Format) { return $deployClock.Now.ToString($Format) }
            return $deployClock.Now
        }

        $previousTestCore = $env:CPA_TEST_CORE
        $previousTrace = $env:CPA_TEST_TRACE
        $deploymentError = $null
        try {
            $env:CPA_TEST_CORE = $core
            $env:CPA_TEST_TRACE = $trace
            & $deployScript -Root $root -SourceBinary $source -ExpectedSHA256 $sourceHash
        } catch {
            $deploymentError = $_.Exception.Message
        } finally {
            $env:CPA_TEST_CORE = $previousTestCore
            $env:CPA_TEST_TRACE = $previousTrace
        }

        $deploymentError | Should Match '^Readiness failed: LocalCPA '
        (Get-FileHash -LiteralPath $live -Algorithm SHA256).Hash | Should Be $oldHash
        $resultPath = Join-Path $root 'ops\local-core-redeploy-20261107\deploy-result.json'
        $result = [IO.File]::ReadAllText($resultPath) | ConvertFrom-Json
        $result.Success | Should Be $false
        $result.Rollback | Should Be "restored:$oldHash"
        (Get-FileHash -LiteralPath (Join-Path $result.Backup 'cli-proxy-api.exe') -Algorithm SHA256).Hash | Should Be $oldHash
        ([IO.File]::ReadAllLines($trace) -join "`n") | Should Be (@(
            'LocalCPAManagerPlus stop previous'
            'CPAUsageKeeperService stop previous'
            'LocalCPA stop previous'
            'LocalCPA start replacement'
            'CPAUsageKeeperService start replacement'
            'LocalCPAManagerPlus start replacement'
            'probe http://127.0.0.1:8317/management.html replacement'
            'LocalCPAManagerPlus stop replacement'
            'CPAUsageKeeperService stop replacement'
            'LocalCPA stop replacement'
            'LocalCPA start previous'
            'CPAUsageKeeperService start previous'
            'LocalCPAManagerPlus start previous'
            'probe http://127.0.0.1:8317/management.html previous'
            'probe http://127.0.0.1:18317/health previous'
            'probe http://127.0.0.1:8318/readyz previous'
        ) -join "`n")
    }
}
