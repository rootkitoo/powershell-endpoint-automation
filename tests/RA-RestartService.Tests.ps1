#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Get-ScriptPath 'nexthink-remote-actions/RA-RestartService.ps1')
}

Describe 'RA-RestartService' {

    BeforeAll {
        Mock Write-LogEntry {}
        Mock Write-RemoteActionOutput {}
        Mock Start-Sleep {}
    }

    Context 'Test-ServiceNameInput' {

        It 'accepts a normal service name' {
            { Test-ServiceNameInput -Name 'Spooler' -ProtectedServices 'RpcSs' } | Should -Not -Throw
        }

        It 'rejects an empty name' {
            { Test-ServiceNameInput -Name ' ' } | Should -Throw '*required*'
        }

        It 'rejects wildcards and quotes in <Name>' -ForEach @(@{ Name = 'Win*' }, @{ Name = "Spool'er" }, @{ Name = 'a\b' }) {
            { Test-ServiceNameInput -Name $Name } | Should -Throw '*not allowed*'
        }

        It 'refuses a protected core service' {
            { Test-ServiceNameInput -Name 'RpcSs' -ProtectedServices $ProtectedServices } | Should -Throw '*protected*'
        }
    }

    Context 'Invoke-Main' {

        BeforeEach {
            $svc = @{ Status = 'Stopped'; StartType = 'Automatic' }
            Mock Get-Service { [pscustomobject]@{ Name = 'TestSvc'; Status = $svc.Status; StartType = $svc.StartType } }
            Mock Start-Service { $svc.Status = 'Running' }
            Mock Restart-Service { $svc.Status = 'Running' }
            Mock Stop-HungServiceProcess { $svc.Status = 'Stopped' }
        }

        It 'starts a stopped service and reports the outputs' {
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 0
            Should -Invoke Start-Service -Times 1
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'StatusBefore' -and $Value -eq 'Stopped' }
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'StatusAfter' -and $Value -eq 'Running' }
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'ActionTaken' -and $Value -eq 'Start' }
        }

        It 'takes no action when the service is running' {
            $svc.Status = 'Running'
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 0
            Should -Invoke Start-Service -Times 0
            Should -Invoke Restart-Service -Times 0
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'ActionTaken' -and $Value -eq 'None' }
        }

        It "restarts a running service when RestartIfRunning is 'true'" {
            $svc.Status = 'Running'
            Invoke-Main -ServiceName 'TestSvc' -RestartIfRunning 'true' | Should -Be 0
            Should -Invoke Restart-Service -Times 1
        }

        It 'stops the hung process and starts the service when it stays pending' {
            $svc.Status = 'StartPending'
            Invoke-Main -ServiceName 'TestSvc' -TimeoutSeconds '5' | Should -Be 0
            Should -Invoke Stop-HungServiceProcess -Times 1
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'ActionTaken' -and $Value -eq 'KillAndStart' }
        }

        It 'returns 1 when the service is not found' {
            Mock Get-Service {}
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 1
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'Message' -and $Value -like '*was not found*' }
        }

        It 'returns 1 without touching a protected service' {
            Invoke-Main -ServiceName 'RpcSs' -ProtectedServices $ProtectedServices | Should -Be 1
            Should -Invoke Get-Service -Times 0
        }

        It 'returns 1 for an invalid TimeoutSeconds input' {
            Invoke-Main -ServiceName 'TestSvc' -TimeoutSeconds 'soon' | Should -Be 1
            Should -Invoke Start-Service -Times 0
        }

        It 'returns 1 for a disabled service' {
            $svc.StartType = 'Disabled'
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 1
            Should -Invoke Start-Service -Times 0
        }

        It 'returns 1 when the service does not come up in time' {
            Mock Start-Service {}
            Invoke-Main -ServiceName 'TestSvc' -TimeoutSeconds '5' | Should -Be 1
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'StatusAfter' -and $Value -eq 'Stopped' }
        }

        It 'changes nothing with -WhatIf' {
            Invoke-Main -ServiceName 'TestSvc' -WhatIf | Should -Be 0
            Should -Invoke Start-Service -Times 0
        }
    }

    Context 'Stop-HungServiceProcess' {

        It 'refuses to stop a process shared with other services' {
            Mock Stop-Process {}
            Mock Get-CimInstance -ParameterFilter { $Filter -like 'Name=*' } { [pscustomobject]@{ Name = 'TestSvc'; ProcessId = 900 } }
            Mock Get-CimInstance -ParameterFilter { $Filter -like 'ProcessId=*' } {
                [pscustomobject]@{ Name = 'TestSvc' }; [pscustomobject]@{ Name = 'OtherSvc' }
            }

            { Stop-HungServiceProcess -Name 'TestSvc' } | Should -Throw '*OtherSvc*'
            Should -Invoke Stop-Process -Times 0
        }
    }
}
