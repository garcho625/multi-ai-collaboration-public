[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Install','Sync','Verify','Remove')] [string] $Action = 'Verify',
    [string] $AgyPath,
    [string] $GitPath,
    [ValidateSet('PowerShell7','WindowsPowerShell51')] [string] $PreferredShell = 'PowerShell7'
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$source = Join-Path $root 'skill\multi-ai-collab'
$skillRoot = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.agents\skills'
$target = Join-Path $skillRoot 'multi-ai-collab'
$state = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexMultiAI'
$manifestName = 'install-manifest.json'
$manifestPath = Join-Path $state $manifestName
$machinePath = Join-Path $state 'machine.json'

. (Join-Path $source 'scripts\Process.ps1')
. (Join-Path $source 'scripts\Worktree.ps1')
. (Join-Path $source 'scripts\Isolation.ps1')

. (Join-Path $PSScriptRoot 'MvpPackage.ps1')

Assert-NoReparseAncestor $target
Assert-NoReparseAncestor $state

if ($Action -eq 'Install') {
    if ((Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $state)) { throw 'Installation already exists or conflicts with a local directory.' }
    $official = Resolve-OfficialAgy $AgyPath
    $resolvedGit = Resolve-GitExecutable $GitPath
    $package = Get-PackageManifest $source
    if ($PSCmdlet.ShouldProcess($target, 'Install the user skill and dedicated PC configuration')) {
        [void][IO.Directory]::CreateDirectory($skillRoot)
        [void][IO.Directory]::CreateDirectory($state)
        [void][IO.Directory]::CreateDirectory($target)
        $copied = @()
        try {
            foreach ($entry in $package) {
                $destination = Join-Path $target $entry.path
                [void][IO.Directory]::CreateDirectory((Split-Path $destination))
                [IO.File]::Copy((Join-Path $source $entry.path), $destination, $false)
                $copied += $entry
            }
            Write-NewJson $manifestPath $package
            $machineObj = [ordered]@{
                schema_version = 1
                agy_path = $official
                agy_sha256 = (Get-FileHash -LiteralPath $official -Algorithm SHA256).Hash.ToLowerInvariant()
                preferred_shell = $PreferredShell
                os_build = [Environment]::OSVersion.Version.Build
            }
            if ($resolvedGit) { $machineObj.git_path = $resolvedGit }
            Write-NewJson $machinePath $machineObj
        } catch {
            Remove-OwnedFiles $target $copied
            if (Test-Path -LiteralPath $manifestPath) { [IO.File]::Delete($manifestPath) }
            if (Test-Path -LiteralPath $machinePath) { [IO.File]::Delete($machinePath) }
            if ((Test-Path -LiteralPath $state) -and -not @(Get-ChildItem -LiteralPath $state -Force).Count) {
                [IO.Directory]::Delete($state, $false)
            }
            throw
        }
        'User skill and PC settings installed.'
    }
    return
}

if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or -not (Test-Path -LiteralPath $target -PathType Container)) {
    throw 'No managed MVP installation was found.'
}
$manifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($manifestPath,$script:Utf8))
$installed = Get-PackageManifest $target
if (($manifest | ConvertTo-Json -Depth 6 -Compress) -cne ($installed | ConvertTo-Json -Depth 6 -Compress)) {
    throw 'Skill contents differ from the installed manifest. Inspect the changes before removing or replacing it.'
}

if ($Action -eq 'Sync') {
    $official = Resolve-OfficialAgy $AgyPath
    $existingMachine = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($machinePath,$script:Utf8))
    $resolvedGit = Resolve-GitExecutable $(if ($GitPath) { $GitPath } elseif ($existingMachine.PSObject.Properties['git_path']) { [string]$existingMachine.git_path } else { $null })
    $package = Get-PackageManifest $source
    if ($PSCmdlet.ShouldProcess($target, 'Synchronize installed skill files from repository while preserving local state')) {
        $machineObj = [ordered]@{
            schema_version = 1
            agy_path = $official
            agy_sha256 = (Get-FileHash -LiteralPath $official -Algorithm SHA256).Hash.ToLowerInvariant()
            preferred_shell = [string]$existingMachine.preferred_shell
            os_build = [Environment]::OSVersion.Version.Build
        }
        if ($resolvedGit) { $machineObj.git_path = $resolvedGit }
        Sync-MvpPackage $source $target $manifestPath $machinePath $package $installed $machineObj
        'User skill and PC settings synchronized.'
    }
    return
}

if ($Action -eq 'Verify') {
    & (Join-Path $target 'scripts\Invoke-Agy.ps1') -Action Check
    return
}

if ($PSCmdlet.ShouldProcess($target, 'Remove owned skill files and installation metadata')) {
    Remove-OwnedFiles $target $installed
    [IO.File]::Delete($manifestPath)
    [IO.File]::Delete($machinePath)
    foreach ($name in @('workspaces','approvals','session-policies','worktrees','runs')) {
        $subdirectory = Join-Path $state $name
        if ((Test-Path -LiteralPath $subdirectory -PathType Container) -and
            -not @(Get-ChildItem -LiteralPath $subdirectory -Force).Count) {
            [IO.Directory]::Delete($subdirectory,$false)
        }
    }
    if (-not @(Get-ChildItem -LiteralPath $state -Force).Count) {
        [IO.Directory]::Delete($state, $false)
    } else { Write-Warning 'The local approval receipts, run logs, or worktrees have been retained.' }
    'The skill and PC configuration were removed.'
}
