#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Get-ScriptPath 'nexthink-remote-actions/RA-DiskCleanup.ps1')
}

Describe 'RA-DiskCleanup' {

    BeforeAll {
        Mock Write-LogEntry {}
        Mock Write-RemoteActionOutput {}
    }

    Context 'Input conversion' {

        It 'accepts <Value> as <Expected>' -ForEach @(
            @{ Value = 'true'; Expected = $true }, @{ Value = 'TRUE'; Expected = $true }, @{ Value = '1'; Expected = $true }
            @{ Value = 'false'; Expected = $false }, @{ Value = ' no '; Expected = $false }
        ) {
            ConvertTo-BooleanInput -Name 'X' -Value $Value | Should -Be $Expected
        }

        It 'rejects a value that is not true/false' {
            { ConvertTo-BooleanInput -Name 'EmptyRecycleBin' -Value 'maybe' } | Should -Throw "*EmptyRecycleBin*'maybe'*"
        }

        It 'converts a number within range' {
            ConvertTo-IntegerInput -Name 'X' -Value ' 7 ' -Minimum 0 -Maximum 10 | Should -Be 7
        }

        It 'rejects <Value>' -ForEach @(@{ Value = 'abc' }, @{ Value = '-1' }, @{ Value = '99999' }, @{ Value = '' }) {
            { ConvertTo-IntegerInput -Name 'Days' -Value $Value -Minimum 0 -Maximum 3650 } | Should -Throw '*Days*'
        }
    }

    Context 'Get-TempCleanupTarget' {

        BeforeEach {
            $savedWindir = $env:windir
            $env:windir = Join-Path $TestDrive 'Windows'
            Mock Get-CimInstance -ParameterFilter { $ClassName -eq 'Win32_UserProfile' } {
                [pscustomobject]@{ LocalPath = (Join-Path $TestDrive 'user1') }
                [pscustomobject]@{ LocalPath = (Join-Path $TestDrive 'user2') }
            }
        }
        AfterEach { $env:windir = $savedWindir }

        It 'returns the Windows temp folder and each user profile temp folder' {
            $t = @(Get-TempCleanupTarget -IncludeUserProfiles)
            $t.Count | Should -Be 3
            $t | Should -Contain (Join-Path $env:windir 'Temp')
            $t | Should -Contain (Join-Path (Join-Path $TestDrive 'user1') 'AppData\Local\Temp')
        }

        It 'skips user profiles when not requested' {
            @(Get-TempCleanupTarget).Count | Should -Be 1
            Should -Invoke Get-CimInstance -Times 0
        }
    }

    Context 'Clear-FolderContent' {

        It 'never deletes desktop.ini' {
            Mock Test-Path { $true }
            Mock Get-ChildItem -ParameterFilter { $File } {
                $ini = New-FakeFile -FullName (Join-Path $TestDrive 'desktop.ini')
                $ini | Add-Member -NotePropertyName Name -NotePropertyValue 'desktop.ini' -PassThru
                $bin = New-FakeFile -FullName (Join-Path $TestDrive '$R1.docx')
                $bin | Add-Member -NotePropertyName Name -NotePropertyValue '$R1.docx' -PassThru
            }
            Mock Get-ChildItem -ParameterFilter { $Directory } {}
            Mock Remove-Item {}

            $r = Clear-FolderContent -Path $TestDrive -MinimumFileAgeDays 0
            $r.FilesDeleted | Should -Be 1
            Should -Invoke Remove-Item -Times 0 -ParameterFilter { $LiteralPath -like '*desktop.ini' }
        }
    }

    Context 'Invoke-Main' {

        BeforeEach {
            $savedDrive = $env:SystemDrive
            $env:SystemDrive = 'C:'
            $free = @{ Count = 0 }
            Mock Get-FreeSpaceMB { $free.Count++; if ($free.Count -eq 1) { 5000 } else { 5300 } }
            Mock Test-IsSystemAccount { $true }
            Mock Get-TempCleanupTarget { 'win-temp', 'user-temp' }
            Mock Get-RecycleBinFolder { 'bin-sid-1' }
            Mock Clear-FolderContent {
                [pscustomobject]@{ Path = $Path; FilesFound = 3; FilesDeleted = 2; FilesSkipped = 1; MBDeleted = 100 }
            }
        }
        AfterEach { $env:SystemDrive = $savedDrive }

        It 'cleans temp folders and the Recycle Bin and returns 0' {
            Invoke-Main | Should -Be 0
            Should -Invoke Clear-FolderContent -Times 3
            Should -Invoke Clear-FolderContent -Times 1 -ParameterFilter { $Path -eq 'bin-sid-1' -and $MinimumFileAgeDays -eq 0 }
        }

        It 'reports FreedMB, FilesDeleted, FilesSkipped and Message as outputs' {
            Invoke-Main | Should -Be 0
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'FreedMB' -and $Value -eq 300 }
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'FilesDeleted' -and $Value -eq 6 }
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'FilesSkipped' -and $Value -eq 3 }
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'Message' -and $Value -like 'Freed 300 MB*' }
        }

        It 'passes the age input to the temp folder cleanup' {
            Invoke-Main -MinimumFileAgeDays '14' -EmptyRecycleBin 'false' | Should -Be 0
            Should -Invoke Clear-FolderContent -Times 2 -ParameterFilter { $MinimumFileAgeDays -eq 14 }
            Should -Invoke Get-RecycleBinFolder -Times 0
        }

        It 'returns 1 and reports the reason for an invalid input' {
            Invoke-Main -CleanUserProfiles 'perhaps' | Should -Be 1
            Should -Invoke Clear-FolderContent -Times 0
            Should -Invoke Write-RemoteActionOutput -ParameterFilter { $Name -eq 'Message' -and $Value -like "*CleanUserProfiles*'perhaps'*" }
        }

        It 'still reports outputs when the cleanup fails' {
            Mock Get-FreeSpaceMB { throw 'WMI unavailable' }
            Invoke-Main | Should -Be 1
            Should -Invoke Write-RemoteActionOutput -Times 4
        }
    }
}
