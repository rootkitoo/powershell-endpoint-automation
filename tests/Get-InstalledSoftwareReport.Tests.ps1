#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Get-ScriptPath 'reporting/Get-InstalledSoftwareReport.ps1')
}

Describe 'Get-InstalledSoftwareReport' {

    BeforeAll {
        Mock Write-LogEntry {}

        # Fake registry: what Get-ItemProperty returns for each uninstall key.
        Mock Get-ItemProperty -ParameterFilter { $Path -like 'HKLM:\SOFTWARE\Microsoft\*' } {
            [pscustomobject]@{ DisplayName = 'Editor Pro'; DisplayVersion = '2.1.0'; Publisher = 'Example Software Ltd'; InstallDate = '20240131' }
            [pscustomobject]@{ DisplayName = 'Editor Pro'; DisplayVersion = '2.1.0'; Publisher = 'Example Software Ltd'; InstallDate = '20240131' }  # duplicate
            [pscustomobject]@{ DisplayName = $null; DisplayVersion = '1.0' }                                          # no name
            [pscustomobject]@{ DisplayName = 'Hidden Runtime'; SystemComponent = 1 }                                  # system component
            [pscustomobject]@{ DisplayName = 'Editor Pro Update KB1'; ParentKeyName = 'Editor Pro' }                  # update
        }
        Mock Get-ItemProperty -ParameterFilter { $Path -like 'HKLM:\SOFTWARE\WOW6432Node\*' } {
            [pscustomobject]@{ DisplayName = 'Legacy Viewer'; DisplayVersion = '9.0'; Publisher = 'Sample Corp'; InstallDate = 'not-a-date' }
        }
        Mock Get-ItemProperty -ParameterFilter { $Path -like 'HKCU:*' } {
            [pscustomobject]@{ DisplayName = 'Chat Client'; DisplayVersion = '3.3'; Publisher = 'Sample Corp'; InstallDate = '' }
        }
    }

    Context 'ConvertTo-InstallDate' {

        It 'converts yyyyMMdd to yyyy-MM-dd' { ConvertTo-InstallDate -Value '20240131' | Should -Be '2024-01-31' }
        It 'returns other formats unchanged' { ConvertTo-InstallDate -Value '31/01/2024' | Should -Be '31/01/2024' }
        It 'returns an empty string for empty values' { ConvertTo-InstallDate -Value $null | Should -Be '' }
    }

    Context 'Get-InstalledSoftware' {

        It 'reads both the 64-bit and 32-bit uninstall keys' {
            $s = @(Get-InstalledSoftware)
            ($s | Where-Object Architecture -EQ '64-bit').Name | Should -Be 'Editor Pro'
            ($s | Where-Object Architecture -EQ '32-bit').Name | Should -Be 'Legacy Viewer'
            Should -Invoke Get-ItemProperty -ParameterFilter { $Path -like 'HKCU:*' } -Times 0
        }

        It 'removes duplicates, nameless entries, system components and updates' {
            $s = @(Get-InstalledSoftware)
            $s.Count | Should -Be 2
            $s.Name | Should -Not -Contain 'Hidden Runtime'
            $s.Name | Should -Not -Contain 'Editor Pro Update KB1'
        }

        It 'exports name, version, publisher and install date' {
            $e = Get-InstalledSoftware | Where-Object Name -EQ 'Editor Pro'
            $e.Version | Should -Be '2.1.0'
            $e.Publisher | Should -Be 'Example Software Ltd'
            $e.InstallDate | Should -Be '2024-01-31'
        }

        It 'includes per-user software with -IncludeCurrentUser' {
            (Get-InstalledSoftware -IncludeCurrentUser).Name | Should -Contain 'Chat Client'
        }

        It 'applies the -NameFilter wildcard' {
            $s = @(Get-InstalledSoftware -NameFilter '*Viewer*')
            $s.Count | Should -Be 1
            $s[0].Name | Should -Be 'Legacy Viewer'
        }
    }

    Context 'Invoke-Main' {

        BeforeEach {
            $out = Join-Path $TestDrive ([guid]::NewGuid())
        }

        It 'writes a CSV with the expected columns' {
            Invoke-Main -OutputPath $out | Should -Be 0

            $csv = Get-ChildItem -Path $out -Filter 'InstalledSoftware_*.csv'
            $csv | Should -Not -BeNullOrEmpty
            $rows = @(Import-Csv -LiteralPath $csv.FullName)
            $rows.Count | Should -Be 2
            $rows[0].PSObject.Properties.Name | Should -Be @('ComputerName', 'Name', 'Version', 'Publisher', 'InstallDate', 'Architecture')
        }

        It 'returns 0 and writes no file when nothing matches the filter' {
            Invoke-Main -OutputPath $out -NameFilter 'Does-Not-Exist*' | Should -Be 0
            Test-Path -LiteralPath $out | Should -BeFalse
        }

        It 'writes no file with -WhatIf' {
            Invoke-Main -OutputPath $out -WhatIf | Should -Be 0
            Test-Path -LiteralPath $out | Should -BeFalse
        }

        It 'returns 1 when reading the registry fails' {
            Mock Get-InstalledSoftware { throw 'Registry access denied' }
            Invoke-Main -OutputPath $out | Should -Be 1
        }
    }
}
