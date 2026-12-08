<#
.SYNOPSIS
    Checks a Windows service and starts or restarts it if it is stopped, paused or hung.

.DESCRIPTION
    Restart-StuckService fixes the classic "service has stopped / is stuck in Stopping" ticket.

    It looks at the current state of the service and picks the right action:

      Running            -> nothing to do (unless -Force is used, then it is restarted)
      Stopped            -> start it
      Paused             -> restart it
      StartPending,
      StopPending, etc.  -> wait for it to settle. If it is still pending after
                            -TimeoutSeconds it is treated as hung: its process is stopped
                            and the service is started again.

    Before killing a hung service process, the script checks that the process does not host
    other services (for example a shared svchost.exe). If it does, the script refuses and
    exits with 1, because killing it would take the other services down too.

    Finally it confirms the service is Running. All steps are logged to a file in TEMP.

    Exit codes: 0 = service is running, 1 = failure.

.PARAMETER ServiceName
    The service name (not the display name), for example 'Spooler'. Wildcards are not allowed,
    so the script always acts on exactly one service.

.PARAMETER TimeoutSeconds
    How long to wait for the service to reach the expected state. 5 to 600 seconds. Default: 60.

.PARAMETER Force
    Restart the service even if it is already running.

.EXAMPLE
    .\Restart-StuckService.ps1 -ServiceName Spooler -WhatIf

    Shows what would be done to the Print Spooler service without changing anything.

.EXAMPLE
    .\Restart-StuckService.ps1 -ServiceName Spooler

    Starts the Print Spooler if it is stopped, fixes it if it is hung, and confirms it is running.

.EXAMPLE
    .\Restart-StuckService.ps1 -ServiceName wuauserv -Force -TimeoutSeconds 120

    Restarts Windows Update even though it is running, waiting up to 2 minutes.

.NOTES
    Must be run as Administrator (or SYSTEM) to control services.
    Log file: <TEMP>\Restart-StuckService_<yyyyMMdd>.log
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    # No quotes, slashes or wildcards: protects the WMI filter and guarantees a single service.
    [ValidatePattern('^[^''"\\/*?\[\]]{1,256}$')]
    [string]$ServiceName,

    [ValidateRange(5, 600)]
    [int]$TimeoutSeconds = 60,

    [switch]$Force
)

#region Helper functions

function Get-TempFolder {
    <#
    .SYNOPSIS
        Returns the TEMP folder for the account running the script.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($env:TEMP) { return $env:TEMP }
    return [System.IO.Path]::GetTempPath()
}

function Write-LogEntry {
    <#
    .SYNOPSIS
        Writes a timestamped message to the log file and a readable line to the console.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet('INFO', 'SUCCESS', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message

    if ($script:LogFile) {
        try {
            Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 -WhatIf:$false -ErrorAction Stop
        }
        catch {
            Write-Verbose "Could not write to log file '$script:LogFile': $($_.Exception.Message)"
        }
    }

    switch ($Level) {
        'WARN'  { Write-Warning $Message }
        'ERROR' { $Host.UI.WriteErrorLine($line) }
        default { Write-Information -MessageData $line -InformationAction Continue }
    }
}

function Wait-ServiceStatus {
    <#
    .SYNOPSIS
        Polls a service once a second until it reaches one of the wanted states.
        Returns $true if it did, $false if the timeout ran out.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [string[]]$Status,

        [ValidateRange(1, 600)]
        [int]$TimeoutSeconds = 60
    )

    for ($i = 0; $i -le $TimeoutSeconds; $i++) {
        $current = [string](Get-Service -Name $Name -ErrorAction Stop).Status
        if ($Status -contains $current) { return $true }
        if ($i -lt $TimeoutSeconds) { Start-Sleep -Seconds 1 }
    }
    return $false
}

function Stop-HungServiceProcess {
    <#
    .SYNOPSIS
        Force-stops the process behind a hung service, but only if no other service shares it.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'" -ErrorAction Stop
    $processId = [int]$service.ProcessId
    if ($processId -le 0) {
        throw "Service '$Name' has no running process to stop."
    }

    # A shared host (for example svchost.exe) runs several services. Killing it would stop all of them.
    $shared = @(Get-CimInstance -ClassName Win32_Service -Filter "ProcessId=$processId" -ErrorAction Stop)
    if ($shared.Count -gt 1) {
        $names = ($shared | Select-Object -ExpandProperty Name) -join ', '
        throw "Process $processId also hosts other services ($names). Not stopping it, because that would stop them too."
    }

    if ($PSCmdlet.ShouldProcess("Process $processId of service '$Name'", 'Force stop')) {
        Write-LogEntry "Force-stopping hung process $processId of service '$Name'." -Level WARN
        Stop-Process -Id $processId -Force -ErrorAction Stop
    }
}

function Invoke-Main {
    <#
    .SYNOPSIS
        Checks the service, fixes it if needed and returns the exit code (0 = success, 1 = failure).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [string]$ServiceName,

        [ValidateRange(5, 600)]
        [int]$TimeoutSeconds = 60,

        [switch]$Force
    )

    $ErrorActionPreference = 'Stop'

    try {
        Write-LogEntry "===== Service check for '$ServiceName' started on '$env:COMPUTERNAME' ====="

        try {
            $service = Get-Service -Name $ServiceName -ErrorAction Stop
        }
        catch {
            Write-LogEntry "Service '$ServiceName' was not found on this computer." -Level ERROR
            return 1
        }

        $status = [string]$service.Status
        Write-LogEntry "Current status: $status. Start type: $($service.StartType)."

        if ([string]$service.StartType -eq 'Disabled') {
            Write-LogEntry "Service '$ServiceName' is disabled. Enable it first; the script will not override that." -Level ERROR
            return 1
        }

        # Work out what needs doing.
        $action = switch ($status) {
            'Running' { if ($Force) { 'Restart' } else { 'None' } }
            'Stopped' { 'Start' }
            'Paused'  { 'Restart' }
            default   { 'Pending' }   # StartPending, StopPending, ContinuePending, PausePending
        }

        if ($action -eq 'None') {
            Write-LogEntry "Service '$ServiceName' is already running. No action needed." -Level SUCCESS
            return 0
        }

        if ($action -eq 'Pending') {
            Write-LogEntry "Service is in '$status'. Waiting up to $TimeoutSeconds s for it to settle." -Level WARN
            if (Wait-ServiceStatus -Name $ServiceName -Status 'Running', 'Stopped' -TimeoutSeconds $TimeoutSeconds) {
                $status = [string](Get-Service -Name $ServiceName).Status
                if ($status -eq 'Running') {
                    Write-LogEntry "Service '$ServiceName' finished starting by itself. No action needed." -Level SUCCESS
                    return 0
                }
                $action = 'Start'
            }
            else {
                Write-LogEntry "Service is still '$status' after $TimeoutSeconds s. Treating it as hung." -Level WARN
                $action = 'KillAndStart'
            }
        }

        $description = @{
            Start        = 'Start service'
            Restart      = 'Restart service'
            KillAndStart = 'Stop hung process and start service'
        }[$action]

        if (-not $PSCmdlet.ShouldProcess($ServiceName, $description)) {
            Write-LogEntry "WhatIf: would '$description' for '$ServiceName'."
            return 0
        }

        switch ($action) {
            'Start' {
                Write-LogEntry "Starting service '$ServiceName'."
                Start-Service -Name $ServiceName -ErrorAction Stop
            }
            'Restart' {
                Write-LogEntry "Restarting service '$ServiceName' (dependent services are restarted too)."
                Restart-Service -Name $ServiceName -Force -ErrorAction Stop
            }
            'KillAndStart' {
                Stop-HungServiceProcess -Name $ServiceName
                $null = Wait-ServiceStatus -Name $ServiceName -Status 'Stopped' -TimeoutSeconds 15
                Write-LogEntry "Starting service '$ServiceName'."
                Start-Service -Name $ServiceName -ErrorAction Stop
            }
        }

        # Confirm the fix worked.
        if (Wait-ServiceStatus -Name $ServiceName -Status 'Running' -TimeoutSeconds $TimeoutSeconds) {
            Write-LogEntry "Service '$ServiceName' is running." -Level SUCCESS
            return 0
        }

        $final = [string](Get-Service -Name $ServiceName).Status
        Write-LogEntry "Service '$ServiceName' did not reach Running within $TimeoutSeconds s (status: $final)." -Level ERROR
        return 1
    }
    catch {
        Write-LogEntry "Service check for '$ServiceName' failed: $($_.Exception.Message)" -Level ERROR
        return 1
    }
}

#endregion

# Run only when the script is executed, not when it is dot-sourced by the Pester tests.
if ($MyInvocation.InvocationName -ne '.') {
    $script:LogFile = Join-Path -Path (Get-TempFolder) -ChildPath ('Restart-StuckService_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    $exitCode = Invoke-Main -ServiceName $ServiceName -TimeoutSeconds $TimeoutSeconds -Force:$Force
    exit $exitCode
}
