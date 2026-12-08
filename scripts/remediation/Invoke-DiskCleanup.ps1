<#
.SYNOPSIS
    Frees disk space by clearing the user temp folder, the Windows temp folder and the Recycle Bin.

.DESCRIPTION
    Invoke-DiskCleanup is a safe, repeatable first-line fix for "low disk space" tickets.

    It:
      1. Records free space on the system drive before cleanup.
      2. Deletes files older than -MinimumFileAgeDays from the user temp and Windows temp folders.
         Files that are locked (in use) or access-denied are skipped and counted, never forced.
      3. Removes empty sub-folders left behind.
      4. Empties the Recycle Bin (unless -SkipRecycleBin is used).
      5. Records free space again and reports how many MB were freed.

    Every delete goes through ShouldProcess, so -WhatIf shows what would be removed without
    touching anything. All actions are written to a timestamped log file in the TEMP folder.

    Exit codes: 0 = success, 1 = failure (for Task Scheduler, Intune, Nexthink and other tools).

.PARAMETER MinimumFileAgeDays
    Only delete files that were last modified more than this many days ago.
    Protects files an application created moments ago. Default: 1. Use 0 to delete all files.

.PARAMETER SkipRecycleBin
    Do not empty the Recycle Bin.

.EXAMPLE
    .\Invoke-DiskCleanup.ps1 -WhatIf

    Shows which folders would be cleaned and how much space would be freed, without deleting anything.

.EXAMPLE
    .\Invoke-DiskCleanup.ps1 -MinimumFileAgeDays 7 -SkipRecycleBin

    Deletes temp files older than 7 days and leaves the Recycle Bin alone.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-DiskCleanup.ps1

    Typical command line for a Task Scheduler job. The exit code tells the scheduler if it worked.

.NOTES
    Run as Administrator to clean the Windows temp folder fully. Without admin rights the script
    still cleans the user temp folder and skips files it cannot access.
    Log file: <TEMP>\Invoke-DiskCleanup_<yyyyMMdd>.log
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(0, 3650)]
    [int]$MinimumFileAgeDays = 1,

    [switch]$SkipRecycleBin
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
            # -WhatIf:$false so the log is still written when the script runs with -WhatIf.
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

function Get-CleanupTarget {
    <#
    .SYNOPSIS
        Returns the list of folders to clean: user temp and Windows temp (duplicates removed).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $targets = [System.Collections.Generic.List[string]]::new()
    $targets.Add((Get-TempFolder).TrimEnd('\', '/'))

    if ($env:windir) {
        $targets.Add((Join-Path -Path $env:windir -ChildPath 'Temp'))
    }

    # When the script runs as SYSTEM, the user temp folder IS the Windows temp folder.
    return [string[]]($targets | Select-Object -Unique)
}

function Clear-FolderContent {
    <#
    .SYNOPSIS
        Deletes files older than a given age from a folder, skipping files that are in use.
    .OUTPUTS
        A summary object: Path, FilesFound, FilesDeleted, FilesSkipped, MBFound, MBDeleted.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [ValidateRange(0, 3650)]
        [int]$MinimumFileAgeDays = 1
    )

    $result = [pscustomobject]@{
        Path         = $Path
        FilesFound   = 0
        FilesDeleted = 0
        FilesSkipped = 0
        MBFound      = 0
        MBDeleted    = 0
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        Write-LogEntry "Folder not found, skipping: $Path" -Level WARN
        return $result
    }

    $cutoff = (Get-Date).AddDays(-$MinimumFileAgeDays)
    $files = @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $cutoff })

    $bytesFound = [double]($files | Measure-Object -Property Length -Sum).Sum
    $result.FilesFound = $files.Count
    $result.MBFound = [math]::Round($bytesFound / 1MB, 2)

    if ($files.Count -eq 0) {
        Write-LogEntry "Nothing to delete in $Path"
        return $result
    }

    $action = "Delete $($files.Count) file(s) older than $MinimumFileAgeDays day(s), $($result.MBFound) MB"
    if (-not $PSCmdlet.ShouldProcess($Path, $action)) {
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
            # Locked (in use) or access denied: skip it and carry on with the next file.
            $result.FilesSkipped++
            Write-Verbose "Skipped $($file.FullName): $($_.Exception.Message)"
        }
    }

    # Remove sub-folders that are now empty, deepest first. Use CreationTime because
    # deleting files changes a folder's LastWriteTime.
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

function Clear-RecycleBinContent {
    <#
    .SYNOPSIS
        Empties the Recycle Bin. Returns $true if it was emptied.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param()

    if (-not (Get-Command -Name Clear-RecycleBin -ErrorAction SilentlyContinue)) {
        Write-LogEntry 'Clear-RecycleBin is not available on this system, skipping the Recycle Bin.' -Level WARN
        return $false
    }

    if (-not $PSCmdlet.ShouldProcess('Recycle Bin (all drives)', 'Empty')) {
        return $false
    }

    try {
        Clear-RecycleBin -Force -ErrorAction Stop
        Write-LogEntry 'Recycle Bin emptied.' -Level SUCCESS
        return $true
    }
    catch {
        # An already-empty bin can raise an error on some Windows builds. Not worth failing for.
        Write-LogEntry "Could not empty the Recycle Bin: $($_.Exception.Message)" -Level WARN
        return $false
    }
}

function Invoke-Main {
    <#
    .SYNOPSIS
        Runs the full cleanup and returns the exit code (0 = success, 1 = failure).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [ValidateRange(0, 3650)]
        [int]$MinimumFileAgeDays = 1,

        [switch]$SkipRecycleBin
    )

    $ErrorActionPreference = 'Stop'

    try {
        Write-LogEntry "===== Disk cleanup started on '$env:COMPUTERNAME' as '$env:USERNAME' ====="
        if ($WhatIfPreference) { Write-LogEntry 'WhatIf mode: nothing will be deleted.' }

        $drive = $env:SystemDrive
        if (-not $drive) { throw 'The SystemDrive environment variable is not set.' }

        $freeBefore = Get-FreeSpaceMB -Drive $drive
        Write-LogEntry ("Free space on {0} before cleanup: {1:N0} MB" -f $drive, $freeBefore)

        $totals = @{ Found = 0; Deleted = 0; Skipped = 0 }
        foreach ($folder in Get-CleanupTarget) {
            $r = Clear-FolderContent -Path $folder -MinimumFileAgeDays $MinimumFileAgeDays
            $totals.Found += $r.FilesFound
            $totals.Deleted += $r.FilesDeleted
            $totals.Skipped += $r.FilesSkipped
            Write-LogEntry ('{0}: found {1} file(s) ({2} MB), deleted {3}, skipped {4} (in use or no access)' -f
                $r.Path, $r.FilesFound, $r.MBFound, $r.FilesDeleted, $r.FilesSkipped)
        }

        if ($SkipRecycleBin) {
            Write-LogEntry 'Recycle Bin skipped (-SkipRecycleBin).'
        }
        else {
            $null = Clear-RecycleBinContent
        }

        $freeAfter = Get-FreeSpaceMB -Drive $drive
        # Other programs write to disk at the same time, so never report a negative number.
        $freedMB = [math]::Max([double]0, [math]::Round($freeAfter - $freeBefore, 2))

        Write-LogEntry ("Free space on {0} after cleanup: {1:N0} MB" -f $drive, $freeAfter)
        Write-LogEntry ("Freed {0:N2} MB. Files deleted: {1}, skipped: {2}." -f $freedMB, $totals.Deleted, $totals.Skipped) -Level SUCCESS
        Write-LogEntry "Log file: $script:LogFile"
        return 0
    }
    catch {
        Write-LogEntry "Disk cleanup failed: $($_.Exception.Message)" -Level ERROR
        return 1
    }
}

#endregion

# Run only when the script is executed, not when it is dot-sourced (dot-sourcing is how the
# Pester tests load the functions above without running the cleanup).
if ($MyInvocation.InvocationName -ne '.') {
    $script:LogFile = Join-Path -Path (Get-TempFolder) -ChildPath ('Invoke-DiskCleanup_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    $exitCode = Invoke-Main -MinimumFileAgeDays $MinimumFileAgeDays -SkipRecycleBin:$SkipRecycleBin
    exit $exitCode
}
