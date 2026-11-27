<#
.SYNOPSIS
    Deploy hook that runs the read-only catalog identity guard after startup.

.DESCRIPTION
    Dot-source this file, then call Invoke-CatalogGuardAfterStart once the CPA
    services have been started and are healthy.

    The hook only reads. It runs <RepoRoot>\ops\catalog-identity-guard.ps1 in a
    child Windows PowerShell process and appends one block to -LogPath: a UTC
    timestamp, the exact command, the guard's exit code and the guard output
    verbatim. The log file and its directory are created when missing.

    The function never writes to the catalog, never starts or stops a service,
    and never throws because the guard reported a problem. It returns the
    guard's exit code: 0 healthy, 1 drift or blocked in-use records, 2
    precondition failed (including a missing guard script or a child process
    that could not be launched).

.PARAMETER RepoRoot
    Repository or installation root. The guard is expected under
    <RepoRoot>\ops\catalog-identity-guard.ps1.

.PARAMETER LogPath
    Log file to append the guard block to. Its directory is created when absent.

.PARAMETER ConfigPath
    Core config file passed to the guard. Default:
    <RepoRoot>\runtime\CPA-Core\config.yaml.

.EXAMPLE
    . .\ops\lib\CatalogGuardHook.ps1
    Invoke-CatalogGuardAfterStart -RepoRoot 'D:\WILL\AGENT\CPA' -LogPath 'D:\WILL\AGENT\CPA\ops\local-core-redeploy\deploy.log'

.NOTES
    PowerShell 5.1, no external modules.
#>

function Invoke-CatalogGuardAfterStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$LogPath,
        [string]$ConfigPath
    )

    $repoFull = [System.IO.Path]::GetFullPath($RepoRoot)
    if (-not $ConfigPath) {
        $ConfigPath = Join-Path $repoFull 'runtime\CPA-Core\config.yaml'
    }
    $configFull = [System.IO.Path]::GetFullPath($ConfigPath)
    $guardPath = Join-Path $repoFull 'ops\catalog-identity-guard.ps1'
    $logFull = [System.IO.Path]::GetFullPath($LogPath)

    $logDirectory = Split-Path -Parent $logFull
    if ($logDirectory -and -not [System.IO.Directory]::Exists($logDirectory)) {
        New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $appendBlock = {
        param([string[]]$Lines)
        $text = ($Lines -join [Environment]::NewLine) + [Environment]::NewLine
        [System.IO.File]::AppendAllText($logFull, $text, $utf8)
    }

    if (-not [System.IO.File]::Exists($guardPath)) {
        $missingStamp = [DateTime]::UtcNow.ToString('o')
        & $appendBlock @(
            "$missingStamp catalog identity guard after start",
            "$missingStamp command: (not run)",
            "$missingStamp exit code: 2",
            "$missingStamp guard script not found: $guardPath",
            "$missingStamp end catalog identity guard"
        )
        return 2
    }

    $powershellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not [System.IO.File]::Exists($powershellExe)) { $powershellExe = 'powershell.exe' }
    $arguments = '-NoProfile -File "{0}" -ConfigPath "{1}"' -f $guardPath, $configFull

    $startedStamp = [DateTime]::UtcNow.ToString('o')
    $guardExit = 2
    $guardOutput = ''
    $launchFailure = $null
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $powershellExe
        $startInfo.Arguments = $arguments
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($startInfo)
        try {
            $process.StandardInput.Close()
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            $guardExit = $process.ExitCode
            $guardOutput = [string]$stdout.Result + [string]$stderr.Result
        }
        finally {
            $process.Dispose()
        }
    }
    catch {
        $launchFailure = $_.Exception.Message
        $guardExit = 2
    }

    $lines = New-Object 'System.Collections.Generic.List[string]'
    [void]$lines.Add("$startedStamp catalog identity guard after start")
    [void]$lines.Add("$startedStamp command: `"$powershellExe`" $arguments")
    [void]$lines.Add("$startedStamp exit code: $guardExit")
    if ($launchFailure) {
        [void]$lines.Add("$startedStamp launch failed: $launchFailure")
    }
    [void]$lines.Add("$startedStamp output:")
    if ($guardOutput) {
        foreach ($line in ($guardOutput.TrimEnd() -split "`r?`n")) {
            [void]$lines.Add($line)
        }
    }
    [void]$lines.Add("$([DateTime]::UtcNow.ToString('o')) end catalog identity guard")
    & $appendBlock $lines.ToArray()

    return $guardExit
}
