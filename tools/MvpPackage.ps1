function Get-PlainTree {
    param([string] $Directory)
    foreach ($item in Get-ChildItem -LiteralPath $Directory -Force) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing a tree containing a reparse point.' }
        if ($item.PSIsContainer) { Get-PlainTree $item.FullName } else { $item }
    }
}

function Get-PackageManifest {
    param([string] $Directory)
    @(Get-PlainTree $Directory | Sort-Object FullName | ForEach-Object {
        [ordered]@{
            path = $_.FullName.Substring($Directory.Length + 1).Replace('\','/')
            sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
    })
}

function Write-NewJson {
    param([string] $Path, $Object, [switch] $Replace)
    $mode = if ($Replace) { [IO.FileMode]::Create } else { [IO.FileMode]::CreateNew }
    $stream = [IO.File]::Open($Path, $mode)
    try {
        $bytes = $script:Utf8.GetBytes(($Object | ConvertTo-Json -Depth 8) + [Environment]::NewLine)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
}

function Remove-OwnedFiles {
    param([string] $Directory, $Files)
    foreach ($entry in $Files) {
        $full = Join-Path $Directory $entry.path
        if (Test-Path -LiteralPath $full) { [IO.File]::Delete($full) }
    }
    # Traverse only our non-reparse directories and remove only empty ones.
    if (Test-Path -LiteralPath $Directory) {
        Get-ChildItem -LiteralPath $Directory -Directory -Recurse -Force |
            Sort-Object { $_.FullName.Length } -Descending |
            ForEach-Object {
                if (@(Get-ChildItem -LiteralPath $_.FullName -Force).Count -eq 0) {
                    [IO.Directory]::Delete($_.FullName, $false)
                }
            }
        if (@(Get-ChildItem -LiteralPath $Directory -Force).Count -eq 0) {
            [IO.Directory]::Delete($Directory, $false)
        }
    }
}

function Sync-MvpPackage {
    param($Source, $Target, $ManifestPath, $MachinePath, $Package, $Installed, $MachineObj,
        [scriptblock] $MoveDirectory = {param($From,$To) [IO.Directory]::Move($From,$To)},
        [scriptblock] $ReplaceFile = {param($From,$To,$Backup) [IO.File]::Replace($From,$To,$Backup)})
    $id = [guid]::NewGuid().ToString('N')
    $staged = "$target.stage.$id"
    $previous = "$target.backup.$id"
    $manifestStage = "$manifestPath.$id.new"
    $machineStage = "$machinePath.$id.new"
    $manifestBackup = "$manifestPath.$id.bak"
    $machineBackup = "$machinePath.$id.bak"
    $copied = @()
    $oldMoved = $false
    $newMoved = $false
    try {
        [void][IO.Directory]::CreateDirectory($staged)
        foreach ($entry in $package) {
            $destination = Join-Path $staged $entry.path
            [void][IO.Directory]::CreateDirectory((Split-Path $destination))
            [IO.File]::Copy((Join-Path $source $entry.path), $destination, $false)
            $copied += $entry
        }
        if (($package | ConvertTo-Json -Depth 6 -Compress) -cne ((Get-PackageManifest $staged) | ConvertTo-Json -Depth 6 -Compress)) {
            throw 'Staged skill does not match repository files.'
        }
        Write-NewJson $manifestStage $package
        Write-NewJson $machineStage $machineObj
        & $MoveDirectory $target $previous
        $oldMoved = $true
        & $MoveDirectory $staged $target
        $newMoved = $true
        & $ReplaceFile $manifestStage $manifestPath $manifestBackup
        & $ReplaceFile $machineStage $machinePath $machineBackup
    } catch {
        $cause = $_
        $rollbackErrors = [Collections.Generic.List[string]]::new()
        foreach ($restore in @(@($manifestBackup,$manifestPath),@($machineBackup,$machinePath))) {
            if (Test-Path -LiteralPath $restore[0]) {
                try { & $ReplaceFile $restore[0] $restore[1] ([NullString]::Value) }
                catch { $rollbackErrors.Add('metadata') }
            }
        }
        try { if ($newMoved) { & $MoveDirectory $target $staged } }
        catch { $rollbackErrors.Add('new_skill') }
        try { if ($oldMoved) { & $MoveDirectory $previous $target } }
        catch { $rollbackErrors.Add('old_skill') }
        if ($rollbackErrors.Count) {
            throw "SYNC_ROLLBACK_FAILED: Backup ID $id; failed parts: $($rollbackErrors -join ', ')."
        }
        throw $cause
    } finally {
        try {
            if (Test-Path -LiteralPath $staged) { Remove-OwnedFiles $staged $copied }
        } catch { Write-Warning "Staging cleanup failed for backup ID $id." }
        [IO.File]::Delete($manifestStage)
        [IO.File]::Delete($machineStage)
    }
    try {
        Remove-OwnedFiles $previous $installed
        [IO.File]::Delete($manifestBackup)
        [IO.File]::Delete($machineBackup)
    } catch { Write-Warning 'Sync completed; an old installation backup was retained.' }
}
