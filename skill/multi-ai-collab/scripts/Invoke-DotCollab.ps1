[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('ListProjects','RegisterLocal','ProjectStatus','SetMode','Submit','PrepareLocal',
        'ExecuteDevelopmentLocal','CompleteLocal','Approval','Status','Messages','Result','Cancel')] [string] $Action,
    [string] $InputPath,
    [string] $LocalProjectRoot,
    [string] $ApprovalPath
)
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'Collaboration.psm1') -Force
try {
    $data=if ($InputPath) { ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($InputPath)) }
    Invoke-DotCollaboration $Action $data $LocalProjectRoot $ApprovalPath | ConvertTo-Json -Depth 25
} catch {
    $code=if ($_.Exception.Message -cmatch '^([A-Z_]+):') { $Matches[1] } else { 'UNEXPECTED_FAILURE' }
    [pscustomobject]@{state='blocked';error=$code;native_connection='unverified'} | ConvertTo-Json -Compress
    exit 2
}
