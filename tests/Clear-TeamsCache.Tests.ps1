#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Get-ScriptPath 'remediation/Clear-TeamsCache.ps1')
}

Describe 'Clear-TeamsCache' {

    BeforeAll {
        Mock Write-LogEntry {}
    }

    Context 'Get-TeamsCacheTarget' {

        BeforeEach {
            $savedAppData = $env:APPDATA
            $savedLocal = $env:LOCALAPPDATA
            $env:APPDATA = Join-Path $TestDrive 'Roaming'
            $env:LOCALAPPDATA = Join-Path $TestDrive 'Local'
        }
        AfterEach {
            $env:APPDATA = $savedAppData
            $env:LOCALAPPDATA = $savedLocal
        }

        It 'returns classic and new Teams folders for -TeamsVersion All' {
            $t = @(Get-TeamsCacheTarget -TeamsVersion All)
            $t.Version | Should -Contain 'Classic'
            $t.Version | Should -Contain 'New'
            ($t | Where-Object Version -EQ 'New').Path | Should -BeLike '*MSTeams_8wekyb3d8bbwe*'
        }

        It 'only returns classic folders for -TeamsVersion Classic' {
            $t = @(Get-TeamsCacheTarget -TeamsVersion Classic)
            $t.Version | Should -Not -Contain 'New'
            $t.Path | Should -Contain (Join-Path (Join-Path $env:APPDATA 'Microsoft\Teams') 'GPUCache')
        }

        It 'never targets the classic Teams settings folder itself' {
            $root = Join-Path $env:APPDATA 'Microsoft\Teams'
            (Get-TeamsCacheTarget -TeamsVersion Classic).Path | Should -Not -Contain $root
        }
    }

    Context 'Stop-TeamsProcess' {

        BeforeEach {
            $mySession = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
            Mock Stop-Process {}
            Mock Wait-Process {}
        }

        It 'closes Teams in the current session only' {
            Mock Get-Process {
                [pscustomobject]@{ Name = 'ms-teams'; Id = 101; SessionId = $mySession }
                [pscustomobject]@{ Name = 'ms-teams'; Id = 202; SessionId = $mySession + 1 }
            }

            Stop-TeamsProcess | Should -Be 1
            Should -Invoke Stop-Process -Times 1 -ParameterFilter { $Id -eq 101 }
            Should -Invoke Stop-Process -Times 0 -ParameterFilter { $Id -eq 202 }
        }

        It 'returns 0 when Teams is not running' {
            Mock Get-Process {}
            Stop-TeamsProcess | Should -Be 0
            Should -Invoke Stop-Process -Times 0
        }

        It 'does not close Teams with -WhatIf' {
            Mock Get-Process { [pscustomobject]@{ Name = 'Teams'; Id = 101; SessionId = $mySession } }
            Stop-TeamsProcess -WhatIf | Should -Be 0
            Should -Invoke Stop-Process -Times 0
        }
    }

    Context 'Clear-CacheFolder' {

        BeforeAll {
            $cache = Join-Path $TestDrive 'Cache'
        }

        It 'reports Found = $false for a folder that does not exist' {
            Mock Test-Path { $false }
            Mock Remove-Item {}

            (Clear-CacheFolder -Path $cache).Found | Should -BeFalse
            Should -Invoke Remove-Item -Times 0
        }

        It 'removes every item in the folder and reports MB cleared' {
            $state = @{ Cleared = $false }
            Mock Test-Path { $true }
            # Before cleanup the folder holds 3 MB; afterwards it is empty.
            Mock Get-ChildItem -ParameterFilter { $File } {
                if (-not $state.Cleared) { New-FakeFile -FullName 'a' -Length 1MB; New-FakeFile -FullName 'b' -Length 2MB }
            }
            Mock Get-ChildItem -ParameterFilter { -not $File } {
                New-FakeFile -FullName (Join-Path $cache 'a'); New-FakeFile -FullName (Join-Path $cache 'b')
            }
            Mock Remove-Item { $state.Cleared = $true }

            $r = Clear-CacheFolder -Path $cache

            $r.Found | Should -BeTrue
            $r.MBCleared | Should -Be 3
            $r.ItemsSkipped | Should -Be 0
            Should -Invoke Remove-Item -Times 2
        }

        It 'counts locked items as skipped instead of failing' {
            Mock Test-Path { $true }
            Mock Get-ChildItem -ParameterFilter { $File } {}
            Mock Get-ChildItem -ParameterFilter { -not $File } { New-FakeFile -FullName (Join-Path $cache 'locked.db') }
            Mock Remove-Item { throw [System.IO.IOException]::new('The file is in use.') }

            (Clear-CacheFolder -Path $cache).ItemsSkipped | Should -Be 1
        }
    }

    Context 'Invoke-Main' {

        BeforeEach {
            Mock Test-IsSystemAccount { $false }
            Mock Stop-TeamsProcess { 1 }
            Mock Get-TeamsCacheTarget {
                [pscustomobject]@{ Version = 'Classic'; Path = 'classic-cache' }
                [pscustomobject]@{ Version = 'New'; Path = 'new-cache' }
            }
        }

        It 'closes Teams, clears each folder and returns 0' {
            Mock Clear-CacheFolder { [pscustomobject]@{ Path = $Path; Found = $true; MBCleared = 10; ItemsSkipped = 0 } }

            Invoke-Main | Should -Be 0
            Should -Invoke Stop-TeamsProcess -Times 1
            Should -Invoke Clear-CacheFolder -Times 2
            Should -Invoke Write-LogEntry -ParameterFilter { $Level -eq 'SUCCESS' -and $Message -like '*2 folder(s), 20 MB*' }
        }

        It 'returns 0 with a clear message when no cache exists' {
            Mock Clear-CacheFolder { [pscustomobject]@{ Path = $Path; Found = $false; MBCleared = 0; ItemsSkipped = 0 } }

            Invoke-Main | Should -Be 0
            Should -Invoke Write-LogEntry -ParameterFilter { $Message -like 'No Teams cache folders were found*' }
        }

        It 'refuses to run as SYSTEM and returns 1' {
            Mock Test-IsSystemAccount { $true }
            Mock Clear-CacheFolder {}

            Invoke-Main | Should -Be 1
            Should -Invoke Clear-CacheFolder -Times 0
        }

        It 'returns 1 when an unexpected error happens' {
            Mock Clear-CacheFolder { throw 'Disk error' }
            Invoke-Main | Should -Be 1
        }
    }
}
