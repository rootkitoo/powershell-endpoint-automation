<#
.SYNOPSIS
    Lists installed software from the 32-bit and 64-bit uninstall registry keys and exports it to CSV.

.DESCRIPTION
    Get-InstalledSoftwareReport builds a software inventory the same way "Apps & features"
    does: by reading the Uninstall keys in the registry. This is fast and safe.
    (Win32_Product is avoided on purpose: querying it can trigger an MSI repair of every
    installed package.)

    Keys read:
      HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall               64-bit software
      HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall   32-bit software
      HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall               per-user installs (-IncludeCurrentUser)

    Entries without a display name, hidden system components and individual updates are
    left out, and duplicates are removed. Install dates stored as yyyyMMdd are converted
    to yyyy-MM-dd.

    The CSV has these columns: ComputerName, Name, Version, Publisher, InstallDate, Architecture.

    Exit codes: 0 = success (also when nothing matches -NameFilter), 1 = failure.

.PARAMETER OutputPath
    Folder for the CSV file. Created if it does not exist. Default: <TEMP>\SoftwareInventory

.PARAMETER NameFilter
    Only include software whose name matches this wildcard pattern, for example '*Office*'.
    Default: '*' (everything).

.PARAMETER IncludeCurrentUser
    Also include software installed only for the current user (HKCU).

.EXAMPLE
    .\Get-InstalledSoftwareReport.ps1 -WhatIf

    Reads the inventory and shows the count, but does not write the CSV file.

.EXAMPLE
    .\Get-InstalledSoftwareReport.ps1

    Exports all installed software to <TEMP>\SoftwareInventory.

.EXAMPLE
    .\Get-InstalledSoftwareReport.ps1 -NameFilter '*Java*' -IncludeCurrentUser -OutputPath "$env:PUBLIC\Reports"

    Finds every Java install, including per-user ones, and writes the CSV to Public\Reports.

.NOTES
    Runs without admin rights. Run it from 64-bit PowerShell: in 32-bit PowerShell on a 64-bit
    OS, Windows redirects the 64-bit key to the 32-bit one and 64-bit software is missed.
    Log file: <TEMP>\Get-InstalledSoftwareReport_<yyyyMMdd>.log
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [ValidateNotNullOrEmpty()]
    [string]$NameFilter = '*',

    [switch]$IncludeCurrentUser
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

function ConvertTo-InstallDate {
    <#
    .SYNOPSIS
        Turns a registry InstallDate such as '20240131' into '2024-01-31'.
        Values in any other format are returned unchanged; empty values return ''.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }

    $parsed = [datetime]::MinValue
    if ([datetime]::TryParseExact($Value.Trim(), 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed.ToString('yyyy-MM-dd')
    }
    return $Value.Trim()
}

function Get-UninstallKeyPath {
    <#
    .SYNOPSIS
        Returns the uninstall registry paths to read, each with its architecture label.
    #>
    [CmdletBinding()]
    param(
        [switch]$IncludeCurrentUser
    )

    $uninstall = 'Microsoft\Windows\CurrentVersion\Uninstall\*'
    [pscustomobject]@{ Architecture = '64-bit'; Path = "HKLM:\SOFTWARE\$uninstall" }
    [pscustomobject]@{ Architecture = '32-bit'; Path = "HKLM:\SOFTWARE\WOW6432Node\$uninstall" }
    if ($IncludeCurrentUser) {
        [pscustomobject]@{ Architecture = 'User'; Path = "HKCU:\SOFTWARE\$uninstall" }
    }
}

function Get-InstalledSoftware {
    <#
    .SYNOPSIS
        Reads the uninstall keys and returns clean software entries, sorted by name.
    #>
    [CmdletBinding()]
    param(
        [string]$NameFilter = '*',

        [switch]$IncludeCurrentUser
    )

    $computer = [System.Environment]::MachineName

    $entries = foreach ($key in Get-UninstallKeyPath -IncludeCurrentUser:$IncludeCurrentUser) {
        Get-ItemProperty -Path $key.Path -ErrorAction SilentlyContinue |
            Where-Object {
                $_.DisplayName -and                                # has a name people recognise
                $_.SystemComponent -ne 1 -and                      # not a hidden system component
                -not $_.ParentKeyName -and                         # not an update of another product
                $_.ReleaseType -notin 'Update', 'Hotfix', 'Security Update' -and
                $_.DisplayName -like $NameFilter
            } |
            ForEach-Object {
                [pscustomobject][ordered]@{
                    ComputerName = $computer
                    Name         = ([string]$_.DisplayName).Trim()
                    Version      = [string]$_.DisplayVersion
                    Publisher    = ([string]$_.Publisher).Trim()
                    InstallDate  = ConvertTo-InstallDate -Value $_.InstallDate
                    Architecture = $key.Architecture
                }
            }
    }

    # The same product can be registered more than once; keep one row per name/version/architecture.
    $entries | Sort-Object -Property Name, Version, Architecture -Unique
}

function Invoke-Main {
    <#
    .SYNOPSIS
        Builds the inventory, writes the CSV and returns the exit code (0 = success, 1 = failure).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [string]$OutputPath,

        [string]$NameFilter = '*',

        [switch]$IncludeCurrentUser
    )

    $ErrorActionPreference = 'Stop'

    try {
        Write-LogEntry "===== Installed software report started on '$([System.Environment]::MachineName)' (filter: '$NameFilter') ====="

        if ([System.Environment]::Is64BitOperatingSystem -and -not [System.Environment]::Is64BitProcess) {
            Write-LogEntry 'Running in 32-bit PowerShell on a 64-bit OS: 64-bit software will be missing. Use 64-bit PowerShell.' -Level WARN
        }

        $software = @(Get-InstalledSoftware -NameFilter $NameFilter -IncludeCurrentUser:$IncludeCurrentUser)

        if ($software.Count -eq 0) {
            Write-LogEntry "No installed software matched '$NameFilter'. No CSV written." -Level WARN
            return 0
        }

        $byArch = ($software | Group-Object -Property Architecture | ForEach-Object { "$($_.Name): $($_.Count)" }) -join ', '
        Write-LogEntry "Found $($software.Count) application(s) ($byArch)."

        if (-not (Test-Path -LiteralPath $OutputPath -PathType Container)) {
            if ($PSCmdlet.ShouldProcess($OutputPath, 'Create report folder')) {
                $null = New-Item -Path $OutputPath -ItemType Directory -Force
            }
        }

        $csvPath = Join-Path -Path $OutputPath -ChildPath ('InstalledSoftware_{0}_{1}.csv' -f
            [System.Environment]::MachineName, (Get-Date -Format 'yyyyMMdd_HHmmss'))

        if ($PSCmdlet.ShouldProcess($csvPath, 'Export CSV report')) {
            $software | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
            Write-LogEntry "CSV report: $csvPath" -Level SUCCESS
        }
        return 0
    }
    catch {
        Write-LogEntry "Installed software report failed: $($_.Exception.Message)" -Level ERROR
        return 1
    }
}

#endregion

# Run only when the script is executed, not when it is dot-sourced by the Pester tests.
if ($MyInvocation.InvocationName -ne '.') {
    $script:LogFile = Join-Path -Path (Get-TempFolder) -ChildPath ('Get-InstalledSoftwareReport_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    if (-not $OutputPath) { $OutputPath = Join-Path -Path (Get-TempFolder) -ChildPath 'SoftwareInventory' }

    $exitCode = Invoke-Main -OutputPath $OutputPath -NameFilter $NameFilter -IncludeCurrentUser:$IncludeCurrentUser
    exit $exitCode
}
