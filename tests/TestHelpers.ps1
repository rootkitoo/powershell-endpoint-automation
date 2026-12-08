# Shared setup for the Pester tests. Dot-source this inside BeforeAll.
#
# Pester can only mock a command that exists. A few commands the scripts use are
# Windows-only (Get-CimInstance, Clear-RecycleBin, the service cmdlets). On Windows the real commands are
# found and mocked; on Linux/macOS these empty stand-ins are created so the same tests
# still run. The stand-ins never do anything: every test mocks them.

if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
    function Get-CimInstance {
        [CmdletBinding()]
        param([string]$ClassName, [string]$Filter)
    }
}

if (-not (Get-Command -Name Clear-RecycleBin -ErrorAction SilentlyContinue)) {
    function Clear-RecycleBin {
        [CmdletBinding(SupportsShouldProcess)]
        param([switch]$Force)
    }
}

# Service cmdlets only exist in PowerShell on Windows.
if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) {
    function Get-Service { [CmdletBinding()] param([string[]]$Name) }
    function Start-Service { [CmdletBinding(SupportsShouldProcess)] param([string[]]$Name) }
    function Restart-Service { [CmdletBinding(SupportsShouldProcess)] param([string[]]$Name, [switch]$Force) }
}

function Get-ScriptPath {
    <# Returns the full path of a script under the repository's scripts folder. #>
    param([Parameter(Mandatory)][string]$RelativePath)
    Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath (Join-Path -Path 'scripts' -ChildPath $RelativePath)
}

function New-FakeFile {
    <# Builds an object that looks like a FileInfo, so no real file is needed. #>
    param(
        [Parameter(Mandatory)][string]$FullName,
        [long]$Length = 1MB,
        [int]$AgeDays = 10
    )
    [pscustomobject]@{
        FullName      = $FullName
        Length        = $Length
        LastWriteTime = (Get-Date).AddDays(-$AgeDays)
        CreationTime  = (Get-Date).AddDays(-$AgeDays)
    }
}
