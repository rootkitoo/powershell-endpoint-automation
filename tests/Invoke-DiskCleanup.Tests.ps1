#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    # Dot-sourcing loads the functions only; the cleanup itself does not run.
    . (Get-ScriptPath 'remediation/Invoke-DiskCleanup.ps1')
}

Describe 'Invoke-DiskCleanup' {

    BeforeAll {
        Mock Write-LogEntry {}
    }

    Context 'Clear-FolderContent' {

        BeforeAll {
            # A real folder from Pester's TestDrive, so Get-ChildItem's -File switch resolves.
            # Nothing is ever written there: every file system call is mocked.
            $folder = $TestDrive
            $old = Join-Path $folder 'old.tmp'
            $new = Join-Path $folder 'new.tmp'
        }

        It 'skips a folder that does not exist and deletes nothing' {
            Mock Test-Path { $false }
            Mock Remove-Item {}

            $r = Clear-FolderContent -Path (Join-Path $folder 'Missing') -MinimumFileAgeDays 1

            $r.FilesFound | Should -Be 0
            Should -Invoke Remove-Item -Times 0
        }

        It 'deletes only files older than MinimumFileAgeDays' {
            Mock Test-Path { $true }
            Mock Get-ChildItem -ParameterFilter { $File } {
                New-FakeFile -FullName $old -AgeDays 10
                New-FakeFile -FullName $new -AgeDays 0
            }
            Mock Get-ChildItem -ParameterFilter { $Directory } {}
            Mock Remove-Item {}

            $r = Clear-FolderContent -Path $folder -MinimumFileAgeDays 2

            $r.FilesFound | Should -Be 1
            $r.FilesDeleted | Should -Be 1
            Should -Invoke Remove-Item -Times 1 -ParameterFilter { $LiteralPath -eq $old }
            Should -Invoke Remove-Item -Times 0 -ParameterFilter { $LiteralPath -eq $new }
        }

        It 'skips files that are in use instead of failing' {
            Mock Test-Path { $true }
            Mock Get-ChildItem -ParameterFilter { $File } {
                New-FakeFile -FullName $old -Length 2MB
                New-FakeFile -FullName $new -Length 1MB
            }
            Mock Get-ChildItem -ParameterFilter { $Directory } {}
            Mock Remove-Item -ParameterFilter { $LiteralPath -eq $old } {
                throw [System.IO.IOException]::new('The file is being used by another process.')
            }
            Mock Remove-Item {}

            $r = Clear-FolderContent -Path $folder

            $r.FilesDeleted | Should -Be 1
            $r.FilesSkipped | Should -Be 1
            $r.MBDeleted | Should -Be 1
            $r.MBFound | Should -Be 3
        }

        It 'does not delete anything with -WhatIf' {
            Mock Test-Path { $true }
            Mock Get-ChildItem -ParameterFilter { $File } { New-FakeFile -FullName $old }
            Mock Remove-Item {}

            $r = Clear-FolderContent -Path $folder -WhatIf

            $r.FilesFound | Should -Be 1
            $r.FilesDeleted | Should -Be 0
            Should -Invoke Remove-Item -Times 0
        }
    }

    Context 'Get-CleanupTarget' {

        BeforeEach {
            $savedTemp = $env:TEMP
            $savedWindir = $env:windir
        }
        AfterEach {
            $env:TEMP = $savedTemp
            $env:windir = $savedWindir
        }

        It 'returns the user temp and Windows temp folders' {
            $env:TEMP = Join-Path $TestDrive 'UserTemp'
            $env:windir = Join-Path $TestDrive 'Windows'

            $t = Get-CleanupTarget

            $t | Should -Contain (Join-Path $TestDrive 'UserTemp')
            $t | Should -Contain (Join-Path $env:windir 'Temp')
        }

        It 'returns the folder once when both are the same (running as SYSTEM)' {
            $env:windir = Join-Path $TestDrive 'Windows'
            $env:TEMP = Join-Path $env:windir 'Temp'

            @(Get-CleanupTarget).Count | Should -Be 1
        }
    }

    Context 'Clear-RecycleBinContent' {

        It 'empties the Recycle Bin' {
            Mock Clear-RecycleBin {}
            Clear-RecycleBinContent | Should -BeTrue
            Should -Invoke Clear-RecycleBin -Times 1
        }

        It 'returns $false and does not throw when emptying fails' {
            Mock Clear-RecycleBin { throw 'The system cannot find the path specified.' }
            { Clear-RecycleBinContent } | Should -Not -Throw
            Clear-RecycleBinContent | Should -BeFalse
        }

        It 'does not empty the Recycle Bin with -WhatIf' {
            Mock Clear-RecycleBin {}
            Clear-RecycleBinContent -WhatIf | Should -BeFalse
            Should -Invoke Clear-RecycleBin -Times 0
        }
    }

    Context 'Invoke-Main' {

        BeforeEach {
            $savedDrive = $env:SystemDrive
            $env:SystemDrive = 'C:'
            Mock Get-CleanupTarget { 'X:\UserTemp', 'X:\Windows\Temp' }
            Mock Clear-FolderContent {
                [pscustomobject]@{ Path = $Path; FilesFound = 2; FilesDeleted = 2; FilesSkipped = 0; MBFound = 5; MBDeleted = 5 }
            }
            Mock Clear-RecycleBinContent { $true }
        }
        AfterEach { $env:SystemDrive = $savedDrive }

        It 'returns exit code 0 and cleans every target folder' {
            Mock Get-FreeSpaceMB { 1000 }

            Invoke-Main | Should -Be 0
            Should -Invoke Clear-FolderContent -Times 2
            Should -Invoke Clear-RecycleBinContent -Times 1
        }

        It 'reports the MB freed using free space before and after' {
            # First call (before cleanup) returns 1000 MB, second call (after) returns 1250.5 MB.
            $calls = @{ Count = 0 }
            Mock Get-FreeSpaceMB { $calls.Count++; if ($calls.Count -eq 1) { 1000 } else { 1250.5 } }

            Invoke-Main | Should -Be 0
            Should -Invoke Write-LogEntry -ParameterFilter { $Message -like 'Freed 250.50 MB*' }
        }

        It 'leaves the Recycle Bin alone with -SkipRecycleBin' {
            Mock Get-FreeSpaceMB { 1000 }

            Invoke-Main -SkipRecycleBin | Should -Be 0
            Should -Invoke Clear-RecycleBinContent -Times 0
        }

        It 'returns exit code 1 when something fails' {
            Mock Get-FreeSpaceMB { throw 'WMI is not responding' }

            Invoke-Main | Should -Be 1
            Should -Invoke Write-LogEntry -ParameterFilter { $Level -eq 'ERROR' -and $Message -like '*WMI is not responding*' }
        }
    }
}
