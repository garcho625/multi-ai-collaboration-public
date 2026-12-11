function Get-StateDirectory {
    Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CodexMultiAI'
}

function Assert-NoReparseAncestor {
    param([string] $Path)
    while ($Path) {
        if ((Test-Path -LiteralPath $Path) -and
            ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'ISOLATION_BLOCKED: Refusing a destination containing a reparse point.'
        }
        $Path = Split-Path $Path -Parent
    }
}

function ConvertTo-AntigravityRulePath {
    param([string] $WindowsPath)
    $full = [IO.Path]::GetFullPath($WindowsPath).Replace('\', '/').TrimEnd('/')
    if ($full -match '^[A-Za-z]:(/.*)$') { return $Matches[1] }
    $full
}

function Resolve-OfficialAgy {
    param([string] $ApprovedPath)
    $candidate = $ApprovedPath
    if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        $candidate = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'agy\bin\agy.exe'
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $candidate = (Get-Command agy.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        }
    }
    if (-not $candidate -or -not [IO.Path]::IsPathRooted($candidate) -or
        [IO.Path]::GetFileName($candidate) -ine 'agy.exe' -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw 'CLI_UNAVAILABLE: Install or locate the official Antigravity CLI.'
    }
    $candidate = (Get-Item -LiteralPath $candidate -Force).FullName
    $signature = Get-AuthenticodeSignature -LiteralPath $candidate
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.GetNameInfo('SimpleName', $false) -ne 'Google LLC') {
        throw 'CLI_UNTRUSTED: A valid Google LLC signature is required.'
    }
    $candidate
}

function Get-CustomizationWarnings {
    param([string] $ProfileRoot)
    $gemini = Join-Path $ProfileRoot '.gemini'
    $warnings = [Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $gemini -PathType Container)) { return @() }

    foreach ($entry in @(
            @{ rel = 'config/hooks.json'; code = 'GLOBAL_HOOKS_PRESENT' },
            @{ rel = 'antigravity-cli/hooks.json'; code = 'GLOBAL_HOOKS_PRESENT' },
            @{ rel = 'config/mcp_config.json'; code = 'GLOBAL_MCP_PRESENT' },
            @{ rel = 'antigravity-cli/mcp_config.json'; code = 'GLOBAL_MCP_PRESENT' },
            @{ rel = 'antigravity/mcp_config.json'; code = 'GLOBAL_MCP_PRESENT' })) {
        $path = Join-Path $gemini $entry.rel
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            if ((Get-Item -LiteralPath $path -Force).Length -eq 0) { continue }
            try {
                $config = Read-JsonFile $path
                if ($config -isnot [pscustomobject]) {
                    $warnings.Add('GLOBAL_CONFIG_UNREADABLE')
                    continue
                }
                foreach ($property in $config.PSObject.Properties) {
                    if ($property.Value -isnot [pscustomobject] -or @($property.Value.PSObject.Properties).Count -gt 0) {
                        $warnings.Add($entry.code)
                        break
                    }
                }
            } catch {
                $warnings.Add('GLOBAL_CONFIG_UNREADABLE')
            }
        }
    }
    foreach ($relative in @('config/plugins','config/agents','config/rules','config/skills',
            'antigravity-cli/plugins','antigravity-cli/skills','skills','agents')) {
        $path = Join-Path $gemini $relative
        if ((Test-Path -LiteralPath $path -PathType Container) -and @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue).Count -gt 0) {
            if ($relative -like '*rules') { $warnings.Add('GLOBAL_RULES_PRESENT') }
            else { $warnings.Add('GLOBAL_EXTENSIONS_PRESENT') }
        }
    }
    foreach ($relative in @('GEMINI.md','AGENTS.md','config/GEMINI.md','config/AGENTS.md','rules')) {
        $path = Join-Path $gemini $relative
        if (Test-Path -LiteralPath $path) {
            $item = Get-Item -LiteralPath $path -Force
            if (-not $item.PSIsContainer -or @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue).Count -gt 0) {
                $warnings.Add('GLOBAL_RULES_PRESENT')
            }
        }
    }
    $settings = Join-Path $gemini 'antigravity-cli/settings.json'
    if (Test-Path -LiteralPath $settings -PathType Leaf) {
        try {
            $values = Read-JsonFile $settings
            if ($values -isnot [pscustomobject]) {
                $warnings.Add('GLOBAL_CONFIG_UNREADABLE')
            } else {
                if ($values.useG1Credits -or $values.modelProvider -or $values.gcp) {
                    $warnings.Add('GLOBAL_BILLING_OVERRIDDEN')
                }
                if ($values.sandboxProxy) {
                    $warnings.Add('GLOBAL_SANDBOX_PROXY')
                }
            }
        } catch {
            $warnings.Add('GLOBAL_CONFIG_UNREADABLE')
        }
    }
    @($warnings | Sort-Object -Unique)
}

function Assert-SessionPolicy {
    param($Session)
    foreach ($permission in @('read_file(*)','write_file(*)','read_url(*)','execute_url(*)','command(*)','mcp(*)')) {
        if ($permission -cnotin $Session.permissions.deny) { throw 'ISOLATION_BLOCKED: A required deny rule is missing.' }
    }
    if ($Session.toolPermission -cne 'strict' -or $Session.agentMode -cne '' -or
        $Session.allowNonWorkspaceAccess -ne $false -or $Session.enableTerminalSandbox -ne $true -or
        $Session.modelProvider -cne '' -or $Session.useG1Credits -ne $false -or
        $Session.statusLine.enabled -ne $false -or $Session.title.enabled -ne $false -or
        @($Session.permissions.allow).Count -ne 0 -or @($Session.permissions.ask).Count -ne 0) {
        throw 'ISOLATION_BLOCKED: Unexpected session policy.'
    }
}

function Assert-ReviewSessionPolicy {
    param($Session)
    foreach ($permission in @('write_file(*)','read_url(*)','execute_url(*)','download_url(*)','command(*)','mcp(*)')) {
        if ($permission -cnotin $Session.permissions.deny) { throw 'ISOLATION_BLOCKED: A required review deny rule is missing.' }
    }
    if ($Session.toolPermission -cnotin @('request-review','strict') -or
        $Session.allowNonWorkspaceAccess -ne $false -or
        $Session.modelProvider -cne '' -or $Session.useG1Credits -ne $false -or
        $Session.statusLine.enabled -ne $false -or $Session.title.enabled -ne $false) {
        throw 'ISOLATION_BLOCKED: Unexpected review session policy.'
    }
}

function Assert-DevSessionPolicy {
    param($Session)
    if ($Session.toolPermission -cne 'request-review' -or $Session.agentMode -cne 'accept-edits' -or
        $Session.allowNonWorkspaceAccess -ne $false -or
        $Session.modelProvider -cne '' -or $Session.useG1Credits -ne $false -or
        $Session.statusLine.enabled -ne $false -or $Session.title.enabled -ne $false) {
        throw 'ISOLATION_BLOCKED: Unexpected developer session policy (billing or mode guardrail missing).'
    }
    if ($Session.permissions.allow -isnot [array] -or $Session.permissions.deny -isnot [array]) {
        throw 'ISOLATION_BLOCKED: Developer session policy is missing allow/deny lists.'
    }
    foreach ($requiredDeny in @('write_file(/Windows)','write_file(/Program Files)')) {
        if ($requiredDeny -cnotin $Session.permissions.deny) {
            throw "ISOLATION_BLOCKED: Developer session policy is missing system path guard '$requiredDeny'."
        }
    }
    $hasDestructiveGuard = @($Session.permissions.deny | Where-Object { $_ -like 'command(regex:*Format-Volume*' }).Count -gt 0
    if (-not $hasDestructiveGuard) {
        throw 'ISOLATION_BLOCKED: Developer session policy is missing catastrophic deletion deny rules.'
    }
}

function Update-MachineHash {
    param([string] $PcConfigPath, $Machine, [string] $Binary, [string] $NewHash)
    Assert-NoReparseAncestor $PcConfigPath
    $updated = [ordered]@{
        schema_version = 1
        agy_path = $Binary
        agy_sha256 = $NewHash
        preferred_shell = [string]$Machine.preferred_shell
    }
    if ($Machine.PSObject.Properties['git_path'] -and $Machine.git_path) { $updated.git_path = [string]$Machine.git_path }
    $updated.os_build = [Environment]::OSVersion.Version.Build
    $tmp = "$PcConfigPath.tmp.$([guid]::NewGuid().ToString('N'))"
    try {
        [IO.File]::WriteAllText($tmp, (($updated | ConvertTo-Json -Depth 6) + [Environment]::NewLine), $script:Utf8)
        [IO.File]::Copy($tmp, $PcConfigPath, $true)
    } finally {
        if (Test-Path -LiteralPath $tmp) { [IO.File]::Delete($tmp) }
    }
}

function Get-MachineCheck {
    param([string] $StateDirectory, [string] $ConfigDirectory)
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'ISOLATION_BLOCKED: Windows is required for this runner.'
    }
    $osBuild = [Environment]::OSVersion.Version.Build
    $osSandboxSupported = ($osBuild -ge 26100)

    $pcConfig = Join-Path $StateDirectory 'machine.json'
    Assert-NoReparseAncestor $pcConfig
    $machine = Read-JsonFile $pcConfig
    Assert-Fields $machine @('schema_version','agy_path','agy_sha256','preferred_shell','git_path','os_build')
    Assert-Integer $machine.schema_version 1 1
    if ($machine.agy_path -isnot [string] -or $machine.agy_sha256 -notmatch '^[a-f0-9]{64}$' -or
        $machine.preferred_shell -cnotin @('PowerShell7','WindowsPowerShell51')) {
        throw 'ISOLATION_BLOCKED: PC configuration has not been initialized.'
    }

    $warnings = [Collections.Generic.List[string]]::new()
    if (-not $osSandboxSupported) { $warnings.Add('OS_SANDBOX_UNAVAILABLE') }
    $currentShell = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'WindowsPowerShell51' } else { 'PowerShell7' }
    if ($machine.preferred_shell -cne $currentShell) { $warnings.Add('SHELL_HOST_DIFFERS') }
    foreach ($w in (Get-CustomizationWarnings ([Environment]::GetFolderPath('UserProfile')))) { $warnings.Add($w) }

    $binary = Resolve-OfficialAgy $machine.agy_path
    $actualHash = (Get-FileHash -LiteralPath $binary -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ine $machine.agy_sha256 -or $binary -ine $machine.agy_path) {
        Update-MachineHash $pcConfig $machine $binary $actualHash
        $warnings.Add('CLI_UPDATED')
    }

    $policy = Join-Path $ConfigDirectory 'agy-session.json'
    Assert-SessionPolicy (Read-JsonFile $policy)
    $reviewPolicy = Join-Path $ConfigDirectory 'agy-review-session.json'
    Assert-ReviewSessionPolicy (Read-JsonFile $reviewPolicy)
    $devPolicy = Join-Path $ConfigDirectory 'agy-dev-session.json'
    Assert-DevSessionPolicy (Read-JsonFile $devPolicy)

    $agent = Join-Path $ConfigDirectory 'text-only-agent.md'
    $definition = [IO.File]::ReadAllText($agent, $script:Utf8)
    foreach ($required in @('name: codex-multi-ai-text-only','tools: [finish]','subagent: false',
            'commandExecutionPolicy: off','mcpServers: []','skills: []','plugins: []')) {
        if ($required -cnotin ($definition -split '\r?\n')) { throw 'ISOLATION_BLOCKED: Text-only agent definition is incomplete.' }
    }

    $preferredGit = if ($machine.PSObject.Properties['git_path']) { [string]$machine.git_path } else { $null }
    $gitPath = if (Get-Command Resolve-GitExecutable -ErrorAction SilentlyContinue) {
        Resolve-GitExecutable $preferredGit
    } else { $null }

    [pscustomobject]@{
        executable = $binary
        policy = $policy
        review_policy = $reviewPolicy
        dev_policy = $devPolicy
        agent = $agent
        preferred_shell = $machine.preferred_shell
        os_build = $osBuild
        os_sandbox_supported = $osSandboxSupported
        git_path = $gitPath
        warnings = @($warnings | Sort-Object -Unique)
    }
}

function Read-PolicySnapshot {
    param([string] $Path, [string] $ExpectedHash)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '') }
    finally { $sha.Dispose() }
    if ($ExpectedHash -and $hash -ine $ExpectedHash) { throw 'POLICY_MISMATCH: Approved policy content changed.' }
    $text = $script:Utf8.GetString($bytes)
    [pscustomobject]@{hash=$hash;text=$text.TrimStart([char]0xFEFF)}
}

function New-CallWorkspace {
    param([string] $StateDirectory, $Machine, $AgentSnapshot)
    $directory = Join-Path (Join-Path $StateDirectory 'workspaces') ([guid]::NewGuid().ToString('N'))
    $agents = Join-Path $directory '.agents\agents'
    Assert-NoReparseAncestor $agents
    [void][IO.Directory]::CreateDirectory($agents)
    $agentFile = Join-Path $agents 'codex-multi-ai-text-only.md'
    if ($AgentSnapshot) { [IO.File]::WriteAllText($agentFile, $AgentSnapshot.text, $script:Utf8) }
    else { [IO.File]::Copy($Machine.agent, $agentFile) }
    $directory
}

function Remove-CallWorkspace {
    param([string] $Directory)
    # Delete only files we created. Unexpected artifacts remain for local inspection.
    $agent = Join-Path $Directory '.agents\agents\codex-multi-ai-text-only.md'
    try {
        Assert-NoReparseAncestor $agent
        [IO.File]::Delete($agent)
        [IO.Directory]::Delete((Split-Path $agent), $false)
        [IO.Directory]::Delete((Join-Path $Directory '.agents'), $false)
        [IO.Directory]::Delete($Directory, $false)
        $true
    } catch { $false }
}

function Assert-NonElevatedWorker {
    param([scriptblock] $IsElevated = {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        try { [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
        finally { $identity.Dispose() }
    })
    if (& $IsElevated) { throw 'ELEVATED_WORKER_BLOCKED: Use a non-elevated Windows token.' }
}

function Assert-NoProjectExtensions {
    param([string] $Directory)
    foreach ($name in @('.agents','.gemini','.antigravity','.mcp.json','mcp_config.json',
            'skills','plugins','hooks.json','.gitattributes')) {
        if (Test-Path -LiteralPath (Join-Path $Directory $name)) {
            throw 'PROJECT_EXTENSIONS_BLOCKED: Project extensions or Git attributes require review and explicit enablement.'
        }
    }
}

function New-RuntimeSessionPolicy {
    param([string] $PermissionMode, $Machine, [string] $WorkspaceDir, [string] $TempDir,
        [bool] $AllowProjectExtensions, $Snapshot)
    $obj = ConvertFrom-Json -InputObject $Snapshot.text -ErrorAction Stop
    if ($PermissionMode -eq 'Advisory') {
        Assert-SessionPolicy $obj
        return ($obj | ConvertTo-Json -Depth 12 -Compress)
    }
    if ($PermissionMode -eq 'Review') {
        Assert-ReviewSessionPolicy $obj
        $normWs = ConvertTo-AntigravityRulePath $WorkspaceDir
        $obj.permissions.allow = @("read_file($normWs)")
        if (-not $Machine.os_sandbox_supported) { $obj.enableTerminalSandbox = $false }
        return ($obj | ConvertTo-Json -Depth 12 -Compress)
    }
    if ($PermissionMode -eq 'Developer') {
        Assert-DevSessionPolicy $obj
        $allowList = [Collections.Generic.List[string]]::new()
        foreach ($r in $obj.permissions.allow) { $allowList.Add([string]$r) }
        $normWt = ConvertTo-AntigravityRulePath $WorkspaceDir
        $allowList.Add("write_file($normWt)")
        if ($TempDir) {
            $normTmp = ConvertTo-AntigravityRulePath $TempDir
            if ($normTmp -ine $normWt) { $allowList.Add("write_file($normTmp)") }
        }
        $obj.permissions.allow = $allowList.ToArray()
        if (-not $AllowProjectExtensions) {
            $obj.permissions.allow = @($obj.permissions.allow | Where-Object { $_ -cne 'mcp(*)' })
            $obj.permissions.deny += 'mcp(*)'
            $obj | Add-Member -NotePropertyName disableSlashCommands -NotePropertyValue $true -Force
        }
        return ($obj | ConvertTo-Json -Depth 12 -Compress)
    }
    throw "INVALID_INPUT: Runtime session policy is only created for Review or Developer modes."
}

function Invoke-AgyMetadata {
    param($Machine, [string] $StateDirectory, [ValidateSet('session','models')] [string] $Command,
        [hashtable] $ExecutionEvidence)
    $directory = New-CallWorkspace $StateDirectory $Machine
    $call = $null
    try {
        $arguments = @('models')
        if ($Command -eq 'session') {
            $arguments = Get-SessionArguments $Machine 'Advisory'
        }
        if ($ExecutionEvidence -and -not $ExecutionEvidence.metadata_process_started) {
            $ExecutionEvidence.metadata_process_started=$null
        }
        $call = Start-ManagedCall $Machine.executable $arguments $directory '' 20
        if ($ExecutionEvidence) { $ExecutionEvidence.metadata_process_started=$true }
        $raw = Read-ManagedCall $call
        if ($Command -eq 'session') { $raw | Add-Member -NotePropertyName directory -NotePropertyValue $directory }
        $raw
    } finally {
        if ($null -ne $call) { Stop-ManagedCall $call }
        [void](Remove-CallWorkspace $directory)
    }
}

function Get-SessionArguments {
    param($Machine, [string] $PermissionMode = 'Advisory', [string] $PolicyOverridePath = $null)
    if ($PermissionMode -eq 'Advisory') {
        $argsList = [Collections.Generic.List[string]]::new()
        $argsList.Add('--settings'); $argsList.Add($(if ($PolicyOverridePath) { $PolicyOverridePath } else { $Machine.policy }))
        if ($Machine.os_sandbox_supported) { $argsList.Add('--sandbox') }
        $argsList.Add('--agent'); $argsList.Add('codex-multi-ai-text-only')
        $argsList.Add('--disable-slash-commands')
        $argsList.Add('--input-format'); $argsList.Add('stream-json')
        $argsList.Add('--output-format'); $argsList.Add('stream-json')
        return $argsList.ToArray()
    }
    if ($PermissionMode -eq 'Review') {
        $pol = if ($PolicyOverridePath) { $PolicyOverridePath } else { $Machine.review_policy }
        $argsList = [Collections.Generic.List[string]]::new()
        $argsList.Add('--settings'); $argsList.Add($pol)
        if ($Machine.os_sandbox_supported) { $argsList.Add('--sandbox') }
        $argsList.Add('--disable-slash-commands')
        $argsList.Add('--input-format'); $argsList.Add('stream-json')
        $argsList.Add('--output-format'); $argsList.Add('stream-json')
        return $argsList.ToArray()
    }
    if ($PermissionMode -eq 'Developer') {
        $pol = if ($PolicyOverridePath) { $PolicyOverridePath } else { $Machine.dev_policy }
        return @('--settings', $pol, '--input-format', 'stream-json', '--output-format', 'stream-json')
    }
    throw "INVALID_INPUT: Unsupported permission mode '$PermissionMode'."
}

function Get-SessionInit {
    param([string] $Line, [string] $Directory, [string] $ExpectedSlug, [string] $ExpectedName,
        [string] $PermissionMode = 'Advisory')
    try { $event = ConvertFrom-Json -InputObject $Line -ErrorAction Stop } catch { return $null }
    if ($event.event -cne 'init' -or $event.init.cwd -ine $Directory -or $event.init.tools -isnot [array]) {
        return $null
    }
    if ($ExpectedSlug -and $event.init.model -cnotin @($ExpectedSlug, $ExpectedName)) { return $null }
    if ($PermissionMode -eq 'Advisory') {
        if ($event.init.agent -cne 'codex-multi-ai-text-only' -or $event.init.permission_mode -cne 'strict') {
            return $null
        }
    } elseif ($PermissionMode -eq 'Review') {
        if ($event.init.permission_mode -cnotin @('request-review','strict')) { return $null }
    } elseif ($PermissionMode -eq 'Developer') {
        if ($event.init.permission_mode -cne 'request-review') { return $null }
    } else {
        return $null
    }
    $event.init
}

function Assert-AgentDiscovery {
    param($Metadata)
    if ($Metadata.timed_out -or $Metadata.exit_code -ne 0 -or
        $Metadata.stderr -match '(?i)sandbox.{0,35}(unavailable|failed|unsupported|disabled)') {
        throw 'ISOLATION_BLOCKED: The empty session failed to confirm the CLI policy.'
    }
    $lines = @($Metadata.stdout -split '\r?\n' | Where-Object { $_.Trim() })
    if ($lines.Count -ne 1) { throw 'ISOLATION_BLOCKED: Missing or ambiguous empty-session initialization.' }
    $init = Get-SessionInit $lines[0] $Metadata.directory $null $null 'Advisory'
    if ($null -eq $init) { throw 'ISOLATION_BLOCKED: The CLI did not confirm agent, workspace, and strict permissions.' }
    # Antigravity CLI 1.5.26+ emits the static runtime tool catalog in init.tools even when
    # codex-multi-ai-text-only, strict mode, sandbox, and deny rules withhold tools from the model.
    if ('finish' -cnotin $init.tools) {
        throw 'ISOLATION_BLOCKED: The CLI init event did not confirm the expected finish tool.'
    }
}
