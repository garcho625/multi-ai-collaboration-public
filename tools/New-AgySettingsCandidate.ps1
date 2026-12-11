[CmdletBinding()]
param([string] $SettingsPath = (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.gemini\antigravity-cli\settings.json'))
$ErrorActionPreference = 'Stop'
$config = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($config -isnot [pscustomobject]) { throw 'Expected an existing settings JSON object.' }
$required = @{
    agentMode = 'accept-edits'
    toolPermission = 'proceed-in-sandbox'
    enableTerminalSandbox = $true
    allowNonWorkspaceAccess = $false
    artifactReviewPolicy = 'asks-for-review'
    useG1Credits = $false
}
foreach ($key in $required.Keys) {
    $config | Add-Member -NotePropertyName $key -NotePropertyValue $required[$key] -Force
}
if ($null -eq $config.permissions) {
    $config | Add-Member -NotePropertyName permissions -NotePropertyValue ([pscustomobject]@{}) -Force
}
if ($config.permissions -isnot [pscustomobject]) { throw 'Existing permissions need manual review.' }
$ask = @($config.permissions.ask | Where-Object { $_ })
$ask += @('write_file(/Windows)','write_file(/Program Files)','write_file(/ProgramData)',
    'command(regex:(?i).*\b(Format-Volume|Clear-Disk|Initialize-Disk|Remove-Partition|diskpart|takeown)\b.*)')
$config.permissions | Add-Member -NotePropertyName ask -NotePropertyValue @($ask | Select-Object -Unique) -Force
$config | ConvertTo-Json -Depth 100
