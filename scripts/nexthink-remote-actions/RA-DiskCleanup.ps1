<#
.SYNOPSIS
    Remote Action: frees disk space by clearing Windows temp, every user's temp folder and the Recycle Bin.

.DESCRIPTION
    A self-healing disk cleanup written in the style of a Nexthink Remote Action script:

      - Inputs come in as script parameters. They are strings, because remote action tools pass
        parameter values as text. The script converts and validates them itself, so a bad
        value is logged and reported as a clean failure instead of a PowerShell parse error.
      - Designed to run silently as SYSTEM on the endpoint. No prompts, no user interaction.
      - Results are reported as named outputs (FreedMB, FilesDeleted, FilesSkipped, Message)
        through Write-RemoteActionOutput, which is a clearly marked PLACEHOLDER. See the README
        section "Nexthink output placeholders" for how to wire it up.
      - Exit code 0 = success, 1 = failure, so the execution status is right in the console.

    What it cleans:
      - <windir>\Temp
      - <profile>\AppData\Local\Temp for every non-system user profile (CleanUserProfiles)
      - The contents of each folder in <SystemDrive>\$Recycle.Bin (EmptyRecycleBin)

    Files that are in use or access-denied are skipped and counted. This script is
    self-contained on purpose: remote action platforms run one script file, with no modules.

.PARAMETER MinimumFileAgeDays
    Text input. Only delete temp files last modified more than this many days ago. '0' to '3650'.
    Default: '1'. (Recycle Bin items are always removed when EmptyRecycleBin is 'true'.)

.PARAMETER CleanUserProfiles
    Text input. 'true' to also clean the temp folder of every user profile. Default: 'true'.

.PARAMETER EmptyRecycleBin
    Text input. 'true' to empty the Recycle Bin for all users. Default: 'true'.

.EXAMPLE
    .\RA-DiskCleanup.ps1 -WhatIf

    Local test: shows what would be deleted, without deleting anything.

.EXAMPLE
    .\RA-DiskCleanup.ps1 -MinimumFileAgeDays '7' -CleanUserProfiles 'true' -EmptyRecycleBin 'false'

    Cleans temp files older than 7 days for Windows and all users, and leaves the Recycle Bin alone.

.EXAMPLE
    PsExec.exe -s powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RA-DiskCleanup.ps1

    Local test as SYSTEM (with Sysinternals PsExec), the same account the remote action runs as.

.NOTES
    Log file: <TEMP>\RA-DiskCleanup_<yyyyMMdd>.log  (as SYSTEM, <TEMP> is <windir>\Temp)
    Outputs: FreedMB, FilesDeleted, FilesSkipped, Message.
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$MinimumFileAgeDays = '1',

    [string]$CleanUserProfiles = 'true',

    [string]$EmptyRecycleBin = 'true'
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

        To use the script as a real Nexthink Remote Action:
          1. Declare an output with the same name (FreedMB, FilesDeleted, ...) in the Remote
             Action configuration.
          2. Replace the placeholder comment below with the documented Nexthink call that sets
             an output of that name and type.
        Nothing else in the script needs to change, because every result goes through here.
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

function Test-IsSystemAccount {
    <#
    .SYNOPSIS
        Returns $true when the script runs as the LocalSystem account.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    try {
        return [System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
    }
    catch {
        return $false
    }
}

function Get-FreeSpaceMB {
    <#
    .SYNOPSIS
        Returns the free space, in MB, of a drive such as 'C:'.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z]:$')]
        [string]$Drive
    )

    $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$Drive'" -ErrorAction Stop
    if (-not $disk) { throw "Drive $Drive was not found." }
    return [math]::Round([double]$disk.FreeSpace / 1MB, 2)
}

function Get-TempCleanupTarget {
    <#
    .SYNOPSIS
        Returns the Windows temp folder and, optionally, the temp folder of every user profile.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [switch]$IncludeUserProfiles
    )

    $targets = [System.Collections.Generic.List[string]]::new()
    if ($env:windir) {
        $targets.Add((Join-Path -Path $env:windir -ChildPath 'Temp'))
    }

    if ($IncludeUserProfiles) {
        # Special=False leaves out the SYSTEM, LocalService and NetworkService profiles.
        $userProfiles = Get-CimInstance -ClassName Win32_UserProfile -Filter 'Special=False' -ErrorAction Stop
        foreach ($userProfile in $userProfiles) {
            if ($userProfile.LocalPath) {
                $targets.Add((Join-Path -Path $userProfile.LocalPath -ChildPath 'AppData\Local\Temp'))
            }
        }
    }
    return [string[]]($targets | Select-Object -Unique)
}

function Get-RecycleBinFolder {
    <#
    .SYNOPSIS
        Returns the per-user folders inside <SystemDrive>\$Recycle.Bin.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $root = Join-Path -Path $env:SystemDrive -ChildPath '$Recycle.Bin'
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    return [string[]](Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty FullName)
}

function Clear-FolderContent {
    <#
    .SYNOPSIS
        Deletes files older than a given age from a folder, skipping files that are in use.
    .OUTPUTS
        A summary object: Path, FilesFound, FilesDeleted, FilesSkipped, MBDeleted.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [ValidateRange(0, 3650)]
        [int]$MinimumFileAgeDays = 1
    )

    $result = [pscustomobject]@{ Path = $Path; FilesFound = 0; FilesDeleted = 0; FilesSkipped = 0; MBDeleted = 0 }

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        return $result
    }

    $cutoff = (Get-Date).AddDays(-$MinimumFileAgeDays)
    # desktop.ini is kept: Windows uses it to display special folders such as the Recycle Bin.
    $files = @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $cutoff -and $_.Name -ne 'desktop.ini' })
    $result.FilesFound = $files.Count

    if ($files.Count -eq 0 -or -not $PSCmdlet.ShouldProcess($Path, "Delete $($files.Count) file(s)")) {
        return $result
    }

    $bytesDeleted = 0
    foreach ($file in $files) {
        try {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
            $result.FilesDeleted++
            $bytesDeleted += $file.Length
        }
        catch {
            $result.FilesSkipped++
        }
    }

    Get-ChildItem -LiteralPath $Path -Directory -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.CreationTime -lt $cutoff } |
        Sort-Object -Property { $_.FullName.Length } -Descending |
        ForEach-Object {
            if (-not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
            }
        }

    $result.MBDeleted = [math]::Round($bytesDeleted / 1MB, 2)
    return $result
}

function Invoke-Main {
    <#
    .SYNOPSIS
        Validates the inputs, runs the cleanup, reports the outputs and returns the exit code.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [string]$MinimumFileAgeDays = '1',
        [string]$CleanUserProfiles = 'true',
        [string]$EmptyRecycleBin = 'true'
    )

    $ErrorActionPreference = 'Stop'
    $outputs = [ordered]@{ FreedMB = 0; FilesDeleted = 0; FilesSkipped = 0; Message = '' }

    try {
        Write-LogEntry "===== RA disk cleanup started on '$env:COMPUTERNAME' ====="

        # 1. Validate the inputs first, so a bad value fails fast with a clear message.
        $age = ConvertTo-IntegerInput -Name 'MinimumFileAgeDays' -Value $MinimumFileAgeDays -Minimum 0 -Maximum 3650
        $includeProfiles = ConvertTo-BooleanInput -Name 'CleanUserProfiles' -Value $CleanUserProfiles
        $includeRecycleBin = ConvertTo-BooleanInput -Name 'EmptyRecycleBin' -Value $EmptyRecycleBin
        Write-LogEntry "Inputs: MinimumFileAgeDays=$age, CleanUserProfiles=$includeProfiles, EmptyRecycleBin=$includeRecycleBin"

        if (-not (Test-IsSystemAccount)) {
            Write-LogEntry 'Not running as SYSTEM: other users'' folders may be skipped (access denied).' -Level WARN
        }

        $drive = $env:SystemDrive
        if (-not $drive) { throw 'The SystemDrive environment variable is not set.' }
        $freeBefore = Get-FreeSpaceMB -Drive $drive

        # 2. Clean the temp folders, then the Recycle Bin.
        $jobs = @(Get-TempCleanupTarget -IncludeUserProfiles:$includeProfiles | ForEach-Object { @{ Path = $_; Age = $age } })
        if ($includeRecycleBin) {
            $jobs += @(Get-RecycleBinFolder | ForEach-Object { @{ Path = $_; Age = 0 } })
        }

        foreach ($job in $jobs) {
            $r = Clear-FolderContent -Path $job.Path -MinimumFileAgeDays $job.Age
            $outputs.FilesDeleted += $r.FilesDeleted
            $outputs.FilesSkipped += $r.FilesSkipped
            if ($r.FilesFound) {
                Write-LogEntry "$($r.Path): deleted $($r.FilesDeleted), skipped $($r.FilesSkipped), $($r.MBDeleted) MB"
            }
        }

        # 3. Measure the result.
        $freeAfter = Get-FreeSpaceMB -Drive $drive
        $outputs.FreedMB = [math]::Max([double]0, [math]::Round($freeAfter - $freeBefore, 2))
        $outputs.Message = 'Freed {0} MB on {1}. Deleted {2} file(s), skipped {3} in use.' -f
        $outputs.FreedMB, $drive, $outputs.FilesDeleted, $outputs.FilesSkipped
        if ($WhatIfPreference) { $outputs.Message = "WhatIf: no files deleted. $($jobs.Count) folder(s) checked." }

        Write-LogEntry $outputs.Message -Level SUCCESS
        return 0
    }
    catch {
        $outputs.Message = "Disk cleanup failed: $($_.Exception.Message)"
        Write-LogEntry $outputs.Message -Level ERROR
        return 1
    }
    finally {
        # 4. Always report the outputs, on success and on failure.
        foreach ($name in $outputs.Keys) {
            Write-RemoteActionOutput -Name $name -Value $outputs[$name]
        }
    }
}

#endregion

# Run only when the script is executed, not when it is dot-sourced by the Pester tests.
if ($MyInvocation.InvocationName -ne '.') {
    $script:LogFile = Join-Path -Path (Get-TempFolder) -ChildPath ('RA-DiskCleanup_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    $exitCode = Invoke-Main -MinimumFileAgeDays $MinimumFileAgeDays -CleanUserProfiles $CleanUserProfiles -EmptyRecycleBin $EmptyRecycleBin
    exit $exitCode
}
