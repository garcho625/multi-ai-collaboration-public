$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$module = Import-Module (Join-Path $root 'skill/multi-ai-collab/scripts/Collaboration.psm1') -Force -PassThru
$fixture = Join-Path $PSScriptRoot 'Mock-Agy.ps1'
& $module {
    param($Fixture, $Root)
    $ErrorActionPreference = 'Stop'
    $script:testCount = 0
    function Assert-True($Condition, [string] $Description) {
        if (-not $Condition) { throw "FAIL: $Description" }
        $script:testCount++
        Write-Host "PASS: $Description"
    }
    function Assert-Throws([scriptblock] $Action, [string] $Expected) {
        try { $null = & $Action } catch {
            Assert-True ($_.Exception.Message -like "$Expected*") "$Expected ($($_.Exception.Message))"
            return
        }
        throw "FAIL: Expected $Expected"
    }
    $defaults = Read-JsonFile (Join-Path $script:ConfigDirectory 'defaults.json')
    $project = Read-JsonFile (Join-Path $Root 'samples/triage/.codex/multi-ai.json')
    $request = [pscustomobject]@{
        schema_version=1; job_id=[guid]::NewGuid().ToString(); project_id=$project.project_id
        mode='Team'; task_kind='design'; complexity='complex'; approved_input_scope='synthetic'
        call_budget=2; execution='parallel'; retry=$false; input='Synthetic triage: compare alternatives.'
    }
    $plan = New-CollaborationPlan $request $project $defaults
    Assert-True ($plan.mode -eq 'Solo' -and $plan.participants.Count -eq 0) 'Disabled project selects Solo'
    $zero = Invoke-CallPlan $plan {throw 'unexpected call'} {} {} 'mock'
    Assert-True ($zero.attempts -eq 0 -and $zero.state -eq 'completed') 'Solo starts no process'
    $project.enabled = $true
    foreach ($row in @(@('Solo','design','complex','Solo',0),
            @('Duo','design','focused','Duo',1),@('Duo','review','focused','Duo',1),
            @('Team','design','complex','Team',2),@('Red Team','review','complex','Red Team',1),
            @('Auto','general','simple','Solo',0),@('Auto','review','focused','Duo',1),
            @('Auto','design','complex','Duo',1))) {
        $request.mode, $request.task_kind, $request.complexity = $row[0..2]
        $plan = New-CollaborationPlan $request $project $defaults
        Assert-True ($plan.mode -eq $row[3] -and $plan.participants.Count -eq $row[4]) "$($row[0]) $($row[1]) $($row[2]) routing"
        if ($row[0] -eq 'Duo' -or $plan.mode -eq 'Duo') {
            $expected = 'gemini'
            Assert-True ($plan.participants[0].model_family -eq $expected) "Duo selects $expected"
        }
        if ($plan.mode -eq 'Red Team') {
            Assert-True (@($plan.participants | Where-Object {$_.prompt -like '*counterexample*'}).Count -eq 1 -and $plan.participants[0].model_family -eq 'claude') 'Red Team assigns independent failure analysis to Claude'
        }
    }
    $request.mode = 'Team'
    $request | Add-Member -NotePropertyName roles -NotePropertyValue ([pscustomobject]@{gemini='review';claude='design'})
    $plan = New-CollaborationPlan $request $project $defaults
    Assert-True ($plan.participants[0].role -eq 'review' -and $plan.participants[1].role -eq 'design') 'Roles can be changed'
    $project.allow_parallel = $false
    Assert-True ((New-CollaborationPlan $request $project $defaults).execution -eq 'serial') 'Project policy narrows execution order'
    $project.allow_parallel = $true
    $request.call_budget = 1
    Assert-Throws { New-CollaborationPlan $request $project $defaults } 'BUDGET_EXCEEDED'
    $request.call_budget = 2
    $project.models = @('gemini')
    Assert-Throws { New-CollaborationPlan $request $project $defaults } 'MODEL_NOT_ALLOWED'
    $project.models = @('gemini','claude')
    $request.input = 'password=canary-only-example-9999'
    Assert-Throws { New-CollaborationPlan $request $project $defaults } 'INVALID_INPUT'
    $request.input = 'Synthetic text only.'
    $plan = New-CollaborationPlan $request $project $defaults
    $approval = [pscustomobject]@{schema_version=1;approval_ref=[guid]::NewGuid().ToString()
        job_id=$plan.job_id;plan_sha256=$plan.plan_sha256;approved_input_scope='synthetic';call_budget=2}
    Assert-Approval $approval $plan
    $request.input += ' Changed.'
    $changed = New-CollaborationPlan $request $project $defaults
    Assert-Throws { Assert-Approval $approval $changed } 'APPROVAL_REQUIRED'

    # --- Permission modes (Advisory / Review / Developer) and scope planning ---
    $devProject = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/.codex/multi-ai.json')
    $devProject.enabled = $true
    $devReq = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/request.example.json')
    $devReq.job_id = [guid]::NewGuid().ToString()
    $devPlan = New-CollaborationPlan $devReq $devProject $defaults
    Assert-True ($devPlan.permission_mode -eq 'Developer' -and $devPlan.participants.Count -eq 2 -and
        $devPlan.participants[0].role -eq 'implement' -and $devPlan.participants[1].role -eq 'test') 'Developer mode plans disjoint owned_paths and custom roles'

    $devProject.allowed_permission_modes = @('Advisory')
    Assert-Throws { New-CollaborationPlan $devReq $devProject $defaults } 'PERMISSION_MODE_NOT_ALLOWED'
    $devProject.allowed_permission_modes = @('Advisory','Review','Developer')

    $devReqAlias = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/request.example.json')
    $devReqAlias.job_id = [guid]::NewGuid().ToString()
    $devReqAlias.permission_mode = 'analysis'
    $devReqAlias.approved_input_scope = 'synthetic'
    $devReqAlias.timeout_seconds = 90
    Assert-True ((New-CollaborationPlan $devReqAlias $devProject $defaults).permission_mode -eq 'Advisory') 'Alias analysis maps to Advisory'

    $devReqOverlap = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/request.example.json')
    $devReqOverlap.job_id = [guid]::NewGuid().ToString()
    $devReqOverlap.participant_tasks.gemini.owned_paths = @('src/**')
    $devReqOverlap.participant_tasks.claude.owned_paths = @('src/math_utils.ps1')
    Assert-Throws { New-CollaborationPlan $devReqOverlap $devProject $defaults } 'SCOPE_CONFLICT'

    $devReqProt = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/request.example.json')
    $devReqProt.job_id = [guid]::NewGuid().ToString()
    $devReqProt.participant_tasks.gemini.owned_paths = @('.codex/multi-ai.json')
    Assert-Throws { New-CollaborationPlan $devReqProt $devProject $defaults } 'PROTECTED_PATH_VIOLATION'

    $devReqTrav = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/request.example.json')
    $devReqTrav.job_id = [guid]::NewGuid().ToString()
    $devReqTrav.participant_tasks.gemini.owned_paths = @('../escape.txt')
    Assert-Throws { New-CollaborationPlan $devReqTrav $devProject $defaults } 'INVALID_PATH'

    $devReqOut = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/request.example.json')
    $devReqOut.job_id = [guid]::NewGuid().ToString()
    $devReqOut.participant_tasks.gemini.owned_paths = @('docs/readme.md')
    Assert-Throws { New-CollaborationPlan $devReqOut $devProject $defaults } 'SCOPE_NOT_ALLOWED'

    $devReqMissing = Read-JsonFile (Join-Path $Root 'samples/autonomous-dev/request.example.json')
    $devReqMissing.job_id = [guid]::NewGuid().ToString()
    $devReqMissing.participant_tasks.gemini.owned_paths = @()
    Assert-Throws { New-CollaborationPlan $devReqMissing $devProject $defaults } 'SCOPE_REQUIRED'

    $temp = Join-Path ([IO.Path]::GetTempPath()) ('codex mvp test ' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($temp)
    $hostExecutable = (Get-Process -Id $PID).Path
    function Invoke-Mock([string] $Case, [int] $Timeout=15, [string] $Marker='', $SessionCheck=$null) {
        $argsList = @('-NoLogo','-NoProfile','-NonInteractive','-File',$Fixture,'-Case',$Case)
        if ($Marker) { $argsList += @('-Marker',$Marker) }
        $call = Start-ManagedCall $hostExecutable $argsList $temp 'approved synthetic canary' $Timeout -SessionCheck $SessionCheck
        try { Read-ManagedCall $call } finally { Stop-ManagedCall $call }
    }
    try {
        Use-Approval $temp $approval
        Assert-Throws { Use-Approval $temp $approval } 'APPROVAL_ALREADY_USED'
        $marker = Join-Path $temp 'received canary.txt'
        $check = @{slug='gemini-4-neon-xhigh';name='Gemini';permission_mode='Advisory'}
        $unsafe = ConvertFrom-AgyResult (Invoke-Mock 'unsafe-session' 15 $marker $check) 'Advisory'
        Assert-True ($unsafe.error -eq 'ISOLATION_SIGNAL' -and -not (Test-Path -LiteralPath $marker)) 'An unverified permission session receives zero input'
        $safe = ConvertFrom-AgyResult (Invoke-Mock 'safe-session' 15 $marker $check) 'Advisory'
        Assert-True ($safe.status -eq 'success' -and ([IO.File]::ReadAllText($marker) -eq 'approved synthetic canary')) 'A restricted mock session receives approved stdin only'
        [IO.File]::Delete($marker)

        $devCheck = @{slug='gemini-4-neon-xhigh';name='Gemini';permission_mode='Developer'}
        $devUnsafe = ConvertFrom-AgyResult (Invoke-Mock 'dev-unsafe-session' 15 $marker $devCheck) 'Developer'
        Assert-True ($devUnsafe.error -eq 'ISOLATION_SIGNAL' -and -not (Test-Path -LiteralPath $marker)) 'Developer session rejects mismatched permission mode before stdin'
        $devSafe = ConvertFrom-AgyResult (Invoke-Mock 'dev-session' 15 $marker $devCheck) 'Developer'
        Assert-True ($devSafe.status -eq 'success' -and ([IO.File]::ReadAllText($marker) -eq 'approved synthetic canary')) 'Developer session accepts request-review init with scoped allow/deny'
        [IO.File]::Delete($marker)

        foreach ($row in @(@('auth','AUTHENTICATION'),@('quota','QUOTA'),@('model','MODEL_UNAVAILABLE'),
                 @('net','NETWORK'),@('dns','DNS_LOOKUP'),@('timeout','TIMEOUT'),@('bad-json','INVALID_RESPONSE'),
                 @('unsafe-output','ISOLATION_SIGNAL'),@('redact','RESPONSE_REDACTED'))) {
            $converted = ConvertFrom-AgyResult (Invoke-Mock $row[0]) 'Advisory'
            Assert-True ($converted.status -eq 'failed' -and $converted.error -eq $row[1] -and $null -eq $converted.response) "Error classification $($row[1])"
        }

        # Tool calls in Developer & Review modes vs benign MCP stderr in Advisory
        $devTools = ConvertFrom-AgyResult (Invoke-Mock 'unsafe-output') 'Developer'
        Assert-True ($devTools.status -eq 'success' -and $devTools.tool_calls.Count -eq 1 -and $devTools.tool_calls[0].tool_name -eq 'write_to_file') 'Developer mode records tool_calls instead of blocking'
        $revRead = ConvertFrom-AgyResult (Invoke-Mock 'review-read-tool') 'Review'
        Assert-True ($revRead.status -eq 'success' -and $revRead.tool_calls.Count -eq 1) 'Review mode permits read-only tools'
        $revWrite = ConvertFrom-AgyResult (Invoke-Mock 'unsafe-output') 'Review'
        Assert-True ($revWrite.status -eq 'failed' -and $revWrite.error -eq 'ISOLATION_SIGNAL') 'Review mode blocks write tools'
        $mcpStderr = ConvertFrom-AgyResult (Invoke-Mock 'mcp-stderr') 'Advisory'
        Assert-True ($mcpStderr.status -eq 'success') 'Advisory mode ignores benign MCP startup stderr'

        # Global customization warnings (non-blocking)
        $cleanProf = Join-Path $temp 'clean-profile'
        [void][IO.Directory]::CreateDirectory($cleanProf)
        Assert-True (@(Get-CustomizationWarnings $cleanProf).Count -eq 0) 'Clean profile emits zero customization warnings'
        $extProf = Join-Path $temp 'ext-profile'
        [void][IO.Directory]::CreateDirectory((Join-Path $extProf '.gemini\config'))
        [void][IO.Directory]::CreateDirectory((Join-Path $extProf '.gemini\antigravity-cli'))
        [IO.File]::WriteAllText((Join-Path $extProf '.gemini\config\mcp_config.json'), '{"mcpServers":{"demo":{"command":"echo"}}}', $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $extProf '.gemini\config\hooks.json'), '{"PreToolUse":{"demo":{}}}', $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $extProf '.gemini\GEMINI.md'), '# rule', $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $extProf '.gemini\antigravity-cli\settings.json'), '{"useG1Credits":true}', $script:Utf8)
        $warns = @(Get-CustomizationWarnings $extProf)
        Assert-True (('GLOBAL_MCP_PRESENT' -in $warns) -and ('GLOBAL_HOOKS_PRESENT' -in $warns) -and
            ('GLOBAL_RULES_PRESENT' -in $warns) -and ('GLOBAL_BILLING_OVERRIDDEN' -in $warns)) 'Global customizations return structured warnings without blocking'

        # Assert-AgentDiscovery accepts benign stderr and blocks sandbox failure
        $fakeInit = '{"event":"init","init":{"cwd":"C:\\tmp","agent":"codex-multi-ai-text-only","permission_mode":"strict","tools":["finish","run_command"]}}'
        Assert-AgentDiscovery ([pscustomobject]@{timed_out=$false;exit_code=0;stderr='MCP server starting';stdout=$fakeInit;directory='C:\tmp'})
        Assert-True $true 'Assert-AgentDiscovery allows benign stderr when init is valid'
        Assert-Throws { Assert-AgentDiscovery ([pscustomobject]@{timed_out=$false;exit_code=0;stderr='sandbox unavailable';stdout=$fakeInit;directory='C:\tmp'}) } 'ISOLATION_BLOCKED'

        # Session policy assertions
        Assert-ReviewSessionPolicy (Read-JsonFile (Join-Path $script:ConfigDirectory 'agy-review-session.json'))
        Assert-DevSessionPolicy (Read-JsonFile (Join-Path $script:ConfigDirectory 'agy-dev-session.json'))
        Assert-True $true 'Review and Developer session policy templates pass integrity validation'

        # Real Git Worktree + Scope Gate verification (zero external AI calls)
        $gitExe = Resolve-GitExecutable
        Assert-True ($null -ne $gitExe) 'Git executable discovered for Worktree tests'
        $gitRepo = Join-Path $temp 'sample-git-repo'
        $wtState = Join-Path $temp 'wt-state'
        [void][IO.Directory]::CreateDirectory((Join-Path $gitRepo 'src'))
        [void][IO.Directory]::CreateDirectory((Join-Path $gitRepo 'docs'))
        [IO.File]::WriteAllText((Join-Path $gitRepo 'src\app.ps1'), "function Get-Val { 1 }`n", $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $gitRepo 'docs\note.md'), "# Note`n", $script:Utf8)
        [void](Invoke-Git $gitExe $gitRepo @('init'))
        [void](Invoke-Git $gitExe $gitRepo @('config', 'user.email', 'test@example.invalid'))
        [void](Invoke-Git $gitExe $gitRepo @('config', 'user.name', 'Test User'))
        [void](Invoke-Git $gitExe $gitRepo @('add', '.'))
        $commitRes = Invoke-Git $gitExe $gitRepo @('commit', '-m', 'init')
        Assert-True ($commitRes.exit_code -eq 0) 'Temporary Git repo initialized for Scope Gate tests'

        $snap = Get-GitRepoSnapshot $gitExe $gitRepo
        $wt = New-WorkerWorktree $gitExe $gitRepo $wtState ([guid]::NewGuid().ToString()) 'call-1' 'collab/'
        $refs = @("refs/heads/$($wt.branch) $($wt.base_commit)")
        try {
            # 1) Clean in-scope edit
            [IO.File]::WriteAllText((Join-Path $wt.path 'src\app.ps1'), "function Get-Val { 2 }`n", $script:Utf8)
            $insp1 = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @('src/**') $defaults.default_protected_paths $false $wt.base_commit $null $refs
            Assert-True ($insp1.scope_passed -and $insp1.secrets_passed -and $insp1.apply_eligible -and ($insp1.in_scope_files -contains 'src/app.ps1')) 'Scope Gate passes clean in-scope edit'

            # 2) Read-only Review mode rejects any edit
            $inspRo = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @() $defaults.default_protected_paths $true $wt.base_commit $null $refs
            Assert-True ((-not $inspRo.scope_passed) -and (-not $inspRo.apply_eligible)) 'Review Scope Gate rejects any file modification'

            # 3) Out-of-scope edit triggers scope_violation
            [IO.File]::WriteAllText((Join-Path $wt.path 'docs\note.md'), "# Modified out of scope`n", $script:Utf8)
            $insp2 = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @('src/**') $defaults.default_protected_paths $false $wt.base_commit $null $refs
            Assert-True ((-not $insp2.scope_passed) -and (-not $insp2.apply_eligible) -and ($insp2.out_of_scope_files -contains 'docs/note.md')) 'Scope Gate blocks out-of-scope edit'
            [void](Invoke-Git $gitExe $wt.path @('checkout', '--', 'docs/note.md'))

            # 4) Secret inserted into in-scope file triggers secret_violations
            [IO.File]::WriteAllText((Join-Path $wt.path 'src\app.ps1'), "password=canary-only-example-9999`n", $script:Utf8)
            $insp3 = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @('src/**') $defaults.default_protected_paths $false $wt.base_commit $null $refs
            Assert-True ((-not $insp3.secrets_passed) -and (-not $insp3.apply_eligible) -and ($insp3.secret_violations -contains 'src/app.ps1')) 'Scope Gate detects secret inserted into worktree file'
            [IO.File]::WriteAllText((Join-Path $wt.path 'src\app.ps1'), "function Get-Val { 2 }`n", $script:Utf8)

            # 5) External change in main repo outside worktree detected
            [IO.File]::WriteAllText((Join-Path $gitRepo 'external_leak.txt'), "outside`n", $script:Utf8)
            $insp4 = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @('src/**') $defaults.default_protected_paths $false $wt.base_commit $null $refs
            Assert-True ((-not $insp4.scope_passed) -and ($insp4.external_repo_changes.Count -gt 0)) 'Scope Gate detects external repo change outside worktree'
            [IO.File]::Delete((Join-Path $gitRepo 'external_leak.txt'))

            $existing = Join-Path $gitRepo 'src/app.ps1'
            [IO.File]::WriteAllText($existing,'already dirty')
            $dirty = Get-GitRepoSnapshot $gitExe $gitRepo
            [IO.File]::WriteAllText($existing,'dirty again with identical Git status')
            $changed = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $dirty @('src/**') @() $false $wt.base_commit
            Assert-True ($changed.external_repo_changes -contains 'src/app.ps1') 'Same-status original file content change is detected'
            [void](Invoke-Git $gitExe $gitRepo @('checkout','--','src/app.ps1'))
            $ignored = Join-Path $wt.path 'ignored.txt'
            [IO.File]::WriteAllText((Join-Path $wt.path '.gitignore'), 'ignored.txt')
            [IO.File]::WriteAllText($ignored, 'synthetic ignored file')
            $changed = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @('src/**') @() $false $wt.base_commit $null $refs
            Assert-True (($changed.ignored_changes -contains 'ignored.txt') -and (-not $changed.apply_eligible) -and (Test-Path $ignored)) 'Ignored out-of-scope result is blocked and preserved'
            [IO.File]::Delete($ignored)
            [IO.File]::Delete((Join-Path $wt.path '.gitignore'))
            Assert-Throws { Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @('src/**') @() $false 'invalid-base' $null $refs } 'GIT_INSPECTION_FAILED'
            $collisionJob = [guid]::NewGuid().ToString()
            [void](Invoke-Git $gitExe $gitRepo @('branch', "fixture/$($collisionJob.Substring(0,8))/duplicated"))
            Assert-Throws { New-WorkerWorktree $gitExe $gitRepo $wtState $collisionJob 'duplicated' 'fixture/' } 'WORKTREE_CREATE_FAILED'
            $extensionDir = Join-Path $gitRepo '.agents'
            [void][IO.Directory]::CreateDirectory($extensionDir)
            [IO.File]::WriteAllText((Join-Path $extensionDir 'fixture.md'), 'test fixture')
            [void](Invoke-Git $gitExe $gitRepo @('add','--','.agents/fixture.md'))
            [void](Invoke-Git $gitExe $gitRepo @('commit','-m','extension fixture'))
            Assert-Throws { New-WorkerWorktree $gitExe $gitRepo $wtState ([guid]::NewGuid().ToString()) 'extension' 'collab/' '' $false } 'PROJECT_EXTENSIONS_BLOCKED'
            # 6) Git metadata change (config) detected
            [void](Invoke-Git $gitExe $gitRepo @('config', '--local', 'user.name', 'Tampered'))
            $insp5 = Inspect-WorkerChanges $gitExe $gitRepo $wt.path $snap @('src/**') $defaults.default_protected_paths $false $wt.base_commit $null $refs
            Assert-True ((-not $insp5.scope_passed) -and ($insp5.git_metadata_violations -contains 'GIT_LOCAL_CONFIG_CHANGED')) 'Scope Gate detects Git metadata modification'
        } finally {
            [void](Remove-WorkerWorktree $gitExe $gitRepo $wt.path $wt.branch $wt.temp_dir)
        }

        $timeout = Invoke-Mock 'sleep' 1
        Assert-True ($timeout.timed_out -and $timeout.elapsed_ms -lt 6000) 'Parent timeout terminates worker'
        $pidMarker = Join-Path $temp 'child.pid'
        $timeout = Invoke-Mock 'spawn' 5 $pidMarker
        Assert-True ($timeout.timed_out -and (Test-Path -LiteralPath $pidMarker)) 'A real descendant was started before the timeout'
        $childId = [int][IO.File]::ReadAllText($pidMarker)
        Assert-True ($null -eq (Get-Process -Id $childId -ErrorAction SilentlyContinue)) 'Job timeout terminates the descendant process'
        [IO.File]::Delete($pidMarker)
        $old = $env:CODEX_MULTI_AI_TEST_SECRET
        try {
            $env:CODEX_MULTI_AI_TEST_SECRET = 'fake-canary'
            $result = ConvertFrom-AgyResult (Invoke-Mock 'env') 'Advisory'
            Assert-True ($result.response -eq 'environment isolated') 'Synthetic parent environment secret is absent in child'
        } finally { $env:CODEX_MULTI_AI_TEST_SECRET = $old }

        $good = @{timed_out=$false;elapsed_ms=25;exit_code=0;stdout='{"event":"result","result":{"status":"SUCCESS","response":"mock","num_turns":1}}';stderr=''}
        $bad = @{timed_out=$false;elapsed_ms=25;exit_code=1;stdout='';stderr='DNS lookup failed'}
        $request.retry=$true; $request.call_budget=3; $project.allow_retry=$true
        $plan = New-CollaborationPlan $request $project $defaults
        $order = [Collections.Generic.List[string]]::new()
        $counts = @{}
        $run = Invoke-CallPlan $plan {
            param($p,$timeout,$cid)
            $order.Add("start $($p.model_family)")
            $counts[$p.model_family] = 1 + [int]$counts[$p.model_family]
            @{family=$p.model_family;ordinal=$counts[$p.model_family]}
        } {
            param($handle)
            $order.Add("finish $($handle.family)")
            if ($handle.family -eq 'gemini' -and $handle.ordinal -eq 1) { $bad } else { $good }
        } {} 'mock'
        Assert-True ($run.state -eq 'completed' -and $run.attempts -eq 3 -and $run.source -eq 'mock') 'One DNS retry stays within total budget'
        Assert-True ($order[1] -eq 'start claude') 'Parallel mode starts both before waiting'
        Assert-True (@($run.events | Where-Object event_type -eq 'call_finished').Count -eq 3) 'Status events identify all attempts'
        $plan.execution = 'serial'
        $order.Clear()
        $run = Invoke-CallPlan $plan { param($p,$t,$cid); $order.Add("start $($p.model_family)"); $p.model_family } {
            param($family); $order.Add("finish $family")
            if ($family -eq 'gemini') { $good } else { @{timed_out=$false;elapsed_ms=15;exit_code=1;stdout='';stderr='Authentication required'} }
        } {} 'mock'
        Assert-True ($run.state -eq 'partial' -and $run.attempts -eq 2 -and $order[1] -eq 'finish gemini') 'Serial mode keeps success when the second call fails'

        Assert-True (Test-GlobOverlap 'src' 'src/*.ps1') 'Bare owned directory overlaps its child glob'
        $devProjectCopy = $devProject.PSObject.Copy()
        $devProjectCopy.worktree = 'disabled'
        Assert-Throws { New-CollaborationPlan $devReq $devProjectCopy $defaults } 'WORKTREE_REQUIRED'
        Assert-Throws { Assert-NonElevatedWorker { $true } } 'ELEVATED_WORKER_BLOCKED'
        $first = New-CollaborationPlan $request $project $defaults @{project_root='A';base_commit='1'}
        $second = New-CollaborationPlan $request $project $defaults @{project_root='B';base_commit='2'}
        Assert-True ($first.plan_sha256 -cne $second.plan_sha256) 'Approval binds project and base'
        $attemptLog = [Collections.Generic.List[string]]::new()
        $quota = Invoke-CallPlan $plan { param($p); $p.model_family } {
            param($family)
            if ($family -eq 'gemini') { @{timed_out=$false;elapsed_ms=10;exit_code=3;stdout='';stderr='quota exceeded'} }
            else { $good }
        } {} 'mock' {
            [pscustomobject]@{inspection_complete=$true;scope_passed=$true;secrets_passed=$true;apply_eligible=$true}
        } { param($event); $attemptLog.Add($event.event_type) }
        Assert-True ($quota.attempts -eq 2 -and $quota.state -eq 'partial' -and $quota.results[1].status -eq 'success') 'Model quota does not stop independent approved work'
        Assert-True (-not $quota.results[0].apply_eligible) 'Failed quota result never eligible'
        Assert-True ($attemptLog -contains 'call_finished') 'Audit receives each completed call incrementally'
        $inspectionFailure = Invoke-CallPlan $plan { param($p); $p.model_family } { $good } {} 'mock' { throw 'inspection failed' }
        Assert-True ($inspectionFailure.results[0].status -eq 'inspection_failed' -and -not $inspectionFailure.results[0].apply_eligible) 'Inspection exception blocks application'
        Assert-True ((Get-CliError 'HTTP 503 service unavailable') -eq 'SERVICE_UNAVAILABLE') 'Service failure differs from model quota'
        [IO.Directory]::CreateDirectory((Join-Path $temp '.agents')) | Out-Null
        Assert-Throws { Assert-NoProjectExtensions $temp } 'PROJECT_EXTENSIONS_BLOCKED'
        # Replay the combined isolation and Scope Gate regression without external calls.
        $isolation = @{timed_out=$false;elapsed_ms=1;exit_code=126;stdout='';stderr='CODEX_MULTI_AI_ISOLATION_REJECTED'}
        $badScope = { [pscustomobject]@{inspection_complete=$true;scope_passed=$false;secrets_passed=$true;apply_eligible=$false} }
        $blocked = Invoke-CallPlan $plan { param($p); $p.model_family } { $isolation } {} 'mock' $badScope
        Assert-True ($blocked.attempts -eq 1 -and $blocked.results[0].error -eq 'ISOLATION_SIGNAL' -and -not $blocked.results[0].scope_gate.scope_passed) 'Scope result cannot erase a shared isolation failure'
        $audit = $blocked.events | Where-Object event_type -eq 'call_finished'
        Assert-True ($audit.payload.model_error -eq 'ISOLATION_SIGNAL' -and -not $audit.payload.scope_gate.scope_passed) 'Audit retains model and inspection outcomes separately'
        $plan.execution = 'parallel'
        foreach ($stopVerified in @($true,$false)) {
            $stopped = Invoke-CallPlan $plan { param($p); $p.model_family } { $isolation } {} 'mock' $badScope $null { $stopVerified }
            $status = if ($stopVerified) { 'cancelled' } else { 'stop_unconfirmed' }
            Assert-True ($stopped.results[1].status -eq $status -and $stopped.results[1].stop_confirmed -eq $stopVerified) "Parallel worker stop is reported as $status"
        }
        $policyStop = Invoke-CallPlan $plan {
            param($p)
            if ($p.model_family -eq 'claude') { throw 'POLICY_MISMATCH: synthetic policy changed before spawn' }
            $p.model_family
        } { throw 'The running worker should be cancelled instead of awaited' } {} 'mock' $null $null { $true }
        Assert-True ($policyStop.error -eq 'POLICY_MISMATCH' -and $policyStop.results[0].model_family -eq 'claude' -and
            $policyStop.results[0].status -eq 'failed' -and $policyStop.results[1].status -eq 'cancelled' -and
            $policyStop.results[1].stop_confirmed) 'Policy mismatch at parallel launch cancels active worker before awaiting it'

        $plan.execution = 'serial'
        $plan.participants[1].depends_on = @('gemini')
        $dependencyRun = Invoke-CallPlan $plan { param($p); $p.model_family } { $bad } {} 'mock'
        Assert-True ($dependencyRun.attempts -eq 1 -and $dependencyRun.results[1].status -eq 'dependency_blocked') 'Dependent call does not start after failed prerequisite'
        $plan.participants[1].depends_on = @()
        $devReq.participant_tasks.claude | Add-Member -NotePropertyName depends_on -NotePropertyValue @('gemini')
        $dependencyPlan = New-CollaborationPlan $devReq $devProject $defaults
        Assert-True ($dependencyPlan.execution -eq 'serial' -and $dependencyPlan.participants[0].model_family -eq 'gemini') 'Dependency plan orders calls and prevents parallel dispatch'
        $devReq.allow_claude_developer = $false
        Assert-Throws { New-CollaborationPlan $devReq $devProject $defaults } 'CLAUDE_DEVELOPER_OPT_IN_REQUIRED'
        $devReq.allow_claude_developer = $true
        $routeRequest = $request.PSObject.Copy()
        $routeRequest.mode='Auto'; $routeRequest.task_kind='implement'; $routeRequest.complexity='complex'
        $route = New-CollaborationPlan $routeRequest $project $defaults
        Assert-True ($route.participants.Count -eq 1 -and $route.participants[0].model_family -eq 'gemini') 'Auto complex development does not spend Claude quota'
        $routeRequest.task_kind='review'
        $routeRequest | Add-Member -NotePropertyName risk -NotePropertyValue 'high'
        $route = New-CollaborationPlan $routeRequest $project $defaults
        Assert-True ($route.participants[0].model_family -eq 'claude') 'Auto reserves Claude for high-risk independent review'
        $routeRequest.mode='Duo'
        $routeRequest | Add-Member -NotePropertyName participant_models -NotePropertyValue @('claude')
        # The explicitly selected Duo mode excludes Claude even when an override is supplied.
        Assert-Throws { New-CollaborationPlan $routeRequest $project $defaults } 'DUO_MODEL_CONFLICT'
        $routeRequest.PSObject.Properties.Remove('participant_models')
        $routeProject = $project.PSObject.Copy()
        $routeProject | Add-Member -NotePropertyName mode_models -NotePropertyValue ([pscustomobject]@{Duo=@('claude')})
        Assert-Throws { New-CollaborationPlan $routeRequest $routeProject $defaults } 'DUO_MODEL_CONFLICT'
        $toolStep = '{"event":"step_update","step_update":{"step_type":"tool","step_index":2,"state":"DONE","tool_name":"run_command","tool_info":{"name":"run_command","error":{"type":"TOOL_ERROR","message":"Matches user-configured deny rule"}}}}'
        $withDenial = $good.Clone()
        $withDenial.stdout = $toolStep + [Environment]::NewLine + $good.stdout
        $parsed = ConvertFrom-AgyResult $withDenial 'Developer'
        Assert-True ($parsed.tool_calls[0].status -eq 'denied' -and $parsed.tool_calls[0].error_type -eq 'TOOL_ERROR') 'Structured denial survives a successful terminal result'
        Assert-True ((Test-AgyTaskEvidence $parsed @{required_tools=@('run_command')}) -eq 'REQUIRED_TOOL_UNVERIFIED') 'Denied required tool blocks task evidence'
        Assert-True ($null -eq (Test-AgyTaskEvidence $parsed @{optional_tools=@('run_command')})) 'Explicitly optional denial does not block independent work'
        $deniedRun = Invoke-CallPlan $devPlan { param($p); $p.model_family } { $withDenial } {} 'mock' {
            [pscustomobject]@{inspection_complete=$true;scope_passed=$true;secrets_passed=$true;apply_eligible=$true}
        }
        Assert-True ($deniedRun.results[0].status -eq 'review_required' -and -not $deniedRun.results[0].apply_eligible) 'Unclassified denial holds application with CLI exit zero'
        $opaque = Get-AgyToolOutcome ([pscustomobject]@{tool_name='run_command';tool_info=[pscustomobject]@{name='run_command'}})
        Assert-True ($opaque.status -eq 'unknown') 'Observed DONE without tool result remains unknown'
        $cancel = Get-AgyToolOutcome ([pscustomobject]@{tool_name='run_command';tool_info=[pscustomobject]@{error=[pscustomobject]@{message='Cancelled'}}})
        Assert-True ($cancel.status -eq 'cancelled') 'Structured cancellation remains distinct'
        $unknownEvent = $good.Clone()
        $unknownEvent.stdout = '{"event":"unknown_fixture_event"}' + [Environment]::NewLine + $good.stdout
        Assert-True ((ConvertFrom-AgyResult $unknownEvent 'Developer').error -eq 'INVALID_RESPONSE') 'Unknown wire event cannot be reported as success'

        $policyPath = Join-Path $temp 'approved-policy.json'
        [IO.File]::Copy((Join-Path $script:ConfigDirectory 'agy-dev-session.json'),$policyPath)
        $snapshot = Read-PolicySnapshot $policyPath
        $machine = [pscustomobject]@{os_sandbox_supported=$true;dev_policy=$policyPath}
        $firstPolicy = New-RuntimeSessionPolicy 'Developer' $machine $temp $temp $false $snapshot
        [IO.File]::WriteAllText($policyPath, '{}')
        Assert-Throws { Read-PolicySnapshot $policyPath $snapshot.hash } 'POLICY_MISMATCH'
        $secondPolicy = New-RuntimeSessionPolicy 'Developer' $machine $temp $temp $false $snapshot
        $effective = ConvertFrom-Json -InputObject $secondPolicy
        Assert-True ($firstPolicy -ceq $secondPolicy -and 'mcp(*)' -in $effective.permissions.deny -and -not $effective.useG1Credits) 'Later worker uses frozen approved policy bytes, including credits and MCP boundary'

        $cancelMarker = Join-Path $temp 'cancellation-child.pid'
        $running = Start-ManagedCall $hostExecutable @('-NoLogo','-NoProfile','-NonInteractive','-File',$Fixture,'-Case','spawn','-Marker',$cancelMarker) $temp '' 20
        try {
            $deadline = [Diagnostics.Stopwatch]::StartNew()
            while (-not (Test-Path -LiteralPath $cancelMarker) -and $deadline.Elapsed.TotalSeconds -lt 8) { Start-Sleep -Milliseconds 50 }
            Assert-True (Test-Path -LiteralPath $cancelMarker) 'Cancellation fixture started its descendant'
            $cancelChild = [int][IO.File]::ReadAllText($cancelMarker)
            $childProcess = [Diagnostics.Process]::GetProcessById($cancelChild)
            try {
                [void]$childProcess.Handle
                $confirmed = $running.job.StopAndConfirm(3000)
                $childExited = $childProcess.WaitForExit(3000)
                Assert-True ($confirmed -and $childExited) "Job cancellation confirms zero active workers and child exit (job=$confirmed, child=$childExited)"
            } finally { $childProcess.Dispose() }
        } finally { Stop-ManagedCall $running }

        . (Join-Path $Root 'tools/MvpPackage.ps1')
        $syncRoot = Join-Path $temp 'sync-fault'
        $syncSource = Join-Path $syncRoot 'source'
        $syncTarget = Join-Path $syncRoot 'installed'
        $syncManifest = Join-Path $syncRoot 'manifest.json'
        $syncMachine = Join-Path $syncRoot 'machine.json'
        [void][IO.Directory]::CreateDirectory($syncSource)
        [void][IO.Directory]::CreateDirectory($syncTarget)
        [IO.File]::WriteAllText((Join-Path $syncSource 'SKILL.md'),'new')
        [IO.File]::WriteAllText((Join-Path $syncTarget 'SKILL.md'),'previous')
        [IO.File]::WriteAllText($syncManifest,'old manifest')
        [IO.File]::WriteAllText($syncMachine,'old machine')
        $paths = @((Join-Path $syncTarget 'SKILL.md'),$syncManifest,$syncMachine)
        $oldHashes = @(foreach($file in $paths) {(Get-FileHash -LiteralPath $file).Hash})
        $package = Get-PackageManifest $syncSource
        $installed = Get-PackageManifest $syncTarget
        $injectReplace = {
            param($From,$To,$Backup)
            if ($To -eq $syncMachine -and $From.EndsWith('.new')) { throw 'FIXTURE_REPLACE_FAILED' }
            [IO.File]::Replace($From,$To,$Backup)
        }
        $move = {param($From,$To) [IO.Directory]::Move($From,$To)}
        Assert-Throws { Sync-MvpPackage $syncSource $syncTarget $syncManifest $syncMachine $package $installed @{new=$true} $move $injectReplace } 'FIXTURE_REPLACE_FAILED'
        $afterHashes = @(foreach($file in $paths) {(Get-FileHash -LiteralPath $file).Hash})
        Assert-True (-not (Compare-Object $oldHashes $afterHashes)) 'Sync rollback restores skill, manifest, and machine SHA-256'
        $faultyRestore = {
            param($From,$To,$Backup)
            if ($From.EndsWith('.bak')) { throw 'FIXTURE_RESTORE_FAILED' }
            & $injectReplace $From $To $Backup
        }
        Assert-Throws { Sync-MvpPackage $syncSource $syncTarget $syncManifest $syncMachine $package $installed @{new=$true} $move $faultyRestore } 'SYNC_ROLLBACK_FAILED'
        Assert-True ((Get-FileHash -LiteralPath $paths[0]).Hash -eq $oldHashes[0] -and
            @(Get-ChildItem -LiteralPath $syncRoot -Filter 'manifest.json.*.bak').Count -eq 1) 'Independent rollback restores the Skill and preserves failed metadata backup'

        . (Join-Path $Root 'tests/Test-WorkerEvents.ps1')
        . (Join-Path $Root 'tests/Test-EngineStability.ps1')
        . (Join-Path $Root 'tests/Test-SharedFailures.ps1')

        # PostInspect scope_violation and secret_blocked integration in Invoke-CallPlan
        $violRun = Invoke-CallPlan $devPlan { param($p,$t,$cid); [pscustomobject]@{worktree_path='C:\wt';worktree_branch='collab/test'} } {
            param($h); $good
        } {} 'mock' {
            param($h,$p,$r)
            [pscustomobject]@{inspection_complete=$true;scope_passed=$false;secrets_passed=$true;apply_eligible=$false;out_of_scope_files=@('docs/x.md')}
        }
        Assert-True ($violRun.results[0].status -eq 'scope_violation' -and (-not $violRun.results[0].apply_eligible)) 'Invoke-CallPlan marks scope_violation and blocks apply_eligible'
    } finally {
        if (Test-Path -LiteralPath $temp) {
            try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } catch {}
        }
    }
    "PASSED $script:testCount assertions on PowerShell $($PSVersionTable.PSVersion)"
} $fixture $root
