<#
.SYNOPSIS
    Remote Action: starts or restarts a Windows service that is stopped, paused or hung.

.DESCRIPTION
    A self-healing service fix written in the style of a Nexthink Remote Action script:

      - Inputs come in as text parameters and are validated inside the script, so a bad value
        is logged and reported as a clean failure.
      - Designed to run silently as SYSTEM. No prompts, no user interaction.
      - Results are reported as named outputs (StatusBefore, StatusAfter, ActionTaken, Message)
        through Write-RemoteActionOutput, which is a clearly marked PLACEHOLDER. See the README
        section "Nexthink output placeholders".
      - Exit code 0 = service is running, 1 = failure.

    Logic:
      Running  -> no action (unless RestartIfRunning is 'true')
      Stopped  -> start
      Paused   -> restart
      Pending  -> wait for it to settle; if it stays pending it is hung: stop its process
                  (only if no other service shares that process) and start it again.

    Safety: services that Windows cannot run without (RPC, DCOM, LSA, event log and others in
    $ProtectedServices) are refused, so a wrong input cannot break the device.

.PARAMETER ServiceName
    Text input. The service name (not the display name), for example 'Spooler'. Required.

.PARAMETER TimeoutSeconds
    Text input. Seconds to wait for the service to reach the expected state. '5' to '600'. Default: '60'.

.PARAMETER RestartIfRunning
    Text input. 'true' to restart the service even if it is already running. Default: 'false'.

.EXAMPLE
    .\RA-RestartService.ps1 -ServiceName 'Spooler' -WhatIf

    Local test: shows what would be done to the Print Spooler, without changing anything.

.EXAMPLE
    .\RA-RestartService.ps1 -ServiceName 'Spooler' -TimeoutSeconds '90'

    Starts or repairs the Print Spooler and waits up to 90 seconds for it to run.

.EXAMPLE
    PsExec.exe -s powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RA-RestartService.ps1 -ServiceName 'wuauserv' -RestartIfRunning 'true'

    Local test as SYSTEM (with Sysinternals PsExec): restarts Windows Update even if it is running.

.NOTES
    Log file: <TEMP>\RA-RestartService_<yyyyMMdd>.log  (as SYSTEM, <TEMP> is <windir>\Temp)
    Outputs: StatusBefore, StatusAfter, ActionTaken, Message.
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ServiceName = '',

    [string]$TimeoutSeconds = '60',

    [string]$RestartIfRunning = 'false'
)

# Services this remote action will never touch. Restarting them can crash or lock up Windows.
$ProtectedServices = @(
    'RpcSs', 'RpcEptMapper', 'DcomLaunch', 'LSM', 'SamSs', 'EventLog',
    'PlugPlay', 'Power', 'ProfSvc', 'Winmgmt', 'CryptSvc', 'BFE', 'mpssvc', 'WinDefend'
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

function Write-RemoteActionOutput {
    <#
    .SYNOPSIS
        PLACEHOLDER: reports one named result value back to the remote action platform.
    .DESCRIPTION
        A Nexthink Remote Action returns results by setting "output variables" with the
        helper that Nexthink provides to Remote Action scripts. That helper is not part of
        this public repository and is not invented here, so this function only logs the value.

        To use the script as a real Nexthink Remote Action, declare outputs with the same
        names in the Remote Action configuration and replace the placeholder comment below
        with the documented Nexthink call that sets an output of that name and type.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [AllowNull()]
        [object]$Value
    )

    Write-LogEntry "OUTPUT $Name = $Value"

    # >>> NEXTHINK OUTPUT PLACEHOLDER <<<
    # Set the Remote Action output variable named $Name to $Value here,
    # using the output helper documented by Nexthink for Remote Action scripts.
}

function ConvertTo-BooleanInput {
    <#
    .SYNOPSIS
        Converts a text input such as 'true', 'False', '1' or 'no' to a boolean, or throws a clear error.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [AllowEmptyString()]
        [string]$Value
    )

    switch ($Value.Trim().ToLowerInvariant()) {
        { $_ -in 'true', '1', 'yes' } { return $true }
        { $_ -in 'false', '0', 'no' } { return $false }
    }
    throw "Input '$Name' must be 'true' or 'false' but was '$Value'."
}

function ConvertTo-IntegerInput {
    <#
    .SYNOPSIS
        Converts a text input to a whole number within a range, or throws a clear error.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [AllowEmptyString()]
        [string]$Value,

        [int]$Minimum = 0,

        [int]$Maximum = [int]::MaxValue
    )

    $number = 0
    if (-not [int]::TryParse($Value.Trim(), [ref]$number) -or $number -lt $Minimum -or $number -gt $Maximum) {
        throw "Input '$Name' must be a whole number from $Minimum to $Maximum but was '$Value'."
    }
    return $number
}

function Test-ServiceNameInput {
    <#
    .SYNOPSIS
        Checks the ServiceName input: present, no wildcards or quotes, and not a protected service.
        Throws a clear error if it is not acceptable.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$Name,

        [string[]]$ProtectedServices = @()
    )

    if ([string]::IsNullOrWhiteSpace($Name)) {
        throw "Input 'ServiceName' is required."
    }
    if ($Name -notmatch '^[^''"\\/*?\[\]]{1,256}$') {
        throw "Input 'ServiceName' contains characters that are not allowed (quotes, slashes or wildcards): '$Name'."
    }
    if ($ProtectedServices -contains $Name) {
        throw "Service '$Name' is protected. This remote action does not restart core Windows services."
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
        Validates the inputs, fixes the service, reports the outputs and returns the exit code.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [string]$ServiceName = '',
        [string]$TimeoutSeconds = '60',
        [string]$RestartIfRunning = 'false',
        [string[]]$ProtectedServices = @()
    )

    $ErrorActionPreference = 'Stop'
    $outputs = [ordered]@{ StatusBefore = ''; StatusAfter = ''; ActionTaken = 'None'; Message = '' }

    try {
        Write-LogEntry "===== RA restart service '$ServiceName' started on '$env:COMPUTERNAME' ====="

        # 1. Validate the inputs.
        Test-ServiceNameInput -Name $ServiceName -ProtectedServices $ProtectedServices
        $timeout = ConvertTo-IntegerInput -Name 'TimeoutSeconds' -Value $TimeoutSeconds -Minimum 5 -Maximum 600
        $restartRunning = ConvertTo-BooleanInput -Name 'RestartIfRunning' -Value $RestartIfRunning

        # 2. Read the current state.
        $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if (-not $service) { throw "Service '$ServiceName' was not found on this device." }

        $outputs.StatusBefore = [string]$service.Status
        Write-LogEntry "Status before: $($outputs.StatusBefore). Start type: $($service.StartType)."
        if ([string]$service.StartType -eq 'Disabled') {
            throw "Service '$ServiceName' is disabled. The remote action does not override that."
        }

        # 3. Decide and act.
        $action = switch ($outputs.StatusBefore) {
            'Running' { if ($restartRunning) { 'Restart' } else { 'None' } }
            'Stopped' { 'Start' }
            'Paused'  { 'Restart' }
            default   { 'Pending' }
        }

        if ($action -eq 'Pending') {
            Write-LogEntry "Service is '$($outputs.StatusBefore)'. Waiting up to $timeout s for it to settle." -Level WARN
            if (Wait-ServiceStatus -Name $ServiceName -Status 'Running', 'Stopped' -TimeoutSeconds $timeout) {
                $action = if ([string](Get-Service -Name $ServiceName).Status -eq 'Running') { 'None' } else { 'Start' }
            }
            else {
                $action = 'KillAndStart'
            }
        }

        if ($action -ne 'None') {
            if ($PSCmdlet.ShouldProcess($ServiceName, "$action service")) {
                switch ($action) {
                    'Start' { Start-Service -Name $ServiceName -ErrorAction Stop }
                    'Restart' { Restart-Service -Name $ServiceName -Force -ErrorAction Stop }
                    'KillAndStart' {
                        Stop-HungServiceProcess -Name $ServiceName
                        $null = Wait-ServiceStatus -Name $ServiceName -Status 'Stopped' -TimeoutSeconds 15
                        Start-Service -Name $ServiceName -ErrorAction Stop
                    }
                }
                $outputs.ActionTaken = $action
            }
            else {
                $outputs.ActionTaken = "WhatIf: $action"
            }
        }

        # 4. Confirm the result.
        if ($WhatIfPreference) {
            $outputs.StatusAfter = $outputs.StatusBefore
            $outputs.Message = "WhatIf: would run '$action' on '$ServiceName'."
            Write-LogEntry $outputs.Message
            return 0
        }

        $running = Wait-ServiceStatus -Name $ServiceName -Status 'Running' -TimeoutSeconds $timeout
        $outputs.StatusAfter = [string](Get-Service -Name $ServiceName).Status

        if ($running) {
            $outputs.Message = "Service '$ServiceName' is running. Action: $($outputs.ActionTaken)."
            Write-LogEntry $outputs.Message -Level SUCCESS
            return 0
        }

        $outputs.Message = "Service '$ServiceName' did not reach Running within $timeout s (status: $($outputs.StatusAfter))."
        Write-LogEntry $outputs.Message -Level ERROR
        return 1
    }
    catch {
        $outputs.Message = "Restart service failed: $($_.Exception.Message)"
        Write-LogEntry $outputs.Message -Level ERROR
        return 1
    }
    finally {
        foreach ($name in $outputs.Keys) {
            Write-RemoteActionOutput -Name $name -Value $outputs[$name]
        }
    }
}

#endregion

# Run only when the script is executed, not when it is dot-sourced by the Pester tests.
if ($MyInvocation.InvocationName -ne '.') {
    $script:LogFile = Join-Path -Path (Get-TempFolder) -ChildPath ('RA-RestartService_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    $exitCode = Invoke-Main -ServiceName $ServiceName -TimeoutSeconds $TimeoutSeconds `
        -RestartIfRunning $RestartIfRunning -ProtectedServices $ProtectedServices
    exit $exitCode
}
