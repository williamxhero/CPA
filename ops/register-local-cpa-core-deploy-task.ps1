[CmdletBinding()]
param(
    [string]$Root = 'D:\WILL\AGENT\CPA',
    [string]$TaskName = 'CPA-Local-Core-Deploy'
)

$ErrorActionPreference = 'Stop'
$rootPath = [IO.Path]::GetFullPath($Root)
$runner = Join-Path $rootPath 'ops\run-local-cpa-core-deploy-task.ps1'
$launcher = Join-Path $rootPath 'ops\run-local-cpa-core-deploy-task.vbs'
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this registration script from an elevated PowerShell.'
}
foreach ($file in $runner, $launcher, $wscript) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Task launcher file missing: $file" }
}

$action = New-ScheduledTaskAction -Execute $wscript -Argument (
    '//B //Nologo "' + $launcher + '" "' + $runner + '" "' + $rootPath + '"'
)
$taskPrincipal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 20)
$definition = New-ScheduledTask -Action $action -Principal $taskPrincipal -Settings $settings -Description 'Deploy the local CPA-Core build with automatic rollback and health verification.'
Register-ScheduledTask -TaskName $TaskName -InputObject $definition -Force | Out-Null

$registered = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
[pscustomobject]@{
    taskName = $registered.TaskName
    state = [string]$registered.State
    runLevel = [string]$registered.Principal.RunLevel
    user = [string]$registered.Principal.UserId
    runner = $runner
    launcher = $launcher
}
