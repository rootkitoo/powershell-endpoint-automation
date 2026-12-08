<#
.SYNOPSIS
    Closes Microsoft Teams and clears its cache folders for classic Teams and new Teams.

.DESCRIPTION
    Clear-TeamsCache fixes common Teams problems such as not loading, blank screens, old
    profile pictures, sign-in loops or high memory use, by clearing Teams' local cache.

    It:
      1. Checks it is running as the signed-in user (the cache lives in the user's profile).
      2. Closes classic Teams (Teams.exe) and new Teams (ms-teams.exe), but only processes in
         the current user's session, so other users on a shared or RDS machine are not affected.
      3. Clears the cache folders:
           Classic Teams: selected cache folders under %APPDATA%\Microsoft\Teams
                          (settings such as desktop-config.json are kept)
           New Teams:     %LOCALAPPDATA%\Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams
      4. Reports each folder it found and how many MB were cleared.

    Items that are locked are skipped and counted. Teams rebuilds the cache the next time it
    starts, so the first launch afterwards can be a little slower.

    Exit codes: 0 = success (including "no Teams cache found"), 1 = failure.

.PARAMETER TeamsVersion
    Which Teams to clean: 'All' (default), 'Classic' or 'New'.

.EXAMPLE
    .\Clear-TeamsCache.ps1 -WhatIf

    Shows which Teams processes would be closed and which cache folders would be cleared.

.EXAMPLE
    .\Clear-TeamsCache.ps1

    Closes Teams and clears the cache for both classic and new Teams.

.EXAMPLE
    .\Clear-TeamsCache.ps1 -TeamsVersion New

    Only clears the cache of the new Teams client.

.NOTES
    Run as the affected user, not as SYSTEM or another admin account.
    Log file: <TEMP>\Clear-TeamsCache_<yyyyMMdd>.log
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('All', 'Classic', 'New')]
    [string]$TeamsVersion = 'All'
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
        return $false   # Not on Windows, so it cannot be SYSTEM.
    }
}

function Get-TeamsCacheTarget {
    <#
    .SYNOPSIS
        Returns the Teams cache folders to clear, as objects with Version and Path.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('All', 'Classic', 'New')]
        [string]$TeamsVersion = 'All'
    )

    if ($TeamsVersion -in 'All', 'Classic' -and $env:APPDATA) {
        $classicRoot = Join-Path -Path $env:APPDATA -ChildPath 'Microsoft\Teams'
        # Cache folders only. Settings files in the root folder are left alone.
        $classicFolders = 'application cache\cache', 'blob_storage', 'Cache', 'Code Cache',
        'databases', 'GPUCache', 'IndexedDB', 'Local Storage', 'tmp'
        foreach ($folder in $classicFolders) {
            [pscustomobject]@{ Version = 'Classic'; Path = (Join-Path -Path $classicRoot -ChildPath $folder) }
        }
    }

    if ($TeamsVersion -in 'All', 'New' -and $env:LOCALAPPDATA) {
        [pscustomobject]@{
            Version = 'New'
            Path    = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams'
        }
    }
}

function Stop-TeamsProcess {
    <#
    .SYNOPSIS
        Closes classic and new Teams processes in the current user's session.
        Returns the number of processes that were stopped.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [ValidateSet('All', 'Classic', 'New')]
        [string]$TeamsVersion = 'All'
    )

    $names = switch ($TeamsVersion) {
        'Classic' { 'Teams' }
        'New'     { 'ms-teams' }
        default   { 'Teams', 'ms-teams' }
    }

    $mySession = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    $processes = @(Get-Process -Name $names -ErrorAction SilentlyContinue |
            Where-Object { $_.SessionId -eq $mySession })

    if ($processes.Count -eq 0) {
        Write-LogEntry 'Teams is not running.'
        return 0
    }

    $stopped = 0
    foreach ($process in $processes) {
        if ($PSCmdlet.ShouldProcess("$($process.Name) (PID $($process.Id))", 'Close')) {
            try {
                Stop-Process -Id $process.Id -Force -ErrorAction Stop
                $stopped++
            }
            catch {
                Write-LogEntry "Could not close $($process.Name) (PID $($process.Id)): $($_.Exception.Message)" -Level WARN
            }
        }
    }

    if ($stopped -gt 0) {
        # Give Teams a moment to exit and release its files.
        Wait-Process -Id $processes.Id -Timeout 15 -ErrorAction SilentlyContinue
        Write-LogEntry "Closed $stopped Teams process(es)."
    }
    return $stopped
}

function Clear-CacheFolder {
    <#
    .SYNOPSIS
        Deletes everything inside a cache folder (keeping the folder itself).
    .OUTPUTS
        A summary object: Path, Found, MBCleared, ItemsSkipped.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    $result = [pscustomobject]@{ Path = $Path; Found = $false; MBCleared = 0; ItemsSkipped = 0 }

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        return $result
    }
    $result.Found = $true

    $bytes = [double](Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum).Sum
    $sizeMB = [math]::Round($bytes / 1MB, 2)

    if (-not $PSCmdlet.ShouldProcess($Path, "Clear cache ($sizeMB MB)")) {
        return $result
    }

    foreach ($item in Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue) {
        try {
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
        }
        catch {
            $result.ItemsSkipped++
            Write-Verbose "Skipped $($item.FullName): $($_.Exception.Message)"
        }
    }

    # Measure again so the report only counts what was really removed.
    $bytesLeft = [double](Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum).Sum
    $result.MBCleared = [math]::Max([double]0, [math]::Round(($bytes - $bytesLeft) / 1MB, 2))
    return $result
}

function Invoke-Main {
    <#
    .SYNOPSIS
        Closes Teams, clears the cache and returns the exit code (0 = success, 1 = failure).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [ValidateSet('All', 'Classic', 'New')]
        [string]$TeamsVersion = 'All'
    )

    $ErrorActionPreference = 'Stop'

    try {
        Write-LogEntry "===== Teams cache cleanup ($TeamsVersion) started for '$env:USERNAME' on '$env:COMPUTERNAME' ====="

        if (Test-IsSystemAccount) {
            Write-LogEntry 'Running as SYSTEM. The Teams cache is in the user profile, so run this as the signed-in user.' -Level ERROR
            return 1
        }

        $null = Stop-TeamsProcess -TeamsVersion $TeamsVersion

        $results = foreach ($target in Get-TeamsCacheTarget -TeamsVersion $TeamsVersion) {
            $r = Clear-CacheFolder -Path $target.Path
            $r | Add-Member -NotePropertyName Version -NotePropertyValue $target.Version -PassThru
        }
        $found = @($results | Where-Object Found)

        if ($found.Count -eq 0) {
            Write-LogEntry 'No Teams cache folders were found for this user. Nothing to clear.' -Level SUCCESS
            return 0
        }

        foreach ($r in $found) {
            $note = if ($r.ItemsSkipped) { ", $($r.ItemsSkipped) item(s) skipped (in use)" } else { '' }
            Write-LogEntry ('[{0}] {1}: cleared {2} MB{3}' -f $r.Version, $r.Path, $r.MBCleared, $note)
        }

        $totalMB = [math]::Round([double]($found | Measure-Object -Property MBCleared -Sum).Sum, 2)
        $skipped = [int]($found | Measure-Object -Property ItemsSkipped -Sum).Sum
        if ($skipped -gt 0) {
            Write-LogEntry "$skipped item(s) were in use and skipped. Make sure Teams is fully closed and run again." -Level WARN
        }
        Write-LogEntry "Teams cache cleared: $($found.Count) folder(s), $totalMB MB. Start Teams again to rebuild the cache." -Level SUCCESS
        return 0
    }
    catch {
        Write-LogEntry "Teams cache cleanup failed: $($_.Exception.Message)" -Level ERROR
        return 1
    }
}

#endregion

# Run only when the script is executed, not when it is dot-sourced by the Pester tests.
if ($MyInvocation.InvocationName -ne '.') {
    $script:LogFile = Join-Path -Path (Get-TempFolder) -ChildPath ('Clear-TeamsCache_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    $exitCode = Invoke-Main -TeamsVersion $TeamsVersion
    exit $exitCode
}
