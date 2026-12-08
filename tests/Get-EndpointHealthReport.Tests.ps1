#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Get-ScriptPath 'reporting/Get-EndpointHealthReport.ps1')

    function New-HealthData {
        <# A healthy device. Tests change single values to trigger issues. #>
        [pscustomobject]@{
            ComputerName      = 'TEST-PC'
            ReportTime        = [datetime]'2026-01-15 10:30:00'
            OperatingSystem   = 'Microsoft Windows 11 Pro 10.0.22631'
            CpuLoadPercent    = 20
            MemoryTotalGB     = 16
            MemoryUsedPercent = 50
            Disks             = @([pscustomobject]@{ Drive = 'C:'; SizeGB = 256; FreeGB = 128; FreePercent = 50 })
            LastBootTime      = [datetime]'2026-01-13 08:00:00'
            UptimeDays        = 2.1
            PendingReboot     = [pscustomobject]@{ IsPending = $false; Reasons = @() }
            TopProcesses      = @([pscustomobject]@{ Name = 'browser'; Id = 10; MemoryMB = 900 })
        }
    }
}

Describe 'Get-EndpointHealthReport' {

    BeforeAll {
        Mock Write-LogEntry {}
    }

    Context 'Get-EndpointHealthData' {

        BeforeAll {
            Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_OperatingSystem' } {
                [pscustomobject]@{
                    Caption = 'Microsoft Windows 11 Pro'; Version = '10.0.22631'
                    TotalVisibleMemorySize = 16GB / 1KB   # 16 GB, in KB
                    FreePhysicalMemory     = 4GB / 1KB    # 4 GB free
                    LastBootUpTime         = (Get-Date).AddDays(-3)
                }
            }
            Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_Processor' } {
                [pscustomobject]@{ LoadPercentage = 30 }; [pscustomobject]@{ LoadPercentage = 50 }
            }
            Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_LogicalDisk' } {
                [pscustomobject]@{ DeviceID = 'C:'; Size = 200GB; FreeSpace = 20GB }
            }
            Mock Test-PendingReboot { [pscustomobject]@{ IsPending = $false; Reasons = @() } }
            Mock Get-TopMemoryProcess { [pscustomobject]@{ Name = 'app'; Id = 1; MemoryMB = 100 } }

            $data = Get-EndpointHealthData
        }

        It 'averages CPU load across processors' { $data.CpuLoadPercent | Should -Be 40 }
        It 'calculates total memory in GB' { $data.MemoryTotalGB | Should -Be 16 }
        It 'calculates memory used %' { $data.MemoryUsedPercent | Should -Be 75 }
        It 'calculates disk free %' { $data.Disks[0].FreePercent | Should -Be 10 }
        It 'calculates uptime in days' { $data.UptimeDays | Should -BeGreaterOrEqual 2.9 }
    }

    Context 'Test-PendingReboot' {

        It 'reports no pending reboot when no flag is set' {
            Mock Test-Path { $false }
            Mock Get-ItemProperty {}
            (Test-PendingReboot).IsPending | Should -BeFalse
        }

        It 'detects a reboot requested by Windows Update' {
            Mock Test-Path { $false }
            Mock Test-Path -ParameterFilter { $Path -like '*WindowsUpdate*RebootRequired' } { $true }
            Mock Get-ItemProperty {}

            $r = Test-PendingReboot
            $r.IsPending | Should -BeTrue
            $r.Reasons | Should -Contain 'Windows Update'
        }

        It 'detects pending file rename operations' {
            Mock Test-Path { $false }
            Mock Get-ItemProperty { [pscustomobject]@{ PendingFileRenameOperations = @('\??\file.tmp', '') } }

            (Test-PendingReboot).Reasons | Should -Contain 'Pending file rename operations'
        }
    }

    Context 'Get-TopMemoryProcess' {

        It 'returns the 5 processes using the most memory, largest first' {
            Mock Get-Process {
                1..8 | ForEach-Object { [pscustomobject]@{ ProcessName = "p$_"; Id = $_; WorkingSet64 = $_ * 100MB } }
            }

            $top = @(Get-TopMemoryProcess -Count 5)
            $top.Count | Should -Be 5
            $top[0].Name | Should -Be 'p8'
            $top[0].MemoryMB | Should -Be 800
        }
    }

    Context 'Get-HealthIssue' {

        It 'returns no issues for a healthy device' {
            @(Get-HealthIssue -Data (New-HealthData)).Count | Should -Be 0
        }

        It 'flags a disk below the free space threshold' {
            $d = New-HealthData
            $d.Disks[0].FreePercent = 8
            Get-HealthIssue -Data $d -DiskFreeWarningPercent 15 | Should -BeLike '*Disk C: has only 8% free*'
        }

        It 'flags high memory, high CPU, long uptime and a pending reboot' {
            $d = New-HealthData
            $d.MemoryUsedPercent = 95
            $d.CpuLoadPercent = 99
            $d.UptimeDays = 30
            $d.PendingReboot = [pscustomobject]@{ IsPending = $true; Reasons = @('Windows Update') }

            @(Get-HealthIssue -Data $d).Count | Should -Be 4
        }
    }

    Context 'Invoke-Main' {

        BeforeEach {
            Mock Get-EndpointHealthData { New-HealthData }
            $out = Join-Path $TestDrive ([guid]::NewGuid())
        }

        It 'creates the output folder and writes CSV and HTML reports' {
            Invoke-Main -OutputPath $out | Should -Be 0

            $csv = Get-ChildItem -Path $out -Filter '*.csv'
            $html = Get-ChildItem -Path $out -Filter '*.html'
            $csv.Name | Should -Be 'EndpointHealth_TEST-PC_20260115_103000.csv'
            $html | Should -Not -BeNullOrEmpty

            $row = Import-Csv -LiteralPath $csv.FullName
            $row.Status | Should -Be 'Healthy'
            $row.ComputerName | Should -Be 'TEST-PC'
            $row.TopProcessesByMemory | Should -Be 'browser (900 MB)'

            Get-Content -LiteralPath $html.FullName -Raw | Should -Match 'Endpoint health: TEST-PC'
        }

        It 'marks the report as Attention when an issue is found' {
            Mock Get-EndpointHealthData { $d = New-HealthData; $d.Disks[0].FreePercent = 5; $d }

            Invoke-Main -OutputPath $out | Should -Be 0
            (Import-Csv -LiteralPath (Get-ChildItem -Path $out -Filter '*.csv').FullName).Status | Should -Be 'Attention'
        }

        It 'writes no files with -WhatIf' {
            Invoke-Main -OutputPath $out -WhatIf | Should -Be 0
            Test-Path -LiteralPath $out | Should -BeFalse
        }

        It 'returns 1 when data collection fails' {
            Mock Get-EndpointHealthData { throw 'Access denied to WMI' }
            Invoke-Main -OutputPath $out | Should -Be 1
        }
    }
}
