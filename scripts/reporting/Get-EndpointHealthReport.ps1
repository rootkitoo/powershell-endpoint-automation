<#
.SYNOPSIS
    Collects a health snapshot of a Windows endpoint and exports it to CSV and HTML.

.DESCRIPTION
    Get-EndpointHealthReport gathers the numbers a support engineer checks first on a
    "my laptop is slow" ticket:

      - CPU load (%)
      - Memory: total GB and % used
      - Free space (%) on every local fixed disk
      - Last boot time and uptime in days
      - Whether a reboot is pending (Windows Update, servicing stack, file renames)
      - Top 5 processes by memory use

    Each value is compared with a warning threshold. The overall status is 'Healthy' or
    'Attention', with a list of the issues found.

    Two files are written to -OutputPath:
      EndpointHealth_<COMPUTER>_<timestamp>.csv   one flat row, easy to merge from many devices
      EndpointHealth_<COMPUTER>_<timestamp>.html  a readable report to attach to a ticket

    Exit codes: 0 = report created, 1 = failure. The exit code says whether the script worked,
    not whether the device is healthy; use the Status column for that.

.PARAMETER OutputPath
    Folder for the CSV and HTML files. Created if it does not exist.
    Default: <TEMP>\EndpointHealth

.PARAMETER DiskFreeWarningPercent
    Flag a disk when its free space is below this percentage. 1 to 99. Default: 15.

.PARAMETER MemoryWarningPercent
    Flag memory when usage is above this percentage. 1 to 100. Default: 90.

.PARAMETER CpuWarningPercent
    Flag the CPU when its load is above this percentage. 1 to 100. Default: 90.

.PARAMETER UptimeWarningDays
    Flag the device when it has not been restarted for more than this many days. 1 to 365. Default: 14.

.EXAMPLE
    .\Get-EndpointHealthReport.ps1 -WhatIf

    Collects and shows the health data, but does not write the CSV or HTML files.

.EXAMPLE
    .\Get-EndpointHealthReport.ps1

    Creates the CSV and HTML report in <TEMP>\EndpointHealth.

.EXAMPLE
    .\Get-EndpointHealthReport.ps1 -OutputPath "$env:PUBLIC\Reports" -DiskFreeWarningPercent 20

    Writes the report to the Public\Reports folder and flags disks below 20% free.

.NOTES
    Runs without admin rights. Log file: <TEMP>\Get-EndpointHealthReport_<yyyyMMdd>.log
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [ValidateRange(1, 99)]
    [int]$DiskFreeWarningPercent = 15,

    [ValidateRange(1, 100)]
    [int]$MemoryWarningPercent = 90,

    [ValidateRange(1, 100)]
    [int]$CpuWarningPercent = 90,

    [ValidateRange(1, 365)]
    [int]$UptimeWarningDays = 14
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

function Test-PendingReboot {
    <#
    .SYNOPSIS
        Checks the registry locations Windows uses to flag a pending restart.
        Returns an object with IsPending ($true/$false) and Reasons.
    #>
    [CmdletBinding()]
    param()

    $reasons = [System.Collections.Generic.List[string]]::new()

    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        $reasons.Add('Component Based Servicing')
    }
    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
        $reasons.Add('Windows Update')
    }
    $sessionManager = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' `
        -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
    if ($sessionManager -and $sessionManager.PendingFileRenameOperations) {
        $reasons.Add('Pending file rename operations')
    }

    [pscustomobject]@{
        IsPending = $reasons.Count -gt 0
        Reasons   = $reasons.ToArray()
    }
}

function Get-TopMemoryProcess {
    <#
    .SYNOPSIS
        Returns the processes using the most memory (working set), largest first.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 50)]
        [int]$Count = 5
    )

    Get-Process |
        Sort-Object -Property WorkingSet64 -Descending |
        Select-Object -First $Count |
        ForEach-Object {
            [pscustomobject]@{
                Name     = $_.ProcessName
                Id       = $_.Id
                MemoryMB = [math]::Round($_.WorkingSet64 / 1MB, 1)
            }
        }
}

function Get-EndpointHealthData {
    <#
    .SYNOPSIS
        Collects CPU, memory, disk, uptime, pending reboot and top process data.
    #>
    [CmdletBinding()]
    param()

    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop
    $disks = Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop

    # CIM reports memory in KB.
    $totalKB = [double]$os.TotalVisibleMemorySize
    $freeKB = [double]$os.FreePhysicalMemory
    $lastBoot = [datetime]$os.LastBootUpTime

    [pscustomobject]@{
        ComputerName      = [System.Environment]::MachineName
        ReportTime        = Get-Date
        OperatingSystem   = "$($os.Caption) $($os.Version)".Trim()
        CpuLoadPercent    = [math]::Round([double]($cpu | Measure-Object -Property LoadPercentage -Average).Average, 1)
        MemoryTotalGB     = [math]::Round($totalKB / 1MB, 1)
        MemoryUsedPercent = if ($totalKB -gt 0) { [math]::Round((($totalKB - $freeKB) / $totalKB) * 100, 1) } else { 0 }
        Disks             = @($disks | ForEach-Object {
                [pscustomobject]@{
                    Drive       = $_.DeviceID
                    SizeGB      = [math]::Round([double]$_.Size / 1GB, 1)
                    FreeGB      = [math]::Round([double]$_.FreeSpace / 1GB, 1)
                    FreePercent = if ([double]$_.Size -gt 0) { [math]::Round(([double]$_.FreeSpace / [double]$_.Size) * 100, 1) } else { 0 }
                }
            })
        LastBootTime      = $lastBoot
        UptimeDays        = [math]::Round(((Get-Date) - $lastBoot).TotalDays, 1)
        PendingReboot     = Test-PendingReboot
        TopProcesses      = @(Get-TopMemoryProcess -Count 5)
    }
}

function Get-HealthIssue {
    <#
    .SYNOPSIS
        Compares the health data with the thresholds and returns a list of issues (empty = healthy).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [psobject]$Data,

        [int]$DiskFreeWarningPercent = 15,
        [int]$MemoryWarningPercent = 90,
        [int]$CpuWarningPercent = 90,
        [int]$UptimeWarningDays = 14
    )

    $issues = [System.Collections.Generic.List[string]]::new()

    if ($Data.CpuLoadPercent -gt $CpuWarningPercent) {
        $issues.Add("CPU load $($Data.CpuLoadPercent)% is above $CpuWarningPercent%")
    }
    if ($Data.MemoryUsedPercent -gt $MemoryWarningPercent) {
        $issues.Add("Memory use $($Data.MemoryUsedPercent)% is above $MemoryWarningPercent%")
    }
    foreach ($disk in $Data.Disks) {
        if ($disk.FreePercent -lt $DiskFreeWarningPercent) {
            $issues.Add("Disk $($disk.Drive) has only $($disk.FreePercent)% free (below $DiskFreeWarningPercent%)")
        }
    }
    if ($Data.UptimeDays -gt $UptimeWarningDays) {
        $issues.Add("No restart for $($Data.UptimeDays) days (more than $UptimeWarningDays)")
    }
    if ($Data.PendingReboot.IsPending) {
        $issues.Add("Reboot pending: $($Data.PendingReboot.Reasons -join ', ')")
    }

    return [string[]]$issues
}

function ConvertTo-HealthCsvRow {
    <#
    .SYNOPSIS
        Flattens the health data into one row, so many devices can be merged into one CSV.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Data,

        [string[]]$Issues = @()
    )

    $lowestDisk = $Data.Disks | Sort-Object -Property FreePercent | Select-Object -First 1

    [pscustomobject][ordered]@{
        ComputerName          = $Data.ComputerName
        ReportTime            = $Data.ReportTime.ToString('yyyy-MM-dd HH:mm:ss')
        Status                = if ($Issues.Count) { 'Attention' } else { 'Healthy' }
        Issues                = $Issues -join '; '
        OperatingSystem       = $Data.OperatingSystem
        CpuLoadPercent        = $Data.CpuLoadPercent
        MemoryTotalGB         = $Data.MemoryTotalGB
        MemoryUsedPercent     = $Data.MemoryUsedPercent
        LowestDiskFreePercent = if ($lowestDisk) { $lowestDisk.FreePercent } else { $null }
        Disks                 = ($Data.Disks | ForEach-Object { '{0} {1}% free ({2} of {3} GB)' -f $_.Drive, $_.FreePercent, $_.FreeGB, $_.SizeGB }) -join '; '
        LastBootTime          = $Data.LastBootTime.ToString('yyyy-MM-dd HH:mm:ss')
        UptimeDays            = $Data.UptimeDays
        PendingReboot         = $Data.PendingReboot.IsPending
        PendingRebootReasons  = $Data.PendingReboot.Reasons -join '; '
        TopProcessesByMemory  = ($Data.TopProcesses | ForEach-Object { '{0} ({1} MB)' -f $_.Name, $_.MemoryMB }) -join '; '
    }
}

function ConvertTo-HealthHtml {
    <#
    .SYNOPSIS
        Builds a self-contained HTML report from the health data.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [psobject]$Row,

        [Parameter(Mandatory)]
        [psobject]$Data
    )

    $encode = { param($text) [System.Net.WebUtility]::HtmlEncode([string]$text) }

    $style = @'
<style>
body { font-family: Segoe UI, Arial, sans-serif; margin: 24px; color: #10223a; }
h1 { margin-bottom: 4px; } h2 { margin-top: 28px; }
table { border-collapse: collapse; min-width: 420px; }
th, td { border: 1px solid #d6e4ef; padding: 6px 12px; text-align: left; }
th { background: #f2f8fc; }
.status { display: inline-block; padding: 4px 12px; border-radius: 6px; color: #fff; font-weight: 600; }
.Healthy { background: #1f7fc0; } .Attention { background: #d9534f; }
</style>
'@

    $summary = $Row | Select-Object -Property ComputerName, ReportTime, OperatingSystem, CpuLoadPercent,
    MemoryTotalGB, MemoryUsedPercent, LastBootTime, UptimeDays, PendingReboot, PendingRebootReasons |
        ConvertTo-Html -As List -Fragment

    $disks = $Data.Disks | ConvertTo-Html -Fragment
    $processes = $Data.TopProcesses | ConvertTo-Html -Fragment

    $issueList = if ($Row.Issues) {
        '<ul>' + (($Row.Issues -split '; ' | ForEach-Object { '<li>' + (& $encode $_) + '</li>' }) -join '') + '</ul>'
    }
    else {
        '<p>No issues found.</p>'
    }

    @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Endpoint health: $(& $encode $Row.ComputerName)</title>$style</head>
<body>
<h1>Endpoint health: $(& $encode $Row.ComputerName)</h1>
<p><span class="status $($Row.Status)">$($Row.Status)</span> &nbsp; Generated $(& $encode $Row.ReportTime)</p>
<h2>Issues</h2>
$issueList
<h2>Summary</h2>
$summary
<h2>Disks</h2>
$disks
<h2>Top 5 processes by memory</h2>
$processes
</body></html>
"@
}

function Invoke-Main {
    <#
    .SYNOPSIS
        Collects the data, writes the CSV and HTML files and returns the exit code.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [string]$OutputPath,

        [int]$DiskFreeWarningPercent = 15,
        [int]$MemoryWarningPercent = 90,
        [int]$CpuWarningPercent = 90,
        [int]$UptimeWarningDays = 14
    )

    $ErrorActionPreference = 'Stop'

    try {
        Write-LogEntry "===== Endpoint health report started on '$([System.Environment]::MachineName)' ====="

        $data = Get-EndpointHealthData
        $issues = @(Get-HealthIssue -Data $data -DiskFreeWarningPercent $DiskFreeWarningPercent `
                -MemoryWarningPercent $MemoryWarningPercent -CpuWarningPercent $CpuWarningPercent `
                -UptimeWarningDays $UptimeWarningDays)
        $row = ConvertTo-HealthCsvRow -Data $data -Issues $issues

        Write-LogEntry ("CPU {0}% | Memory {1}% of {2} GB | Uptime {3} days | Pending reboot: {4}" -f
            $row.CpuLoadPercent, $row.MemoryUsedPercent, $row.MemoryTotalGB, $row.UptimeDays, $row.PendingReboot)
        Write-LogEntry "Disks: $($row.Disks)"
        Write-LogEntry "Top processes: $($row.TopProcessesByMemory)"
        if ($issues.Count) {
            foreach ($issue in $issues) { Write-LogEntry $issue -Level WARN }
        }
        else {
            Write-LogEntry 'No issues found.' -Level SUCCESS
        }

        if (-not (Test-Path -LiteralPath $OutputPath -PathType Container)) {
            if ($PSCmdlet.ShouldProcess($OutputPath, 'Create report folder')) {
                $null = New-Item -Path $OutputPath -ItemType Directory -Force
            }
        }

        $baseName = 'EndpointHealth_{0}_{1}' -f $data.ComputerName, $data.ReportTime.ToString('yyyyMMdd_HHmmss')
        $csvPath = Join-Path -Path $OutputPath -ChildPath "$baseName.csv"
        $htmlPath = Join-Path -Path $OutputPath -ChildPath "$baseName.html"

        if ($PSCmdlet.ShouldProcess($csvPath, 'Export CSV report')) {
            $row | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
            Write-LogEntry "CSV report: $csvPath"
        }
        if ($PSCmdlet.ShouldProcess($htmlPath, 'Export HTML report')) {
            ConvertTo-HealthHtml -Row $row -Data $data | Set-Content -LiteralPath $htmlPath -Encoding UTF8
            Write-LogEntry "HTML report: $htmlPath"
        }

        Write-LogEntry "Health report finished. Status: $($row.Status)." -Level SUCCESS
        return 0
    }
    catch {
        Write-LogEntry "Health report failed: $($_.Exception.Message)" -Level ERROR
        return 1
    }
}

#endregion

# Run only when the script is executed, not when it is dot-sourced by the Pester tests.
if ($MyInvocation.InvocationName -ne '.') {
    $script:LogFile = Join-Path -Path (Get-TempFolder) -ChildPath ('Get-EndpointHealthReport_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    if (-not $OutputPath) { $OutputPath = Join-Path -Path (Get-TempFolder) -ChildPath 'EndpointHealth' }

    $exitCode = Invoke-Main -OutputPath $OutputPath -DiskFreeWarningPercent $DiskFreeWarningPercent `
        -MemoryWarningPercent $MemoryWarningPercent -CpuWarningPercent $CpuWarningPercent `
        -UptimeWarningDays $UptimeWarningDays
    exit $exitCode
}
