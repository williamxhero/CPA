<#
.SYNOPSIS
    Service start/stop, listener draining and readiness polling for the local
    CPA stack.

.DESCRIPTION
    Dot-source this file. PowerShell 5.1 only; no external modules.

    The service set and the ordering rules mirror ops\deploy-local-cpa-stack.ps1
    exactly, because a maintenance window that stops the stack must bring it
    back into the same shape the deploy tool expects:

        stop  LocalCPAManagerPlus -> CPAUsageKeeper -> LocalCPA
        start LocalCPA -> CPAUsageKeeper -> LocalCPAManagerPlus

    Keeper has to be up before Manager: an incomplete restart that leaves it
    stopped makes OpenCode / common quota refresh surface as
    common_refresh_unavailable in the panel. After a stop the listeners on
    8317, 8318 and 18317 must be gone before anything touches the catalog,
    because SCM reports a service stopped before its process has released the
    socket. After a start the same endpoints must answer.

    Every function is defined only when the caller has not already defined a
    command with the same name, so a test can dot-source this file after
    defining its own stubs (the pattern Test-CatalogServiceRunning already
    uses) and keep them. Nothing here runs at import time: importing this file
    has no side effects.
#>

if (-not (Get-Command -Name 'Get-CpaStackServiceNames' -ErrorAction SilentlyContinue)) {
    function Get-CpaStackServiceNames {
        <#
        .SYNOPSIS
            The three services that make up the local CPA stack, in start order.
        #>
        [CmdletBinding()]
        param()

        return @('LocalCPA', 'CPAUsageKeeper', 'LocalCPAManagerPlus')
    }
}

if (-not (Get-Command -Name 'Get-CpaStackServiceOrder' -ErrorAction SilentlyContinue)) {
    function Get-CpaStackServiceOrder {
        <#
        .SYNOPSIS
            Service names in the order they must be started or stopped.
        .DESCRIPTION
            Start order is Core, Keeper, Manager; stop order is the reverse.
        #>
        [CmdletBinding()]
        param([ValidateSet('start', 'stop')][string]$Action = 'start')

        $names = @(Get-CpaStackServiceNames)
        if ($Action -eq 'start') { return $names }

        $reversed = @($names)
        [array]::Reverse($reversed)
        return $reversed
    }
}

if (-not (Get-Command -Name 'Get-CpaStackListenerPorts' -ErrorAction SilentlyContinue)) {
    function Get-CpaStackListenerPorts {
        <#
        .SYNOPSIS
            Which of the given ports still have a bound LISTENING socket.
        .DESCRIPTION
            SCM reports a service stopped before its process has released the
            socket, and the TCP CIM provider can hand back rows whose State has
            no name, so netstat's LISTENING rows are read instead: only a bound
            socket counts as a live listener.
        #>
        [CmdletBinding()]
        param([int[]]$Ports = @(8317, 8318, 18317))

        $found = @()
        foreach ($line in @(netstat.exe -ano -p tcp)) {
            if ($line -notmatch 'LISTENING') { continue }
            $fields = $line.Trim() -split '\s+'
            if ($fields.Length -lt 4) { continue }
            $local = $fields[1]
            $separator = $local.LastIndexOf(':')
            if ($separator -lt 0) { continue }
            $port = 0
            if (-not [int]::TryParse($local.Substring($separator + 1), [ref]$port)) { continue }
            if ($Ports -contains $port) { $found += $port }
        }

        return @($found | Sort-Object -Unique)
    }
}

if (-not (Get-Command -Name 'Get-CpaStackServiceState' -ErrorAction SilentlyContinue)) {
    function Get-CpaStackServiceState {
        <#
        .SYNOPSIS
            Name of the service status ('Running', 'Stopped', ...) or
            'NotInstalled' when the SCM has no such service.
        #>
        [CmdletBinding()]
        param([Parameter(Mandatory = $true)][string]$Name)

        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) { return 'NotInstalled' }
        return [string]$service.Status
    }
}

if (-not (Get-Command -Name 'Stop-CpaStackService' -ErrorAction SilentlyContinue)) {
    function Stop-CpaStackService {
        <#
        .SYNOPSIS
            Stop one service by name and wait until the SCM reports it stopped.
        .DESCRIPTION
            Idempotent: a service already stopped is left alone. An unknown
            service name is an error, never a silent success.
        #>
        [CmdletBinding()]
        param([Parameter(Mandatory = $true)][string]$Name)

        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) { throw "service not found: $Name" }
        if ($service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped) { return 'Stopped' }

        Stop-Service -Name $Name -Force -ErrorAction Stop
        $service = Get-Service -Name $Name
        $service.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(30))
        return 'Stopped'
    }
}

if (-not (Get-Command -Name 'Start-CpaStackService' -ErrorAction SilentlyContinue)) {
    function Start-CpaStackService {
        <#
        .SYNOPSIS
            Start one service by name and wait until the SCM reports it running.
        .DESCRIPTION
            Idempotent: a service already running is left alone. An unknown
            service name is an error, never a silent success.
        #>
        [CmdletBinding()]
        param([Parameter(Mandatory = $true)][string]$Name)

        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) { throw "service not found: $Name" }
        if ($service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running) { return 'Running' }

        Start-Service -Name $Name -ErrorAction Stop
        $service = Get-Service -Name $Name
        $service.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(30))
        return 'Running'
    }
}

if (-not (Get-Command -Name 'Invoke-CpaStackServiceAction' -ErrorAction SilentlyContinue)) {
    function Invoke-CpaStackServiceAction {
        <#
        .SYNOPSIS
            Start or stop one service by name; returns the resulting status.
        #>
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)][string]$Name,
            [Parameter(Mandatory = $true)][ValidateSet('start', 'stop')][string]$Action
        )

        if ($Action -eq 'stop') { return (Stop-CpaStackService -Name $Name) }
        return (Start-CpaStackService -Name $Name)
    }
}

if (-not (Get-Command -Name 'Wait-CpaStackListenerDrain' -ErrorAction SilentlyContinue)) {
    function Wait-CpaStackListenerDrain {
        <#
        .SYNOPSIS
            Wait until no listener remains on the given ports.
        .OUTPUTS
            { Drained = $true/$false; Listening = @(port, ...) }
        #>
        [CmdletBinding()]
        param(
            [int[]]$Ports = @(8317, 8318, 18317),
            [int]$TimeoutSeconds = 30
        )

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        $listening = @(Get-CpaStackListenerPorts -Ports $Ports)
        while ($listening.Count -gt 0 -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 500
            $listening = @(Get-CpaStackListenerPorts -Ports $Ports)
        }

        return [pscustomobject]@{
            Drained   = ($listening.Count -eq 0)
            Listening = $listening
        }
    }
}

if (-not (Get-Command -Name 'Get-CpaStackReadinessChecks' -ErrorAction SilentlyContinue)) {
    function Get-CpaStackReadinessChecks {
        <#
        .SYNOPSIS
            The readiness endpoints of the local CPA stack, with the service that
            owns each one.
        .DESCRIPTION
            Core serves the panel on 8317, Keeper its readyz probe on 8318 and
            Manager its health probe on 18317. The Keeper probe is /readyz and
            the Manager probe is /health; they are not interchangeable.
        #>
        [CmdletBinding()]
        param()

        return @(
            [pscustomobject]@{ Name = 'LocalCPA'; Url = 'http://127.0.0.1:8317/management.html' },
            [pscustomobject]@{ Name = 'CPAUsageKeeper'; Url = 'http://127.0.0.1:8318/readyz' },
            [pscustomobject]@{ Name = 'LocalCPAManagerPlus'; Url = 'http://127.0.0.1:18317/health' }
        )
    }
}

if (-not (Get-Command -Name 'Test-CpaStackEndpointReady' -ErrorAction SilentlyContinue)) {
    function Test-CpaStackEndpointReady {
        <#
        .SYNOPSIS
            True when the URL answers with HTTP 200.
        #>
        [CmdletBinding()]
        param([Parameter(Mandatory = $true)][string]$Url)

        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5
            return ($response.StatusCode -eq 200)
        }
        catch {
            return $false
        }
    }
}

if (-not (Get-Command -Name 'Wait-CpaStackReadiness' -ErrorAction SilentlyContinue)) {
    function Wait-CpaStackReadiness {
        <#
        .SYNOPSIS
            Poll every readiness endpoint until all answer or the poll times out.
        .OUTPUTS
            { Ready = $true/$false; Failed = @(service name, ...) }
        #>
        [CmdletBinding()]
        param(
            [object[]]$Checks = $null,
            [int]$TimeoutSeconds = 90
        )

        if (-not $Checks) { $Checks = @(Get-CpaStackReadinessChecks) }

        $failed = @()
        foreach ($check in $Checks) {
            $ready = $false
            $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
            while (-not $ready -and (Get-Date) -lt $deadline) {
                if (Test-CpaStackEndpointReady -Url $check.Url) { $ready = $true; break }
                Start-Sleep -Seconds 2
            }
            if (-not $ready) { $failed += [string]$check.Name }
        }

        return [pscustomobject]@{
            Ready  = ($failed.Count -eq 0)
            Failed = $failed
        }
    }
}
