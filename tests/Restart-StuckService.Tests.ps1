#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    # -ServiceName is mandatory, so pass a dummy value. Dot-sourcing only loads the functions.
    . (Get-ScriptPath 'remediation/Restart-StuckService.ps1') -ServiceName 'TestSvc'
}

Describe 'Restart-StuckService' {

    BeforeAll {
        Mock Write-LogEntry {}
        Mock Start-Sleep {}
    }

    Context 'Invoke-Main' {

        BeforeEach {
            # $svc is the fake service. The mocked cmdlets read and change its Status,
            # just like the real service would react.
            $svc = @{ Status = 'Running'; StartType = 'Automatic' }
            Mock Get-Service { [pscustomobject]@{ Name = 'TestSvc'; Status = $svc.Status; StartType = $svc.StartType } }
            Mock Start-Service { $svc.Status = 'Running' }
            Mock Restart-Service { $svc.Status = 'Running' }
            Mock Stop-HungServiceProcess { $svc.Status = 'Stopped' }
        }

        It 'does nothing when the service is already running' {
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 0
            Should -Invoke Start-Service -Times 0
            Should -Invoke Restart-Service -Times 0
        }

        It 'restarts a running service when -Force is used' {
            Invoke-Main -ServiceName 'TestSvc' -Force | Should -Be 0
            Should -Invoke Restart-Service -Times 1
        }

        It 'starts a stopped service and confirms it is running' {
            $svc.Status = 'Stopped'
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 0
            Should -Invoke Start-Service -Times 1
        }

        It 'restarts a paused service' {
            $svc.Status = 'Paused'
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 0
            Should -Invoke Restart-Service -Times 1
        }

        It 'stops the process of a hung service and starts it again' {
            $svc.Status = 'StopPending'
            Invoke-Main -ServiceName 'TestSvc' -TimeoutSeconds 5 | Should -Be 0
            Should -Invoke Stop-HungServiceProcess -Times 1
            Should -Invoke Start-Service -Times 1
        }

        It 'only starts the service if a pending state settles to Stopped by itself' {
            $svc.Status = 'StopPending'
            $polls = @{ Count = 0 }
            Mock Get-Service {
                $polls.Count++
                if ($polls.Count -ge 3 -and $svc.Status -eq 'StopPending') { $svc.Status = 'Stopped' }
                [pscustomobject]@{ Name = 'TestSvc'; Status = $svc.Status; StartType = 'Automatic' }
            }

            Invoke-Main -ServiceName 'TestSvc' -TimeoutSeconds 10 | Should -Be 0
            Should -Invoke Stop-HungServiceProcess -Times 0
            Should -Invoke Start-Service -Times 1
        }

        It 'returns 1 when the service does not exist' {
            Mock Get-Service { throw "Cannot find any service with service name 'TestSvc'." }
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 1
        }

        It 'returns 1 and does not start a disabled service' {
            $svc.Status = 'Stopped'
            $svc.StartType = 'Disabled'
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 1
            Should -Invoke Start-Service -Times 0
        }

        It 'returns 1 when the service does not reach Running in time' {
            $svc.Status = 'Stopped'
            Mock Start-Service {}   # the service never comes up
            Invoke-Main -ServiceName 'TestSvc' -TimeoutSeconds 5 | Should -Be 1
        }

        It 'returns 1 when starting the service throws' {
            $svc.Status = 'Stopped'
            Mock Start-Service { throw 'Access is denied.' }
            Invoke-Main -ServiceName 'TestSvc' | Should -Be 1
            Should -Invoke Write-LogEntry -ParameterFilter { $Level -eq 'ERROR' -and $Message -like '*Access is denied*' }
        }

        It 'changes nothing with -WhatIf' {
            $svc.Status = 'Stopped'
            Invoke-Main -ServiceName 'TestSvc' -WhatIf | Should -Be 0
            Should -Invoke Start-Service -Times 0
        }
    }

    Context 'Stop-HungServiceProcess' {

        BeforeEach {
            Mock Stop-Process {}
        }

        It 'stops the process when only this service uses it' {
            Mock Get-CimInstance -ParameterFilter { $Filter -like 'Name=*' } { [pscustomobject]@{ Name = 'TestSvc'; ProcessId = 4242 } }
            Mock Get-CimInstance -ParameterFilter { $Filter -like 'ProcessId=*' } { [pscustomobject]@{ Name = 'TestSvc'; ProcessId = 4242 } }

            Stop-HungServiceProcess -Name 'TestSvc'
            Should -Invoke Stop-Process -Times 1 -ParameterFilter { $Id -eq 4242 }
        }

        It 'refuses to stop a process shared with other services' {
            Mock Get-CimInstance -ParameterFilter { $Filter -like 'Name=*' } { [pscustomobject]@{ Name = 'TestSvc'; ProcessId = 900 } }
            Mock Get-CimInstance -ParameterFilter { $Filter -like 'ProcessId=*' } {
                [pscustomobject]@{ Name = 'TestSvc'; ProcessId = 900 }
                [pscustomobject]@{ Name = 'OtherSvc'; ProcessId = 900 }
            }

            { Stop-HungServiceProcess -Name 'TestSvc' } | Should -Throw '*OtherSvc*'
            Should -Invoke Stop-Process -Times 0
        }

        It 'throws when the service has no process' {
            Mock Get-CimInstance { [pscustomobject]@{ Name = 'TestSvc'; ProcessId = 0 } }
            { Stop-HungServiceProcess -Name 'TestSvc' } | Should -Throw '*no running process*'
        }
    }

    Context 'Parameter validation' {

        It 'rejects wildcards in the service name' {
            { & (Get-ScriptPath 'remediation/Restart-StuckService.ps1') -ServiceName 'Win*' -WhatIf } | Should -Throw
        }

        It 'rejects a timeout outside 5-600 seconds' {
            { & (Get-ScriptPath 'remediation/Restart-StuckService.ps1') -ServiceName 'TestSvc' -TimeoutSeconds 1 -WhatIf } | Should -Throw
        }
    }
}
