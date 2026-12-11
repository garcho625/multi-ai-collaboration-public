function Resolve-GitExecutable {
    param([string] $PreferredPath)
    $candidates = [Collections.Generic.List[string]]::new()
    if ($PreferredPath) { $candidates.Add($PreferredPath) }
    $cmd = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $candidates.Add($cmd.Source) }
    foreach ($known in @(
            'C:\Program Files\Git\cmd\git.exe',
            'C:\Program Files\Git\bin\git.exe',
            'C:\Program Files (x86)\Git\cmd\git.exe',
            (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs\Git\cmd\git.exe'))) {
        $candidates.Add($known)
    }
    $ghDesktop = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GitHubDesktop'
    if (Test-Path -LiteralPath $ghDesktop -PathType Container) {
        $apps = Get-ChildItem -LiteralPath $ghDesktop -Directory -Filter 'app-*' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending
        foreach ($app in $apps) {
            $candidates.Add((Join-Path $app.FullName 'resources\app\git\cmd\git.exe'))
        }
    }
    foreach ($candidate in $candidates) {
        if ($candidate -and [IO.Path]::IsPathRooted($candidate) -and
            [IO.Path]::GetFileName($candidate) -ieq 'git.exe' -and
            (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return (Get-Item -LiteralPath $candidate -Force).FullName
        }
    }
    $null
}

function Invoke-Git {
    param([string] $GitExe, [string] $WorkingDir, [string[]] $Arguments)
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $GitExe
    $start.Arguments = ConvertTo-WindowsArguments (@('-c','core.fsmonitor=false','-c','core.untrackedCache=false') + $Arguments)
    $start.WorkingDirectory = $WorkingDir
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $script:Utf8
    $start.StandardErrorEncoding = $script:Utf8
    $process = [Diagnostics.Process]::Start($start)
    try {
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) {
            try { $process.Kill() } catch {}
            throw 'GIT_TIMEOUT: Git command timed out.'
        }
        [pscustomobject]@{
            exit_code = $process.ExitCode
            stdout = $outTask.GetAwaiter().GetResult()
            stderr = $errTask.GetAwaiter().GetResult()
        }
    } finally {
        $process.Dispose()
    }
}

function ConvertTo-NormalizedRelPath {
    param([string] $Path)
    if ($null -eq $Path -or [string]::IsNullOrWhiteSpace($Path)) {
        throw 'INVALID_PATH: Path pattern cannot be empty.'
    }
    $clean = $Path.Replace('\', '/')
    while ($clean.StartsWith('./')) { $clean = $clean.Substring(2) }
    $clean = $clean.TrimEnd('/')
    if (-not $clean -or $clean.StartsWith('/') -or $clean -match '^[A-Za-z]:' -or
        $clean -match '(^|/)\.\.(/|$)' -or $clean -match '[\x00-\x1F]') {
        throw "INVALID_PATH: Relative path pattern is invalid or attempts traversal: $Path"
    }
    $clean
}

function ConvertTo-GlobRegex {
    param([string] $Pattern)
    $norm = ConvertTo-NormalizedRelPath $Pattern
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('^')
    $i = 0
    while ($i -lt $norm.Length) {
        $ch = $norm[$i]
        if ($ch -eq '*') {
            if (($i + 1) -lt $norm.Length -and $norm[$i + 1] -eq '*') {
                if (($i + 2) -lt $norm.Length -and $norm[$i + 2] -eq '/') {
                    [void]$sb.Append('(?:.+/)?')
                    $i += 3
                } else {
                    [void]$sb.Append('.*')
                    $i += 2
                }
            } else {
                [void]$sb.Append('[^/]*')
                $i++
            }
        } elseif ($ch -eq '?') {
            [void]$sb.Append('[^/]')
            $i++
        } else {
            [void]$sb.Append([regex]::Escape([string]$ch))
            $i++
        }
    }
    [void]$sb.Append('$')
    $sb.ToString()
}

function Test-PathMatchesPatterns {
    param([string] $RelativePath, [string[]] $Patterns)
    if (-not $Patterns -or $Patterns.Count -eq 0) { return $false }
    $normPath = ConvertTo-NormalizedRelPath $RelativePath
    foreach ($pattern in $Patterns) {
        $normPat = ConvertTo-NormalizedRelPath $pattern
        $rx = ConvertTo-GlobRegex $normPat
        if ($normPath -imatch $rx) { return $true }
        # Allow a bare directory name (no glob chars) to match files under it.
        if ($normPat -notmatch '[\*\?]' -and $normPath.StartsWith(($normPat + '/'), [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    $false
}

function Get-StaticGlobPrefix {
    param([string] $Pattern)
    $norm = ConvertTo-NormalizedRelPath $Pattern
    $idx = $norm.IndexOfAny([char[]]@('*', '?'))
    if ($idx -lt 0) { return $norm }
    if ($idx -eq 0) { return '' }
    $prefix = $norm.Substring(0, $idx)
    $slash = $prefix.LastIndexOf('/')
    if ($slash -lt 0) { return '' }
    $prefix.Substring(0, $slash)
}

function Test-GlobOverlap {
    param([string] $PatternA, [string] $PatternB)
    $a = ConvertTo-NormalizedRelPath $PatternA
    $b = ConvertTo-NormalizedRelPath $PatternB
    if ($a -ieq $b) { return $true }
    $aWild = $a -match '[\*\?]'
    $bWild = $b -match '[\*\?]'
    if (-not $aWild -and -not $bWild) {
        return ($a.StartsWith(($b + '/'), [StringComparison]::OrdinalIgnoreCase) -or
            $b.StartsWith(($a + '/'), [StringComparison]::OrdinalIgnoreCase))
    }
    if (-not $aWild) { return (Test-GlobOverlap ($a + '/**') $b) }
    if (-not $bWild) { return (Test-GlobOverlap $a ($b + '/**')) }
    $preA = Get-StaticGlobPrefix $a
    $preB = Get-StaticGlobPrefix $b
    if (-not $preA -or -not $preB) { return $true }
    if ($preA -ieq $preB) { return $true }
    if ($preA.StartsWith(($preB + '/'), [StringComparison]::OrdinalIgnoreCase) -or
        $preB.StartsWith(($preA + '/'), [StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    $false
}

function Test-OwnedTargetsProtected {
    param([string] $OwnedPattern, [string] $ProtectedPattern)
    $o = ConvertTo-NormalizedRelPath $OwnedPattern
    $p = ConvertTo-NormalizedRelPath $ProtectedPattern
    if ($o -ieq $p) { return $true }
    if ($o -eq '**' -or $o -eq '*') { return $true }
    if (Test-PathMatchesPatterns $o @($p)) { return $true }
    # If protected is a directory subtree (e.g. .git/** or .codex/**), block any owned pattern inside it.
    $pPre = Get-StaticGlobPrefix $p
    if ($pPre) {
        $oPre = Get-StaticGlobPrefix $o
        if ($oPre -and ($oPre -ieq $pPre -or $oPre.StartsWith(($pPre + '/'), [StringComparison]::OrdinalIgnoreCase))) {
            return $true
        }
    }
    $false
}

function Get-HooksFingerprint {
    param([string] $GitCommonDir)
    $hooksDir = Join-Path $GitCommonDir 'hooks'
    if (-not (Test-Path -LiteralPath $hooksDir -PathType Container)) { return '' }
    $entries = @(Get-ChildItem -LiteralPath $hooksDir -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '*.sample' } |
        Sort-Object Name |
        ForEach-Object {
            $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            "$($_.Name)=$h"
        })
    $entries -join "`n"
}

function Get-SystemSettingsSha256 {
    $path = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.gemini\antigravity-cli\settings.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-GitOutput {
    param([string] $GitExe, [string] $Directory, [string[]] $Arguments)
    $result = Invoke-Git $GitExe $Directory $Arguments
    if ($result.exit_code -ne 0) { throw 'GIT_INSPECTION_FAILED: A required Git inspection failed.' }
    $result.stdout
}

function Get-WorkspaceFileHashes {
    param([string] $GitExe, [string] $Directory, [switch] $IgnoredOnly)
    $arguments = if ($IgnoredOnly) { @('ls-files','-z','--others','--ignored','--exclude-standard') }
        else { @('ls-files','-z','--cached','--others') }
    $hashes = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($relative in ((Get-GitOutput $GitExe $Directory $arguments) -split '\x00')) {
        if (-not $relative) { continue }
        $name = ConvertTo-NormalizedRelPath $relative
        $file = Join-Path $Directory $name
        Assert-NoReparseAncestor $file
        if (Test-Path -LiteralPath $file -PathType Container) {
            throw 'GIT_INSPECTION_FAILED: A Git entry is a directory or submodule.'
        }
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            $hashes[$name] = (Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash
        } else { $hashes[$name] = '<missing>' }
    }
    return ,$hashes
}

function Compare-WorkspaceFileHashes {
    param($Before, $After)
    foreach ($name in (@($Before.Keys) + @($After.Keys) | Sort-Object -Unique)) {
        if (-not $Before.ContainsKey($name) -or -not $After.ContainsKey($name) -or $Before[$name] -cne $After[$name]) { $name }
    }
}

function Get-GitRepoSnapshot {
    param([string] $GitExe, [string] $ProjectRoot)
    $sysHash = Get-SystemSettingsSha256
    if (-not $GitExe) {
        return [pscustomobject]@{
            is_git_repo = $false; git_common_dir = $null; head_commit = $null
            local_config_sha256 = ''; hooks_fingerprint = ''; main_status_lines = @()
            system_settings_sha256 = $sysHash
        }
    }
    $top = Invoke-Git $GitExe $ProjectRoot @('rev-parse', '--is-inside-work-tree')
    if ($top.exit_code -ne 0 -or $top.stdout.Trim() -cne 'true') {
        return [pscustomobject]@{
            is_git_repo = $false; git_common_dir = $null; head_commit = $null
            local_config_sha256 = ''; hooks_fingerprint = ''; main_status_lines = @()
            system_settings_sha256 = $sysHash
        }
    }
    $headCommit = (Get-GitOutput $GitExe $ProjectRoot @('rev-parse','--verify','HEAD')).Trim()
    $commonDir = (Get-GitOutput $GitExe $ProjectRoot @('rev-parse','--path-format=absolute','--git-common-dir')).Trim()
    $cfgHash = Get-TextSha256 (Get-GitOutput $GitExe $ProjectRoot @('config','--local','--list'))
    [pscustomobject]@{
        is_git_repo = $true; git_common_dir = $commonDir; head_commit = $headCommit
        local_config_sha256 = $cfgHash; hooks_fingerprint = Get-HooksFingerprint $commonDir
        main_file_hashes = Get-WorkspaceFileHashes $GitExe $ProjectRoot
        main_index = Get-TextSha256 (Get-GitOutput $GitExe $ProjectRoot @('ls-files','--stage','-z'))
        main_symbolic_head = (Get-GitOutput $GitExe $ProjectRoot @('rev-parse','--symbolic-full-name','HEAD')).Trim()
        refs = @((Get-GitOutput $GitExe $ProjectRoot @('for-each-ref','--format=%(refname) %(objectname)')) -split '\r?\n')
        system_settings_sha256 = $sysHash
    }
}

function New-WorkerWorktree {
    param([string] $GitExe, [string] $ProjectRoot, [string] $StateDirectory, [string] $JobId,
        [string] $CallId, [string] $BranchPrefix = 'collab/', [string] $ApprovedBase, [bool] $AllowProjectExtensions = $true)
    if (-not $GitExe) { throw 'GIT_UNAVAILABLE: Git executable is required for worktree isolation.' }
    $head = Invoke-Git $GitExe $ProjectRoot @('rev-parse', '--verify', 'HEAD')
    if ($head.exit_code -ne 0) {
        throw 'GIT_NO_HEAD: Project must be a Git repository with at least one commit for worktree isolation.'
    }
    $baseCommit = $head.stdout.Trim()
    if ($ApprovedBase -and $baseCommit -cne $ApprovedBase) { throw 'APPROVAL_REQUIRED: The approved Git base changed.' }
    $baseDir = Join-Path (Join-Path $StateDirectory 'worktrees') $JobId
    $wtPath = Join-Path $baseDir $CallId
    $tmpPath = Join-Path $baseDir ($CallId + '-tmp')
    Assert-NoReparseAncestor $baseDir
    [void][IO.Directory]::CreateDirectory($baseDir)
    [void][IO.Directory]::CreateDirectory($tmpPath)
    $safeCall = $CallId -replace '[^a-zA-Z0-9._-]', '-'
    $branch = "$BranchPrefix$($JobId.Substring(0,8))/$safeCall"
    $arguments = @('worktree','add','-b',$branch,$wtPath,$baseCommit)
    if (-not $AllowProjectExtensions) {
        $tracked = Get-GitOutput $GitExe $ProjectRoot @('ls-tree','-r','-z','--name-only',$baseCommit)
        if (@(($tracked -split '\x00') | Where-Object {
            $_ -match '(?i)(^|/)(\.agents|\.gemini|\.antigravity|skills|plugins)(/|$)|(^|/)(\.mcp\.json|mcp_config\.json|hooks\.json|\.gitattributes)$'
        }).Count) { throw 'PROJECT_EXTENSIONS_BLOCKED: The committed checkout contains disabled extension or attribute files.' }
        $arguments = @('-c','core.hooksPath=NUL') + $arguments
    }
    $add = Invoke-Git $GitExe $ProjectRoot $arguments
    if ($add.exit_code -ne 0) {
        throw 'WORKTREE_CREATE_FAILED: Git could not create the independent worker worktree.'
    }
    Assert-NoReparseAncestor $wtPath
    $actual = (Get-GitOutput $GitExe $wtPath @('rev-parse','--show-toplevel')).Trim()
    $common = (Get-GitOutput $GitExe $wtPath @('rev-parse','--path-format=absolute','--git-common-dir')).Trim()
    $originCommon = (Get-GitOutput $GitExe $ProjectRoot @('rev-parse','--path-format=absolute','--git-common-dir')).Trim()
    if ([IO.Path]::GetFullPath($actual) -ine [IO.Path]::GetFullPath($wtPath) -or
        [IO.Path]::GetFullPath($wtPath) -ieq [IO.Path]::GetFullPath($ProjectRoot) -or
        $common -ine $originCommon -or (Get-GitOutput $GitExe $wtPath @('rev-parse','HEAD')).Trim() -cne $baseCommit) {
        throw 'WORKTREE_INVALID: The independent worker checkout could not be verified.'
    }
    [pscustomobject]@{
        path = (Get-Item -LiteralPath $wtPath -Force).FullName
        temp_dir = (Get-Item -LiteralPath $tmpPath -Force).FullName
        branch = $branch
        base_commit = $baseCommit
    }
}

function Remove-WorkerWorktree {
    param([string] $GitExe, [string] $ProjectRoot, [string] $WorktreePath, [string] $BranchName,
        [string] $TempDir)
    $removed = $true
    if ($GitExe -and $WorktreePath -and (Test-Path -LiteralPath $WorktreePath)) {
        $res = Invoke-Git $GitExe $ProjectRoot @('worktree', 'remove', '--force', $WorktreePath)
        if ($res.exit_code -ne 0) { $removed = $false }
    }
    if ($removed -and $GitExe -and $BranchName) {
        [void](Invoke-Git $GitExe $ProjectRoot @('branch', '-D', $BranchName))
    }
    if ($removed -and $TempDir -and (Test-Path -LiteralPath $TempDir)) {
        try {
            Assert-NoReparseAncestor $TempDir
            # Leave nonempty worker temp contents for inspection.
            [IO.Directory]::Delete($TempDir, $false)
        } catch {}
    }
    $removed
}

function Get-WorktreeFileContentFinding {
    param([string] $Path)
    $limit=524288
    try {
        $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try {
            if ($stream.Length -gt $limit) { return 'size_limit' }
            $bytes=[byte[]]::new([int]$stream.Length+1)
            $read=0
            while ($read -lt $bytes.Length) {
                $count=$stream.Read($bytes,$read,[math]::Min(8192,$bytes.Length-$read))
                if (-not $count) { break }
                $read+=$count
            }
            if ($read -ne $bytes.Length-1 -or $stream.Length -ne $read) { return 'file_changed' }
        } finally { $stream.Dispose() }
        $encoding=$script:Utf8
        $offset=0
        if ($read -ge 2 -and (($bytes[0] -eq 255 -and $bytes[1] -eq 254) -or
            ($bytes[0] -eq 254 -and $bytes[1] -eq 255))) {
            $encoding=[Text.UnicodeEncoding]::new(($bytes[0] -eq 254),$false,$true)
            $offset=2
        } elseif ($read -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) { $offset=3 }
        $content=$encoding.GetString($bytes,$offset,$read-$offset)
        if ($content -match '[\x00-\x08\x0B\x0C\x0E-\x1F]') { return 'unsupported_content' }
        Get-CollabContentFinding $content -SecretOnly
    } catch [IO.FileNotFoundException] { return }
    catch [IO.DirectoryNotFoundException] { return }
    catch [Text.DecoderFallbackException] { 'unsupported_encoding' }
    catch { 'read_failed' }
}

function Inspect-WorkerChanges {
    param([string] $GitExe, [string] $ProjectRoot, [string] $WorktreePath, $BeforeSnapshot,
        [string[]] $OwnedPaths, [string[]] $ProtectedPaths, [bool] $ReadOnlyMode = $false,
        [string] $BaseCommit = $null, $WorkerIgnoredBaseline, [string[]] $ExpectedWorkerRefs = @(), $WorkerFileBaseline)
    if ($null -eq $WorkerIgnoredBaseline) { $WorkerIgnoredBaseline = @{} }
    $changedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $gitMetaViolations = [Collections.Generic.List[string]]::new()
    $externalChanges = [Collections.Generic.List[string]]::new()
    $secretViolations = [Collections.Generic.List[string]]::new()
    $unverifiedContent = [Collections.Generic.List[object]]::new()
    $diffStat = ''

    $effectiveBase = if ($BaseCommit) { $BaseCommit } else { $BeforeSnapshot.head_commit }
    if (-not $GitExe -or -not $BeforeSnapshot.is_git_repo -or -not $effectiveBase) {
        throw 'GIT_INSPECTION_FAILED: The Git baseline is unavailable.'
    }
    Assert-NoReparseAncestor $WorktreePath
    $workerCommon = (Get-GitOutput $GitExe $WorktreePath @('rev-parse','--path-format=absolute','--git-common-dir')).Trim()
    if ($workerCommon -ine $BeforeSnapshot.git_common_dir) { throw 'GIT_INSPECTION_FAILED: Worker Git metadata points to a different repository.' }
    $wtHead = (Get-GitOutput $GitExe $WorktreePath @('rev-parse','--verify','HEAD')).Trim()
    if ($wtHead -cne $effectiveBase) { $gitMetaViolations.Add('WORKER_HEAD_CHANGED') }
    foreach ($cmd in @(
        @('diff','--no-ext-diff','--no-textconv','--no-renames','--name-only','-z',$effectiveBase,'--'),
        @('diff','--cached','--no-ext-diff','--no-textconv','--no-renames','--name-only','-z',$effectiveBase,'--'),
        @('ls-files','-z','--others','--exclude-standard'))) {
        foreach ($name in ((Get-GitOutput $GitExe $WorktreePath $cmd) -split '\x00')) {
            if ($name) { [void]$changedSet.Add((ConvertTo-NormalizedRelPath $name)) }
        }
    }
    $ignored = Get-WorkspaceFileHashes $GitExe $WorktreePath -IgnoredOnly
    $ignoredChanges = @(Compare-WorkspaceFileHashes $WorkerIgnoredBaseline $ignored)
    if ($null -ne $WorkerFileBaseline) {
        $workerFiles = Get-WorkspaceFileHashes $GitExe $WorktreePath
        foreach ($name in (Compare-WorkspaceFileHashes $WorkerFileBaseline $workerFiles)) {
            if ($name -notin $ignoredChanges) { [void]$changedSet.Add($name) }
        }
    }
    $diffStat = (Get-GitOutput $GitExe $WorktreePath @('diff','--no-ext-diff','--no-textconv','--stat',$effectiveBase,'--')).Trim()
    $after = Get-GitRepoSnapshot $GitExe $ProjectRoot
    if ($after.head_commit -cne $BeforeSnapshot.head_commit -or $after.main_symbolic_head -cne $BeforeSnapshot.main_symbolic_head) {
        $gitMetaViolations.Add('ORIGINAL_HEAD_CHANGED')
    }
    if ($after.main_index -cne $BeforeSnapshot.main_index) { $gitMetaViolations.Add('ORIGINAL_INDEX_CHANGED') }
    if ($after.local_config_sha256 -cne $BeforeSnapshot.local_config_sha256) { $gitMetaViolations.Add('GIT_LOCAL_CONFIG_CHANGED') }
    if ($after.hooks_fingerprint -cne $BeforeSnapshot.hooks_fingerprint) { $gitMetaViolations.Add('GIT_HOOKS_CHANGED') }
    $extraRefs = @($after.refs | Where-Object { $_ -cnotin $BeforeSnapshot.refs -and $_ -cnotin $ExpectedWorkerRefs })
    $missingRefs = @($BeforeSnapshot.refs | Where-Object { $_ -cnotin $after.refs })
    if ($extraRefs.Count -or $missingRefs.Count) { $gitMetaViolations.Add('GIT_REFS_CHANGED') }
    foreach ($file in (Compare-WorkspaceFileHashes $BeforeSnapshot.main_file_hashes $after.main_file_hashes)) {
        $externalChanges.Add($file)
    }

    $afterSysHash = Get-SystemSettingsSha256
    $systemConfigChanged = $afterSysHash -cne $BeforeSnapshot.system_settings_sha256

    $changedFiles = @($changedSet | Sort-Object)
    $inScope = [Collections.Generic.List[string]]::new()
    $outOfScope = [Collections.Generic.List[string]]::new()
    $protectedHits = [Collections.Generic.List[string]]::new()

    foreach ($rel in $ignoredChanges) {
        if (($ProtectedPaths -and (Test-PathMatchesPatterns $rel $ProtectedPaths)) -or
            $ReadOnlyMode -or -not (Test-PathMatchesPatterns $rel $OwnedPaths)) { $outOfScope.Add($rel) }
    }
    foreach ($rel in $changedFiles) {
        if ($ProtectedPaths -and (Test-PathMatchesPatterns $rel $ProtectedPaths)) {
            $protectedHits.Add($rel)
            $outOfScope.Add($rel)
        } elseif ($ReadOnlyMode) {
            $outOfScope.Add($rel)
        } elseif ($OwnedPaths -and (Test-PathMatchesPatterns $rel $OwnedPaths)) {
            $inScope.Add($rel)
        } else {
            $outOfScope.Add($rel)
        }
        $full = Join-Path $WorktreePath ($rel.Replace('/', '\'))
        Assert-NoReparseAncestor $full
        $finding=Get-WorktreeFileContentFinding $full
        if ($finding -eq 'sensitive') { $secretViolations.Add($rel) }
        elseif ($finding) { $unverifiedContent.Add(@{path=$rel;reason=$finding}) }
    }

    $scopePassed = ($outOfScope.Count -eq 0) -and ($protectedHits.Count -eq 0) -and
        ($externalChanges.Count -eq 0) -and ($gitMetaViolations.Count -eq 0) -and (-not $systemConfigChanged)
    $inspectionComplete=($unverifiedContent.Count -eq 0)
    $secretsPassed=if ($secretViolations.Count) { $false } elseif ($inspectionComplete) { $true } else { $null }
    $applyEligible = (-not $ReadOnlyMode) -and $inspectionComplete -and $scopePassed -and $secretsPassed -and ($inScope.Count -gt 0)

    [pscustomobject]@{
        worktree_path = $WorktreePath
        changed_files = $changedFiles
        in_scope_files = $inScope.ToArray()
        out_of_scope_files = $outOfScope.ToArray()
        protected_violations = $protectedHits.ToArray()
        external_repo_changes = $externalChanges.ToArray()
        git_metadata_violations = $gitMetaViolations.ToArray()
        system_config_changed = $systemConfigChanged
        secret_violations = $secretViolations.ToArray()
        ignored_changes = $ignoredChanges
        inspection_complete = $inspectionComplete
        unverified_content = $unverifiedContent.ToArray()
        diff_stat = $diffStat
        scope_passed = $scopePassed
        secrets_passed = $secretsPassed
        apply_eligible = $applyEligible
    }
}
