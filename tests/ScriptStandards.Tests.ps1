#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Checks the rules every script in this repo must follow. New scripts are picked up
# automatically, so a script cannot be added without help, -WhatIf support or exit codes.

BeforeDiscovery {
    $scriptsRoot = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'scripts'
    $scripts = Get-ChildItem -Path $scriptsRoot -Filter '*.ps1' -Recurse | ForEach-Object {
        @{ Name = $_.Name; Path = $_.FullName }
    }
}

Describe 'Script standards: <Name>' -ForEach $scripts {

    BeforeAll {
        $content = Get-Content -LiteralPath $Path -Raw
        $help = Get-Help -Name $Path -Full
    }

    It 'has comment-based help with SYNOPSIS, DESCRIPTION and at least one EXAMPLE' {
        $help.Synopsis | Should -Not -BeNullOrEmpty
        $help.Synopsis | Should -Not -Match '^\s*\S+\.ps1 \['   # Get-Help falls back to syntax when help is missing
        $help.Description | Should -Not -BeNullOrEmpty
        @($help.Examples.Example).Count | Should -BeGreaterThan 0
    }

    It 'documents every parameter with .PARAMETER' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        foreach ($param in $ast.ParamBlock.Parameters) {
            $name = $param.Name.VariablePath.UserPath
            $content | Should -Match "\.PARAMETER\s+$name\b" -Because "parameter -$name needs a .PARAMETER entry"
        }
    }

    It 'supports -WhatIf through CmdletBinding(SupportsShouldProcess)' {
        $content | Should -Match '\[CmdletBinding\(SupportsShouldProcess'
    }

    It 'requires Windows PowerShell 5.1 or later' {
        $content | Should -Match '#Requires -Version 5\.1'
    }

    It 'returns explicit exit codes' {
        $content | Should -Match 'exit \$exitCode'
        $content | Should -Match 'return 0'
        $content | Should -Match 'return 1'
    }

    It 'has no hard-coded user profile paths, drive letters or passwords' {
        $content | Should -Not -Match '(?i)[A-Z]:\\Users\\'
        $content | Should -Not -Match '(?i)[''"][A-Z]:\\'
        $content | Should -Not -Match '(?i)password\s*='
        $content | Should -Not -Match '(?i)ConvertTo-SecureString\s+.*-AsPlainText'
    }

    It 'passes PSScriptAnalyzer with no warnings or errors' {
        if (-not (Get-Module -ListAvailable -Name PSScriptAnalyzer)) {
            Set-ItResult -Skipped -Because 'PSScriptAnalyzer is not installed'
            return
        }
        $findings = Invoke-ScriptAnalyzer -Path $Path -Severity Warning, Error
        $findings | ForEach-Object { "$($_.RuleName) line $($_.Line): $($_.Message)" } | Should -BeNullOrEmpty
    }
}
