[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('Create','Status','Messages','Result','RegisterGpt','PlanTurn','DiscardTurn',
        'ExecuteTurn','AddQuestion','NextRound','Pause','Resume','Cancel','Recover','Finish')] [string] $Action,
    [Parameter(Mandatory)] [string] $DiscussionId,
    [string] $ProjectRoot,
    [string] $InputPath,
    [string] $ApprovalPath
)
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'Collaboration.psm1') -Force
try {
    $data=if ($InputPath) { ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($InputPath)) }
    $answer=Invoke-Discussion $Action $DiscussionId $ProjectRoot $data $ApprovalPath
    $answer | ConvertTo-Json -Depth 25
} catch {
    $code=if ($_.Exception.Message -cmatch '^([A-Z_]+):') { $Matches[1] } else { 'UNEXPECTED_FAILURE' }
    [pscustomobject]@{state='blocked';error=$code} | ConvertTo-Json -Compress
    exit 2
}
