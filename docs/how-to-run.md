# How to run the scripts

All scripts work in **Windows PowerShell 5.1** (built into Windows 10/11) and **PowerShell 7**.

## 1. Get the code

```powershell
git clone https://github.com/<your-account>/powershell-endpoint-automation.git
cd powershell-endpoint-automation
```

Files downloaded from the internet are blocked by Windows. Unblock them once:

```powershell
Get-ChildItem -Recurse -Filter *.ps1 | Unblock-File
```

If your execution policy blocks scripts, allow them for this PowerShell window only:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

## 2. Always start with -WhatIf

Every script supports `-WhatIf`. It runs all the checks and tells you what it *would* do,
without changing anything:

```powershell
.\scripts\remediation\Invoke-DiskCleanup.ps1 -WhatIf
```

Example output:

```text
2026-01-15 10:30:00 [INFO] ===== Disk cleanup started on 'PC-001' as 'jdoe' =====
2026-01-15 10:30:00 [INFO] WhatIf mode: nothing will be deleted.
2026-01-15 10:30:00 [INFO] Free space on C: before cleanup: 18,204 MB
What if: Performing the operation "Delete 412 file(s) older than 1 day(s), 836.4 MB" on target "C:\Users\jdoe\AppData\Local\Temp".
```

When the output looks right, run it again without `-WhatIf`.
Use `-Confirm` if you want to approve each change one by one, and `-Verbose` for more detail.

## 3. Read the built-in help

```powershell
Get-Help .\scripts\remediation\Restart-StuckService.ps1 -Full
Get-Help .\scripts\reporting\Get-EndpointHealthReport.ps1 -Examples
```

## 4. Which account to use

| Script | Run as | Why |
|---|---|---|
| Invoke-DiskCleanup | Administrator (or the user) | Admin needed for the Windows temp folder |
| Restart-StuckService | Administrator or SYSTEM | Controlling services needs admin rights |
| Clear-TeamsCache | **The affected user** | The Teams cache is in the user's own profile |
| Get-EndpointHealthReport | Any user | Read-only |
| Get-InstalledSoftwareReport | Any user | Read-only. Use 64-bit PowerShell |
| RA-DiskCleanup | SYSTEM | Cleans every user's temp folder |
| RA-RestartService | SYSTEM | Controls services |

To test a script as SYSTEM on your own machine, use Sysinternals PsExec from an admin prompt:

```powershell
PsExec.exe -s powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\nexthink-remote-actions\RA-DiskCleanup.ps1 -WhatIf
```

## 5. Logs

Every script writes a timestamped log to the TEMP folder of the account that runs it:

```text
%TEMP%\<ScriptName>_<yyyyMMdd>.log          for a user
C:\Windows\Temp\<ScriptName>_<yyyyMMdd>.log for SYSTEM
```

Open today's log:

```powershell
notepad "$env:TEMP\Invoke-DiskCleanup_$(Get-Date -Format yyyyMMdd).log"
```

## 6. Exit codes

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Failure. The reason is the last `[ERROR]` line in the console and the log |

Check the exit code after a run:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\remediation\Restart-StuckService.ps1 -ServiceName Spooler
$LASTEXITCODE
```

Always use `-File` (not `-Command`) when calling a script from another tool, so the exit code is passed back reliably.

## 7. Schedule a script with Task Scheduler

Example: run the disk cleanup every Monday at 09:00 as SYSTEM (run from an admin prompt):

```powershell
$script = 'C:\Scripts\Invoke-DiskCleanup.ps1'
$action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`" -MinimumFileAgeDays 7"
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At 9am
Register-ScheduledTask -TaskName 'Weekly disk cleanup' -Action $action -Trigger $trigger -User 'SYSTEM' -RunLevel Highest
```

Task Scheduler shows the exit code in the **Last Run Result** column: `0x0` = success, `0x1` = failure.

## 8. Run the tests

The tests mock every file, registry, process and service call, so they are safe to run on any machine.

```powershell
Install-Module Pester -MinimumVersion 5.5.0 -Force -SkipPublisherCheck -Scope CurrentUser
Install-Module PSScriptAnalyzer -Force -Scope CurrentUser

Invoke-ScriptAnalyzer -Path .\scripts -Recurse -Severity Warning, Error
Invoke-Pester -Path .\tests -Output Detailed
```
