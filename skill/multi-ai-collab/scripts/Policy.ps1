function Read-JsonFile {
    param([string] $Path)
    try { ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path, $script:Utf8)) -ErrorAction Stop }
    catch { throw 'JSON_UNREADABLE: The requested JSON document could not be read.' }
}

function Assert-Fields {
    param($Object, [string[]] $Allowed)
    if ($Object -isnot [pscustomobject]) { throw 'INVALID_INPUT: Expected a JSON object.' }
    if (@($Object.PSObject.Properties.Name | Where-Object { $_ -cnotin $Allowed }).Count) {
        throw 'INVALID_INPUT: Unexpected JSON field.'
    }
}

function Assert-Integer {
    param($Value, [int] $Minimum, [int] $Maximum)
    if (($Value -isnot [int] -and $Value -isnot [long]) -or $Value -lt $Minimum -or $Value -gt $Maximum) {
        throw 'INVALID_INPUT: An integer is missing or out of bounds.'
    }
}

function Get-TextSha256 {
    param([string] $Value)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash($script:Utf8.GetBytes($Value)))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Test-SecretText {
    param([string] $Text)
    $Text -match '(?i)-----BEGIN [A-Z ]*PRIVATE KEY-----|\b(?:github_pat_|gh[pousr]_|sk-|xox[baprs]-)[A-Za-z0-9_-]{12,}|\bAIza[A-Za-z0-9_-]{35}|\bAKIA[A-Z0-9]{16}|\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}|(?:bearer\s+|(?:api[_-]?key|password|access[_-]?token|refresh[_-]?token|client[_-]?secret)\s*[:=]\s*["'']?)[A-Za-z0-9_+/=-]{8,}|https?://[^/\s@]+:[^/\s@]+@'
}

$script:StructuredStart = [regex]::new('\{(?=\s*(?:\\*"|\}))|\[(?=\s*(?:\\*"|[\[\]{}]))',
    [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromMilliseconds(250))
$script:StructuredToken = [regex]::new('"(?:\\.|[^"\\])*"|[{}\[\]]',
    [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromMilliseconds(250))
$script:JsonFence = [regex]::new('(?im)^[ \t]*\x60{3,}jsonc?[ \t]*\r?\n(?<body>.*?)^[ \t]*\x60{3,}[ \t]*\r?$',
    [Text.RegularExpressions.RegexOptions]::Singleline, [TimeSpan]::FromMilliseconds(250))

$script:EscapedStructuredStart = [regex]::new('\G[{\[]\s*\\+"',
    [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromMilliseconds(250))

function Find-CollabContentIssue {
    param($Value, $Budget, [int] $Depth=0)
    if ($null -eq $Value) { return }
    $Budget.nodes--
    if ($Depth -gt 16 -or $Budget.nodes -lt 0) { return 'unverified' }

    if ($Value -is [pscustomobject] -or $Value -is [Collections.IDictionary]) {
        $names = if ($Value -is [Collections.IDictionary]) { $Value.Keys } else { $Value.PSObject.Properties.Name }
        foreach ($name in $names) {
            $child = if ($Value -is [Collections.IDictionary]) { ,$Value[$name] } else { ,$Value.PSObject.Properties[$name].Value }
            if (Test-SecretText ([string]$name)) { return 'sensitive' }
            if (($child -is [string] -or $child -is [ValueType]) -and (Test-SecretText ("$name="+[string]$child))) { return 'sensitive' }
            $finding = Find-CollabContentIssue $child $Budget ($Depth+1)
            if ($finding) { return $finding }
        }
        return
    }
    if ($Value -is [array]) {
        foreach ($child in $Value) {
            $finding = Find-CollabContentIssue $child $Budget ($Depth+1)
            if ($finding) { return $finding }
        }
        return
    }
    if ($Value -isnot [string]) { return }

    $Budget.chars -= $Value.Length
    if ($Budget.chars -lt 0) { return 'unverified' }
    if ((Test-SecretText $Value) -or (-not $Budget.secret_only -and
        $Value -match '(?i)[A-Z]:[\\/](?:Users|Documents and Settings)[\\/]')) { return 'sensitive' }

    # JSON fences are explicit structure. Check their whole payload, including malformed fences.
    if ($Value -match '(?im)^[ \t]*\x60{3,}jsonc?[ \t]*\r?$') {
        $fences=$script:JsonFence.Matches($Value)
        $declared=[regex]::Matches($Value,'(?im)^[ \t]*\x60{3,}jsonc?[ \t]*\r?$')
        if ($fences.Count -ne $declared.Count) { return 'unverified' }
        foreach ($fence in $fences) {
            $finding=Read-CollabStructuredValue $fence.Groups['body'].Value $Budget ($Depth+1)
            if ($finding) { return $finding }
        }
        $Value=$script:JsonFence.Replace($Value,' ')
    }

    for ($start=$script:StructuredStart.Match($Value); $start.Success; $start=$script:StructuredStart.Match($Value,$after)) {
        if ($script:EscapedStructuredStart.Match($Value,$start.Index).Success) {
            # The model may print a JSON fragment encoded as text rather than a JSON object.
            $decoded=[regex]::Unescape($Value)
            if ($decoded -ceq $Value) { return 'unverified' }
            return Find-CollabContentIssue $decoded $Budget ($Depth+1)
        }
        $depthInFragment=0
        $after=0
        for ($token=$script:StructuredToken.Match($Value,$start.Index); $token.Success; $token=$token.NextMatch()) {
            $Budget.tokens--
            if ($Budget.tokens -lt 0 -or $token.Index+$token.Length-$start.Index -gt 262144) { return 'unverified' }
            if ($token.Value -in @('{','[')) {
                $depthInFragment++
                if ($depthInFragment -gt 16) { return 'unverified' }
            } elseif ($token.Value -in @('}',']')) {
                if (--$depthInFragment -eq 0) {
                    $after=$token.Index+1
                    break
                }
            }
        }
        if (-not $after) { return 'unverified' }
        $finding=Read-CollabStructuredValue $Value.Substring($start.Index,$after-$start.Index) $Budget ($Depth+1)
        if ($finding) { return $finding }
    }
}

function Read-CollabStructuredValue {
    param([string] $Json,$Budget,[int] $Depth)
    $Budget.fragments--
    if ($Json.Length -gt 262144 -or $Budget.fragments -lt 0 -or $Depth -gt 16) { return 'unverified' }
    # Bound native parsing even for fenced JSON. Quoted braces do not contribute to the depth.
    $nesting=0
    for ($token=$script:StructuredToken.Match($Json); $token.Success; $token=$token.NextMatch()) {
        $Budget.tokens--
        if ($Budget.tokens -lt 0) { return 'unverified' }
        if ($token.Value -in @('{','[')) {
            if (++$nesting -gt 16) { return 'unverified' }
        } elseif ($token.Value -in @('}',']')) { $nesting-- }
    }
    try { $parsed=ConvertFrom-Json -InputObject ('{"content":'+$Json+'}') -ErrorAction Stop }
    catch { return 'unverified' }
    Find-CollabContentIssue $parsed.content $Budget $Depth
}

function Get-CollabContentFinding {
    param($Value,[switch] $SecretOnly)
    $budget=@{chars=4194304;nodes=8192;tokens=32768;fragments=64;secret_only=[bool]$SecretOnly}
    try { Find-CollabContentIssue $Value $budget }
    catch { 'unverified' }
}

function Test-SensitiveText {
    param([string] $Text)
    [bool](Get-CollabContentFinding $Text)
}

function Resolve-PermissionModeName {
    param([string] $Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    switch ($Raw) {
        'Advisory'   { return 'Advisory' }
        'analysis'   { return 'Advisory' }
        'Review'     { return 'Review' }
        'review'     { return 'Review' }
        'Developer'  { return 'Developer' }
        'autonomous' { return 'Developer' }
        default      { throw "INVALID_INPUT: Unsupported permission mode '$Raw'." }
    }
}

function Assert-OwnedPathsCoveredByAllowed {
    param([string[]] $OwnedPaths, [string[]] $AllowedPaths)
    if (-not $AllowedPaths -or $AllowedPaths.Count -eq 0) { return }
    foreach ($owned in $OwnedPaths) {
        $normOwned = ConvertTo-NormalizedRelPath $owned
        $covered = $false
        foreach ($allow in $AllowedPaths) {
            $normAllow = ConvertTo-NormalizedRelPath $allow
            if ($normOwned -ieq $normAllow) { $covered = $true; break }
            if ($normOwned -notmatch '[\*\?]' -and (Test-PathMatchesPatterns $normOwned @($normAllow))) {
                $covered = $true; break
            }
            if ($normAllow -match '\*\*$') {
                $allowPrefix = Get-StaticGlobPrefix $normAllow
                $ownedPrefix = Get-StaticGlobPrefix $normOwned
                if (-not $allowPrefix -or $ownedPrefix -ieq $allowPrefix -or
                    $ownedPrefix.StartsWith(($allowPrefix + '/'), [StringComparison]::OrdinalIgnoreCase)) {
                    $covered = $true; break
                }
            }
        }
        if (-not $covered) {
            throw "SCOPE_NOT_ALLOWED: Owned path '$owned' is outside project allowed_paths."
        }
    }
}

function Assert-RoomExternalSelection {
    param($Selection)
    Assert-Fields $Selection @('gemini','claude')
    foreach ($property in $Selection.PSObject.Properties) {
        $slug = $property.Value
        if ($slug -isnot [string] -or
            ($property.Name -ceq 'gemini' -and $slug -cnotmatch '^gemini-4-(neon|hydrogen)-(low|medium|high|xhigh)$') -or
            ($property.Name -ceq 'claude' -and $slug -cne 'claude-opus-5-5-high')) {
            throw 'MODEL_NOT_ALLOWED: Select a supported model and reasoning level; no fallback is allowed.'
        }
    }
}

function New-CollaborationPlan {
    param($Request, $Project, $Defaults, $Target)
    Assert-Fields $Request @('schema_version','job_id','project_id','mode','task_kind','complexity','approved_input_scope',
        'call_budget','timeout_seconds','execution','retry','input','roles','permission_mode','execution_profile',
        'participant_tasks','participant_models','risk','allow_claude_developer','model_selection')
    $hasSelection = $null -ne $Request.PSObject.Properties['model_selection']
    if ($hasSelection) { Assert-RoomExternalSelection $Request.model_selection }
    Assert-Integer $Request.schema_version 1 1
    if ($Request.job_id -isnot [string] -or $Request.job_id -notmatch '^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or
        $Request.project_id -isnot [string] -or $Request.project_id -notmatch '^[a-z0-9][a-z0-9-]{1,63}$' -or
        $Request.mode -cnotin @('Auto','Solo','Duo','Team','Red Team') -or
        $Request.task_kind -cnotin @('design','review','general','implement','fix','test','refactor','research','security') -or
        $Request.complexity -cnotin @('simple','focused','complex') -or
        $Request.execution -cnotin @('serial','parallel') -or $Request.retry -isnot [bool]) {
        throw 'INVALID_INPUT: Check the job, project, mode, task, complexity, execution and retry fields.'
    }
    Assert-Integer $Request.call_budget 0 $Defaults.max_calls

    $risk = if ($Request.PSObject.Properties['risk']) { $Request.risk } else { 'normal' }
    if ($risk -cnotin @('normal','high') -or
        ($Request.PSObject.Properties['allow_claude_developer'] -and $Request.allow_claude_developer -isnot [bool])) {
        throw 'INVALID_INPUT: Check the risk and Claude Developer opt-in fields.'
    }
    $projectDefaultPerm = 'Advisory'
    $projectAllowedPerms = @('Advisory')
    $worktreeMode = 'required_for_parallel'
    $branchPrefix = 'collab/'
    $projectAllowedPaths = @()
    $protectedPaths = [Collections.Generic.List[string]]::new()
    if ($null -ne $Defaults.default_protected_paths) {
        foreach ($p in $Defaults.default_protected_paths) { $protectedPaths.Add([string]$p) }
    }
    $requireOsSandbox = $false
    $allowProjectExtensions = $false

    if ($null -ne $Project) {
        Assert-Fields $Project @('schema_version','project_id','enabled','models','max_calls','allow_parallel','allow_retry',
            'default_permission_mode','default_profile','allowed_permission_modes','allowed_profiles',
            'worktree','branch_prefix','allowed_paths','protected_paths','allow_project_extensions',
            'require_os_sandbox_for_advisory','require_os_sandbox_for_analysis','mode_models')
        Assert-Integer $Project.schema_version 1 2
        Assert-Integer $Project.max_calls 0 $Defaults.max_calls
        if ($Project.project_id -cne $Request.project_id -or $Project.enabled -isnot [bool] -or
            $Project.allow_parallel -isnot [bool] -or $Project.allow_retry -isnot [bool] -or
            $Project.models -isnot [array] -or @($Project.models | Where-Object { $_ -cnotin @('gemini','claude') }).Count) {
            throw 'INVALID_PROJECT: The project policy could not be applied.'
        }
        $rawDef = if ($Project.PSObject.Properties['default_permission_mode'] -and $Project.default_permission_mode) {
            [string]$Project.default_permission_mode
        } elseif ($Project.PSObject.Properties['default_profile'] -and $Project.default_profile) {
            [string]$Project.default_profile
        } else { $null }
        if ($rawDef) { $projectDefaultPerm = Resolve-PermissionModeName $rawDef }

        $hasAllowed = $false
        $rawAllowed = $null
        if ($Project.PSObject.Properties['allowed_permission_modes'] -and $null -ne $Project.allowed_permission_modes) {
            $hasAllowed = $true
            $rawAllowed = $Project.allowed_permission_modes
        } elseif ($Project.PSObject.Properties['allowed_profiles'] -and $null -ne $Project.allowed_profiles) {
            $hasAllowed = $true
            $rawAllowed = $Project.allowed_profiles
        }
        if ($hasAllowed) {
            if ($rawAllowed -isnot [array] -or $rawAllowed.Count -eq 0) {
                throw 'INVALID_PROJECT: allowed_permission_modes must be a non-empty array.'
            }
            $projectAllowedPerms = @($rawAllowed | ForEach-Object { Resolve-PermissionModeName ([string]$_) } | Select-Object -Unique)
        } else {
            $projectAllowedPerms = @($projectDefaultPerm, 'Advisory') | Select-Object -Unique
        }
        if ($Project.PSObject.Properties['worktree'] -and $Project.worktree) {
            if ($Project.worktree -cnotin @('required_for_parallel','always','disabled')) {
                throw 'INVALID_PROJECT: Invalid worktree mode.'
            }
            $worktreeMode = [string]$Project.worktree
        }
        if ($Project.PSObject.Properties['branch_prefix'] -and $Project.branch_prefix) {
            if ($Project.branch_prefix -notmatch '^[a-z0-9][a-z0-9._/-]{0,31}$') {
                throw 'INVALID_PROJECT: Invalid branch_prefix.'
            }
            $branchPrefix = [string]$Project.branch_prefix
        }
        if ($Project.PSObject.Properties['allowed_paths'] -and $null -ne $Project.allowed_paths) {
            if ($Project.allowed_paths -isnot [array]) { throw 'INVALID_PROJECT: allowed_paths must be an array.' }
            $projectAllowedPaths = @($Project.allowed_paths | ForEach-Object { ConvertTo-NormalizedRelPath ([string]$_) })
        }
        if ($Project.PSObject.Properties['protected_paths'] -and $null -ne $Project.protected_paths) {
            if ($Project.protected_paths -isnot [array]) { throw 'INVALID_PROJECT: protected_paths must be an array.' }
            foreach ($p in $Project.protected_paths) { $protectedPaths.Add((ConvertTo-NormalizedRelPath ([string]$p))) }
        }
        if ($Project.PSObject.Properties['require_os_sandbox_for_advisory'] -and $Project.require_os_sandbox_for_advisory -is [bool]) {
            $requireOsSandbox = [bool]$Project.require_os_sandbox_for_advisory
        } elseif ($Project.PSObject.Properties['require_os_sandbox_for_analysis'] -and $Project.require_os_sandbox_for_analysis -is [bool]) {
            $requireOsSandbox = [bool]$Project.require_os_sandbox_for_analysis
        }
        if ($Project.PSObject.Properties['allow_project_extensions'] -and $Project.allow_project_extensions -is [bool]) {
            $allowProjectExtensions = [bool]$Project.allow_project_extensions
        }
    }

    $reqPermRaw = if ($Request.PSObject.Properties['permission_mode'] -and $Request.permission_mode) {
        [string]$Request.permission_mode
    } elseif ($Request.PSObject.Properties['execution_profile'] -and $Request.execution_profile) {
        [string]$Request.execution_profile
    } else { $null }
    $permissionMode = if ($reqPermRaw) { Resolve-PermissionModeName $reqPermRaw } else { $projectDefaultPerm }
    if ($permissionMode -eq 'Developer' -and ($null -eq $Project -or -not $Project.PSObject.Properties['allow_project_extensions'])) {
        $allowProjectExtensions = $true
    }

    $defaultTimeout = if ($permissionMode -eq 'Developer' -and $Defaults.developer_default_timeout_seconds) {
        [int]$Defaults.developer_default_timeout_seconds
    } else { [int]$Defaults.default_timeout_seconds }
    $maxTimeout = if ($permissionMode -eq 'Developer' -and $Defaults.developer_max_timeout_seconds) {
        [int]$Defaults.developer_max_timeout_seconds
    } else { [int]$Defaults.max_timeout_seconds }
    $timeout = $defaultTimeout
    if ($null -ne $Request.timeout_seconds) { $timeout = $Request.timeout_seconds }
    Assert-Integer $timeout 1 $maxTimeout

    $mode = $Request.mode
    $reason = 'explicit'
    if ($null -eq $Project -or -not $Project.enabled) {
        $mode = 'Solo'
        $reason = 'project_disabled'
    } elseif ($mode -eq 'Auto') {
        if ($Request.task_kind -eq 'security' -and $permissionMode -ne 'Developer') {
            $mode = 'Red Team'; $reason = 'security_review'
        } elseif ($Request.complexity -eq 'simple' -and $risk -eq 'normal') {
            $mode = 'Solo'; $reason = 'simple_task'
        } else {
            $mode = 'Duo'; $reason = 'development_or_targeted_review'
        }
    }

    $uniqueProtected = @($protectedPaths | Select-Object -Unique)
    $plan = [ordered]@{
        schema_version = 1; job_id = $Request.job_id; project_id = $Request.project_id
        requested_mode = $Request.mode; mode = $mode; reason = $reason
        permission_mode = $permissionMode; worktree_mode = $worktreeMode; branch_prefix = $branchPrefix
        allow_project_extensions = $allowProjectExtensions; require_os_sandbox = $requireOsSandbox
        protected_paths = $uniqueProtected
        target = $Target
        risk = $risk; claude_developer_opt_in = [bool]$Request.allow_claude_developer
        approved_input_scope = 'none'; execution = 'serial'; timeout_seconds = $timeout
        call_budget = 0; retry = $false; participants = @()
    }

    if ($hasSelection -and $mode -eq 'Solo' -and @($Request.model_selection.PSObject.Properties.Name).Count) {
        throw 'MODEL_SELECTION_MISMATCH: The resolved mode does not permit the selected external models.'
    }
    if ($mode -ne 'Solo') {
        if ($permissionMode -eq 'Developer' -and $worktreeMode -eq 'disabled') { throw 'WORKTREE_REQUIRED: Developer requires a separate Git worktree.' }
        if ($permissionMode -cnotin $projectAllowedPerms) {
            throw "PERMISSION_MODE_NOT_ALLOWED: Permission mode '$permissionMode' is not enabled in project policy."
        }
        $allowedScopes = if ($permissionMode -eq 'Advisory') { @('synthetic') } else { @('synthetic','project_scoped') }
        $maxChars = if ($permissionMode -eq 'Developer' -and $Defaults.developer_max_input_chars) {
            [int]$Defaults.developer_max_input_chars
        } else { [int]$Defaults.max_input_chars }

        if ($Request.approved_input_scope -cnotin $allowedScopes -or $Request.input -isnot [string] -or
            [string]::IsNullOrWhiteSpace($Request.input) -or $Request.input.Length -gt $maxChars -or
            $Request.input -match '[\x00-\x08\x0B\x0C\x0E-\x1F]' -or (Test-SensitiveText $Request.input)) {
            throw 'INVALID_INPUT: External execution requires reviewed, bounded input without detected secrets.'
        }

        $modeModels = $Defaults.mode_models
        if ($Project.PSObject.Properties['mode_models']) {
            Assert-Fields $Project.mode_models @('Duo','Team','Red Team')
        }
        $families = @($modeModels.$mode)
        if ($Request.mode -eq 'Auto' -and $risk -eq 'high' -and $Request.task_kind -in @('review','test') -and $permissionMode -ne 'Developer') {
            $families = @('claude')
        }
        if ($Project.mode_models -and $Project.mode_models.PSObject.Properties[$mode]) {
            if ($Project.mode_models.$mode -isnot [array]) { throw 'INVALID_PROJECT: mode_models must contain arrays.' }
            $families = @($Project.mode_models.$mode)
        }
        if ($Request.PSObject.Properties['participant_models']) {
            if ($Request.participant_models -isnot [array]) { throw 'INVALID_INPUT: participant_models must be an array.' }
            $families = @($Request.participant_models)
        }
        if ($Request.mode -ceq 'Duo' -and
            (($families -join ',') -cne 'gemini' -or
             ($Project.mode_models -and $Project.mode_models.PSObject.Properties['Duo'] -and ($Project.mode_models.Duo -join ',') -cne 'gemini'))) {
            throw 'DUO_MODEL_CONFLICT: Explicit Duo requires Gemini as its only external participant.'
        }
        $expectedModels = if ($mode -eq 'Team') { 2 } elseif ($mode -eq 'Duo') { 1 } else { $families.Count }
        if ($families.Count -lt 1 -or $families.Count -ne $expectedModels -or
            @($families | Select-Object -Unique).Count -ne $families.Count -or
            @($families | Where-Object { $_ -cnotin @('gemini','claude') }).Count) {
            throw 'INVALID_INPUT: Selected model families do not match the collaboration mode.'
        }
        if ($hasSelection) {
            $selectedFamilies = @($Request.model_selection.PSObject.Properties.Name)
            if ($selectedFamilies.Count -ne $families.Count -or
                @($families | Where-Object { $_ -cnotin $selectedFamilies }).Count) {
                throw 'MODEL_SELECTION_MISMATCH: Select every participating external model and no others.'
            }
        }
        if ($permissionMode -eq 'Developer' -and 'claude' -in $families -and -not $Request.allow_claude_developer) {
            throw 'CLAUDE_DEVELOPER_OPT_IN_REQUIRED: Use a separate Review phase or explicitly request Claude Developer in the approved plan.'
        }
        if ($null -ne $Request.roles) { Assert-Fields $Request.roles @('gemini','claude') }
        if ($null -ne $Request.participant_tasks) { Assert-Fields $Request.participant_tasks @('gemini','claude') }

        $supportedRoles = if ($null -ne $Defaults.supported_roles) { @($Defaults.supported_roles) } else { @('design','review','general') }
        $budget = [math]::Min($Request.call_budget, $Project.max_calls)
        if ($budget -lt @($families).Count) { throw 'BUDGET_EXCEEDED: The requested mode exceeds the effective call budget.' }
        $plan.approved_input_scope = [string]$Request.approved_input_scope
        $plan.call_budget = $budget
        $plan.retry = $Request.retry -and $Project.allow_retry -and ($budget -gt @($families).Count)
        if ($Request.execution -eq 'parallel' -and $Project.allow_parallel) { $plan.execution = 'parallel' }

        $participants = [Collections.Generic.List[object]]::new()
        foreach ($family in $families) {
            if ($family -cnotin $Project.models) { throw 'MODEL_NOT_ALLOWED: A selected model family is not approved by the project.' }
            $model = $Defaults.models.$family
            if ($hasSelection) {
                $selectedSlug = [string]$Request.model_selection.$family
                $effort = ($selectedSlug -split '-')[-1]
                $model = [pscustomobject]@{slug=$selectedSlug;display_name=$selectedSlug;effort=$effort;role=$model.role}
            }
            if ($model.slug -notmatch '^[a-z0-9][a-z0-9-]{1,79}$') { throw 'INVALID_MODEL_CONFIGURATION' }
            $pTask = if ($null -ne $Request.participant_tasks -and $Request.participant_tasks.PSObject.Properties[$family]) {
                $Request.participant_tasks.$family
            } else { $null }
            if ($null -ne $pTask) {
                Assert-Fields $pTask @('role','owned_paths','instructions','required_tools','optional_tools','depends_on')
            }

            $requiredTools = @()
            $optionalTools = @()
            $dependencies = @()
            foreach ($field in @('required_tools','optional_tools','depends_on')) {
                if ($pTask -and $pTask.PSObject.Properties[$field]) {
                    $values = $pTask.$field
                    if ($values -isnot [array] -or @($values | Where-Object { $_ -isnot [string] -or $_ -cnotmatch '^[a-z][a-z0-9_]{0,63}$' }).Count) {
                        throw 'INVALID_INPUT: Invalid tool or dependency list.'
                    }
                    if ($field -eq 'required_tools') { $requiredTools = @($values) }
                    elseif ($field -eq 'optional_tools') { $optionalTools = @($values) }
                    else { $dependencies = @($values) }
                }
            }
            if (@($requiredTools | Where-Object { $_ -cin $optionalTools }).Count -or
                @($dependencies | Where-Object { $_ -ceq $family -or $_ -cnotin $families }).Count) {
                throw 'INVALID_INPUT: Conflicting tool requirements or invalid dependency.'
            }
            if ($permissionMode -eq 'Advisory' -and $requiredTools.Count) {
                throw 'INVALID_INPUT: Advisory cannot require tool calls.'
            }
            $role = $model.role
            if ($family -eq 'gemini' -and $permissionMode -eq 'Developer') { $role = 'implement' }
            if ($permissionMode -eq 'Review') { $role = 'review' }
            if ($null -ne $Request.roles -and $Request.roles.PSObject.Properties[$family] -and $null -ne $Request.roles.$family) {
                $role = [string]$Request.roles.$family
            }
            if ($null -ne $pTask -and $pTask.PSObject.Properties['role'] -and $pTask.role) {
                $role = [string]$pTask.role
            }
            if ($role -cnotin $supportedRoles) { throw 'INVALID_INPUT: Unsupported role.' }

            $ownedPaths = @()
            if ($null -ne $pTask -and $pTask.PSObject.Properties['owned_paths'] -and $null -ne $pTask.owned_paths) {
                if ($pTask.owned_paths -isnot [array]) { throw 'INVALID_INPUT: owned_paths must be an array.' }
                $ownedPaths = @($pTask.owned_paths | ForEach-Object { ConvertTo-NormalizedRelPath ([string]$_) })
            }
            $extraInstructions = if ($null -ne $pTask -and $pTask.PSObject.Properties['instructions'] -and $pTask.instructions) {
                $txt = [string]$pTask.instructions
                if (Test-SensitiveText $txt) { throw 'INVALID_INPUT: Detected sensitive text in participant instructions.' }
                $txt
            } else { '' }

            if ($permissionMode -eq 'Developer') {
                if ($ownedPaths.Count -eq 0) {
                    throw "SCOPE_REQUIRED: Developer mode requires explicit owned_paths for participant '$family'."
                }
                foreach ($owned in $ownedPaths) {
                    foreach ($prot in $uniqueProtected) {
                        if (Test-OwnedTargetsProtected $owned $prot) {
                            throw "PROTECTED_PATH_VIOLATION: Owned path '$owned' targets protected path '$prot'."
                        }
                    }
                }
                Assert-OwnedPathsCoveredByAllowed $ownedPaths $projectAllowedPaths
            }

            $instruction = switch ($role) {
                'design'    { 'Explain the design choice and one alternative.' }
                'review'    { 'Independently check the result and state one limitation.' }
                'general'   { 'Give an independent answer with supporting reasoning.' }
                'implement' { 'Implement the assigned feature cleanly within your owned paths and run relevant verification.' }
                'fix'       { 'Diagnose and fix the issue within your owned paths and verify the fix.' }
                'test'      { 'Write and run focused tests within your owned paths and report exact results.' }
                'refactor'  { 'Refactor code cleanly within your owned paths without changing external behavior.' }
                'research'  { 'Inspect the relevant code and summarize findings with exact file references.' }
            }
            if ($mode -eq 'Red Team') { $instruction += ' Identify one failure condition or counterexample.' }

            $prompt = if ($permissionMode -eq 'Advisory') {
                "$instruction Answer concisely in Korean. Use only this synthetic input and no tools.`n`n$($Request.input)"
            } elseif ($permissionMode -eq 'Review') {
                $body = "$instruction Answer concisely in Korean. Read-only review mode: inspect repository files as needed, do NOT modify files or execute commands."
                if ($extraInstructions) { $body += "`n`nParticipant focus: $extraInstructions" }
                "$body`n`n$($Request.input)"
            } else {
                $ownedList = ($ownedPaths -join ', ')
                $body = @(
                    "$instruction Answer concisely in Korean."
                    "Developer worker constraints (supervised by Codex):"
                    "- Assigned role: $role"
                    "- Owned paths (ONLY create, edit, or delete files matching these patterns): $ownedList"
                    "- Do NOT modify files outside your owned paths, do NOT modify files outside this worktree, do NOT run git commit/push/config changes, and do NOT modify system settings."
                    "- Report modified files, commands run, and test results clearly."
                ) -join "`n"
                if ($extraInstructions) { $body += "`n`nSpecific assignment: $extraInstructions" }
                "$body`n`n$($Request.input)"
            }

            if ($requiredTools.Count) { $prompt += [Environment]::NewLine + ('Required tool evidence: ' + ($requiredTools -join ', ') + '.') }
            $participants.Add([pscustomobject][ordered]@{
                model_family = $family; model_name = $model.display_name; requested_model = $model.slug
                reasoning_effort = $model.effort; role = $role; owned_paths = $ownedPaths
                required_tools = $requiredTools; optional_tools = $optionalTools; depends_on = $dependencies
                prompt = $prompt
            })
        }

        if ($permissionMode -eq 'Developer' -and $participants.Count -gt 1) {
            for ($i = 0; $i -lt $participants.Count; $i++) {
                for ($j = $i + 1; $j -lt $participants.Count; $j++) {
                    foreach ($pa in $participants[$i].owned_paths) {
                        foreach ($pb in $participants[$j].owned_paths) {
                            if (Test-GlobOverlap $pa $pb) {
                                throw "SCOPE_CONFLICT: Participants '$($participants[$i].model_family)' ($pa) and '$($participants[$j].model_family)' ($pb) have overlapping owned_paths."
                            }
                        }
                    }
                }
            }
        }
        $orderedParticipants = [Collections.Generic.List[object]]::new()
        $remaining = @($participants.ToArray())
        while ($remaining.Count) {
            $done = @($orderedParticipants | ForEach-Object { $_.model_family })
            $ready = @($remaining | Where-Object {
                -not @($_.depends_on | Where-Object { $_ -cnotin $done }).Count
            })
            if (-not $ready.Count) { throw 'INVALID_INPUT: Participant dependency cycle.' }
            foreach ($participant in $ready) { $orderedParticipants.Add($participant) }
            $finished = @($ready | ForEach-Object { $_.model_family })
            $remaining = @($remaining | Where-Object { $_.model_family -cnotin $finished })
        }
        if (@($orderedParticipants | Where-Object { $_.depends_on.Count }).Count) {
            $plan.execution = 'serial'
            # A dependency uses the first terminal outcome within this plan.
            $plan.retry = $false
        }
        $plan.participants = $orderedParticipants.ToArray()
    }
    $plan.plan_sha256 = Get-TextSha256 ($plan | ConvertTo-Json -Depth 12 -Compress)
    [pscustomobject] $plan
}

function Assert-Approval {
    param($Approval, $Plan)
    Assert-Fields $Approval @('schema_version','approval_ref','job_id','plan_sha256','approved_input_scope','call_budget')
    Assert-Integer $Approval.schema_version 1 1
    Assert-Integer $Approval.call_budget $Plan.call_budget $Plan.call_budget
    if ($Approval.approval_ref -isnot [string] -or $Approval.approval_ref -notmatch '^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or
        $Approval.job_id -cne $Plan.job_id -or $Approval.plan_sha256 -cne $Plan.plan_sha256 -or
        $Approval.approved_input_scope -cne $Plan.approved_input_scope) {
        throw 'APPROVAL_REQUIRED: Match the explicit user approval to this exact plan.'
    }
}

function Use-Approval {
    param([string] $StateDirectory, $Approval)
    $directory = Join-Path $StateDirectory 'approvals'
    Assert-NoReparseAncestor $directory
    [void][IO.Directory]::CreateDirectory($directory)
    $path = Join-Path $directory "$($Approval.job_id).json"
    try { $file = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None) }
    catch [IO.IOException] { throw 'APPROVAL_ALREADY_USED: Obtain a new approval for a new execution.' }
    try {
        $record = $Approval | ConvertTo-Json -Compress
        $bytes = $script:Utf8.GetBytes($record)
        $file.Write($bytes, 0, $bytes.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
}
