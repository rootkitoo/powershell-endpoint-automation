# PowerShell Endpoint Automation

[![CI](https://github.com/rootkitoo/powershell-endpoint-automation/actions/workflows/ci.yml/badge.svg)](https://github.com/rootkitoo/powershell-endpoint-automation/actions/workflows/ci.yml)
![PowerShell 5.1 | 7](https://img.shields.io/badge/PowerShell-5.1%20%7C%207-blue)
![License: MIT](https://img.shields.io/badge/License-MIT-green)

Self-healing remediation and reporting scripts for Windows 10/11 endpoints, written the way I
would ship them to a production fleet: safe by default, tested, logged and ready for
Task Scheduler or a Digital Employee Experience (DEX) platform such as Nexthink.

## About me

I'm **Sanket Gurav**, an **Automation & Application Development Engineer** with 5 years of IT
experience, specialising in PowerShell and Python automation, desktop application development,
and SQL and NQL querying, backed by hands-on infrastructure experience. I built User and Admin
desktop applications for a complete Employee Management System, working across architecture,
development and deployment. I manage servers and load balancing in my current organisation,
with strong system-level knowledge of Windows environments, and use Nexthink for Digital
Employee Experience (DEX) monitoring and remediation.

**Key highlights**

- 5 years of experience in automation and desktop application development, with infrastructure support.
- Built User and Admin desktop applications for a full Employee Management System.
- Manage servers and load balancing, with solid system architecture knowledge.
- Strong automation with PowerShell and Python; data querying with SQL and NQL.
- Hands-on with Nexthink Finder, Investigations, Dashboards and Remote Actions.

| Level | Area | Skills |
|---|---|---|
| Primary | Automation & Scripting | PowerShell, Python, Task Scheduler, Script-based Remediation, Self-healing Automation, JSON |
| Primary | Application Development | Desktop Application Development, Python, TypeScript, JavaScript, HTML, CSS, REST APIs, Git, System & Application Architecture |
| Primary | Database & Query | SQL, NQL (Nexthink Query Language) |
| Secondary | Infrastructure & Servers | Windows Server, Server Management, Load Balancing, Active Directory, Windows 10/11, Microsoft 365 |
| Secondary | DEX & Monitoring | Nexthink (Finder, Investigations, Dashboards, Campaigns, Remote Actions, Alerts), Endpoint Monitoring |
| Secondary | ITSM & Process | Incident, Problem and Change Management (ITIL), Ticketing Tools, SLA Management, SOP & KB Documentation |

This repo is the public, PowerShell side of that work: self-healing Nexthink Remote Actions for
disk cleanup, cache clearing and service restarts, plus scheduled health and software reports.
Everything here is written from scratch for this portfolio and is generic: no company names,
user names, paths or credentials.

## Scripts

| Script | Purpose | Example |
|---|---|---|
| [Invoke-DiskCleanup](scripts/remediation/Invoke-DiskCleanup.ps1) | Clears user temp, Windows temp and the Recycle Bin; reports MB freed; skips files in use | `.\Invoke-DiskCleanup.ps1 -MinimumFileAgeDays 7` |
| [Restart-StuckService](scripts/remediation/Restart-StuckService.ps1) | Starts a stopped service, fixes a hung one, confirms it is running | `.\Restart-StuckService.ps1 -ServiceName Spooler` |
| [Clear-TeamsCache](scripts/remediation/Clear-TeamsCache.ps1) | Closes Teams and clears the classic and new Teams cache | `.\Clear-TeamsCache.ps1 -TeamsVersion All` |
| [Get-EndpointHealthReport](scripts/reporting/Get-EndpointHealthReport.ps1) | CPU, RAM, disk free %, uptime, pending reboot, top 5 processes; CSV + HTML | `.\Get-EndpointHealthReport.ps1 -OutputPath C:\Reports` |
| [Get-InstalledSoftwareReport](scripts/reporting/Get-InstalledSoftwareReport.ps1) | Software inventory from the 32-bit and 64-bit uninstall keys, to CSV | `.\Get-InstalledSoftwareReport.ps1 -NameFilter '*Java*'` |
| [RA-DiskCleanup](scripts/nexthink-remote-actions/RA-DiskCleanup.ps1) | Remote Action version of disk cleanup, for all user profiles, as SYSTEM | `.\RA-DiskCleanup.ps1 -MinimumFileAgeDays '7'` |
| [RA-RestartService](scripts/nexthink-remote-actions/RA-RestartService.ps1) | Remote Action version of the service fix, with a protected-services list | `.\RA-RestartService.ps1 -ServiceName 'Spooler'` |

### What every script has

- **Comment-based help**: `Get-Help .\<script>.ps1 -Full`
- **`-WhatIf` and `-Confirm`** through `[CmdletBinding(SupportsShouldProcess)]`
- **Input validation** on every parameter, and `try/catch` with clear error messages
- **Logging** with timestamps to `%TEMP%\<ScriptName>_<yyyyMMdd>.log`, plus readable console output
- **Exit codes**: `0` = success, `1` = failure, for Task Scheduler, Intune and remote action tools
- **No hard-coded** user names, paths, passwords or company names
- **PSScriptAnalyzer clean**: no warnings or errors
- **Pester 5 tests** that mock the file system, registry, processes and services

## How to run

Always run with **`-WhatIf` first**. It does every check and shows what would change, without changing anything:

```powershell
.\scripts\remediation\Invoke-DiskCleanup.ps1 -WhatIf
```

Then run it for real:

```powershell
.\scripts\remediation\Invoke-DiskCleanup.ps1
```

From Task Scheduler or another tool, call it with `-File` so the exit code comes back:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\remediation\Restart-StuckService.ps1 -ServiceName Spooler
```

Full guide (unblocking files, which account to use, logs, scheduling, running the tests):
**[docs/how-to-run.md](docs/how-to-run.md)**

## Nexthink Remote Actions

The scripts in [`scripts/nexthink-remote-actions`](scripts/nexthink-remote-actions) follow the
way Remote Action scripts are built:

- **Inputs are parameters.** Values arrive as text, so the script converts and validates them
  itself (`'true'`/`'false'`, numbers in a range). A bad input is logged and reported as a
  clean failure instead of a PowerShell error.
- **Runs as SYSTEM, no prompts.** Nothing waits for a user.
- **Clear results.** Every run reports named outputs, on success *and* on failure, and exits
  with `0` or `1`.
- **Self-contained.** One file, no modules, because a remote action runs a single script.
- **Safe.** `RA-RestartService` refuses core Windows services and will not kill a process
  shared by several services.

### Nexthink output placeholders

In Nexthink, a Remote Action sends results back to the platform by setting **output
variables** with a helper that Nexthink provides to Remote Action scripts. That helper is
not included in this public repo, and I have **not** invented any Nexthink API or DLL call.

Instead, every result goes through one function, `Write-RemoteActionOutput`, which currently
logs the value and contains a clearly marked placeholder:

```powershell
# >>> NEXTHINK OUTPUT PLACEHOLDER <<<
# Set the Remote Action output variable named $Name to $Value here,
# using the output helper documented by Nexthink for Remote Action scripts.
```

To turn a script into a real Remote Action:

1. Create the Remote Action in Nexthink and declare the outputs with the same names:
   - `RA-DiskCleanup`: `FreedMB`, `FilesDeleted`, `FilesSkipped`, `Message`
   - `RA-RestartService`: `StatusBefore`, `StatusAfter`, `ActionTaken`, `Message`
2. Replace the placeholder comment with the documented Nexthink call for each output type.
3. Map the script parameters to Remote Action inputs.

Because all outputs go through that one function, only those lines change.

## Tests and CI

```text
tests/
├── Invoke-DiskCleanup.Tests.ps1
├── Restart-StuckService.Tests.ps1
├── Clear-TeamsCache.Tests.ps1
├── Get-EndpointHealthReport.Tests.ps1
├── Get-InstalledSoftwareReport.Tests.ps1
├── RA-DiskCleanup.Tests.ps1
├── RA-RestartService.Tests.ps1
├── ScriptStandards.Tests.ps1   rules every script must follow
└── TestHelpers.ps1             shared helpers and stand-ins for Windows-only commands
```

- Each script loads its functions without running (it only runs its main block when executed,
  not when dot-sourced), so the tests can call each function directly.
- All file, registry, process, CIM and service calls are **mocked**: the tests never delete a
  file or touch a service, and they pass on any machine.
- `ScriptStandards.Tests.ps1` checks every script for help, `-WhatIf` support, exit codes,
  hard-coded paths and PSScriptAnalyzer findings, so a new script cannot skip the rules.

[GitHub Actions](.github/workflows/ci.yml) runs PSScriptAnalyzer and all Pester tests on
`windows-latest` on every push, in **both Windows PowerShell 5.1 and PowerShell 7**.

## Skills shown

| Skill | Where |
|---|---|
| **PowerShell** | Advanced functions, `SupportsShouldProcess`, parameter validation, CIM/WMI, registry, error handling, exit codes |
| **Endpoint remediation** | Disk cleanup, hung-service repair, Teams cache reset, all safe to re-run |
| **Nexthink Remote Actions** | Text inputs with validation, SYSTEM context, named outputs, self-contained scripts |
| **Reporting** | Health checks with thresholds, CSV for many devices, HTML for tickets, software inventory |
| **Pester** | Pester 5 unit tests with mocks, test cases, `TestDrive`, standards tests |
| **CI** | GitHub Actions matrix on Windows PowerShell 5.1 and PowerShell 7 with PSScriptAnalyzer |

## Screenshots

Screenshots of the scripts running (console output, `-WhatIf`, the HTML health report and the
CI run) are in **[docs/screenshots](docs/screenshots)**.

## License

[MIT](LICENSE)
