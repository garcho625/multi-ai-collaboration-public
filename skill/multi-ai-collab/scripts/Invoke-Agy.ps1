[CmdletBinding()]
param(
    [ValidateSet('Plan','Check','Execute','Status')] [string] $Action = 'Plan',
    [string] $ProjectRoot,
    [string] $RequestPath,
    [string] $ApprovalPath,
    [string] $JobId
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Collaboration.psm1') -Force
try {
    $json = Invoke-Collaboration -Action $Action -ProjectRoot $ProjectRoot -RequestPath $RequestPath -ApprovalPath $ApprovalPath -JobId $JobId
    $result = ConvertFrom-Json -InputObject $json
    $json
    if ($result.state -in @('failed','partial')) { exit 1 }
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($message -match '^([A-Z][A-Z_]+): (.+)$') {
        [pscustomobject]@{
            schema_version=1; state='blocked'; attempts=0; results=@(); events=@()
            error=$Matches[1]; message=$Matches[2]
        } | ConvertTo-Json -Compress
        exit 2
    }
    [pscustomobject]@{
        schema_version=1; state='failed'; attempts=$null; results=@(); events=@(); error='UNEXPECTED_FAILURE'
    } | ConvertTo-Json -Compress
    exit 1
}
