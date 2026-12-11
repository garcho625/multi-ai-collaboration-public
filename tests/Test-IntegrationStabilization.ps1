$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
$modulePath=Join-Path $repo 'skill/multi-ai-collab/scripts/Collaboration.psm1'
Import-Module $modulePath -Force
$prefix=Join-Path ([IO.Path]::GetTempPath()) 'multi-ai-stabilization-'
$fixture=[IO.Path]::GetFullPath($prefix+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
try {
    & (Get-Module Collaboration) {
        param($Fixture,$ModulePath)
        $script:TestState=Join-Path $Fixture 'state'
        function script:Get-StateDirectory { $script:TestState }
        $script:Count=0
        function Check($Condition,[string] $Name) {
            if (-not $Condition) { throw ('FAIL: '+$Name) }
            $script:Count++
            Write-Host ('PASS: '+$Name)
        }
        function Reject([scriptblock] $Operation,[string] $Code) {
            $actual=$null
            try { & $Operation | Out-Null } catch { $actual=$_.Exception.Message }
            Check ($actual -and $actual.StartsWith($Code+':')) $Code
        }
        function Approval($Plan,[string] $File) {
            Save-LocalRecord $File ([pscustomobject]@{schema_version=1;approval_ref=[guid]::NewGuid().ToString();job_id=$Plan.job_id
                approved_input_scope=$Plan.approved_input_scope;call_budget=$Plan.call_budget;plan_sha256=$Plan.plan_sha256})
        }
        function Session([string] $Mode='Duo') {
            $id=[guid]::NewGuid().ToString()
            $settings=[pscustomobject]@{project_id=$config.project_id;topic='Synthetic discussion';goal='Compare two options'
                mode=$Mode;style='Debate';permission_mode='Advisory';max_rounds=2;call_budget=6}
            [void](Invoke-Discussion Create $id $project $settings)
            [void](Invoke-Discussion RegisterGpt $id $project ([pscustomobject]@{text='Independent Codex test fixture'}))
            $id
        }
        function Submit([string] $Mode,[string] $Parent,[string] $Kind='development') {
            $request=[pscustomobject]@{project_id=$config.project_id;request_id=[guid]::NewGuid().ToString()
                kind=$Kind;topic='Synthetic request';goal='Check the resulting plan';call_budget=2}
            if ($Mode) { $request | Add-Member -NotePropertyName mode -NotePropertyValue $Mode }
            if ($Parent) { $request | Add-Member -NotePropertyName follow_up_to -NotePropertyValue $Parent }
            if ($Kind -ceq 'discussion') { $request | Add-Member -NotePropertyName style -NotePropertyValue Debate }
            Invoke-DotCollaboration Submit $request
        }
        function Prepare($Work) {
            Invoke-DotCollaboration PrepareLocal ([pscustomobject]@{project_id=$Work.project_id;request_id=$Work.request_id;permission_mode='Advisory'})
        }
        function CompleteFixture($State,$Run,[string] $Fallback='EXECUTION_UNCONFIRMED') {
            $State.active=$State.pending; $State.pending=$null; $State.state='running'
            $State.reserved_calls+=$State.active.plan.call_budget
            Complete-DiscussionTurn $State $Run $Fallback
            Save-LocalRecord (Get-LocalRecordPath 'discussions' $State.discussion_id) $State
        }

        $project=Join-Path $Fixture 'project'
        $config=[pscustomobject]@{schema_version=1;project_id='stabilize-test';enabled=$true;models=@('gemini','claude')
            max_calls=3;allow_parallel=$false;allow_retry=$true}
        Save-LocalRecord (Join-Path $project '.codex/multi-ai.json') $config
        $gemini=[pscustomobject]@{model='gemini'}
        $p=[pscustomobject]@{project_id=$config.project_id;goal='Synthetic local registry';priority=1;pc_id='fixture-pc'
            mode='Team';share_messages=$true;share_results=$true}
        [void](Invoke-DotCollaboration RegisterLocal $p $project)
        $work=Submit 'Team' '' 'discussion'
        [void](Prepare $work)
        $sid=$work.discussion_id
        $dotKey=[pscustomobject]@{project_id=$work.project_id;request_id=$work.request_id}
        [void](Invoke-Discussion RegisterGpt $sid $project ([pscustomobject]@{text='Independent Codex test fixture'}))
        $state=Invoke-Discussion PlanTurn $sid $project $gemini
        $canary='SyntheticCredential'+'Twelve99'
        $nested='Example structure: {"password":"'+$canary+'"}'
        $escaped='Escaped structure: {\"password\":\"'+$canary+'\"}'
        $encodedKey='Configuration: {"\u0070assword":"'+$canary+'"}'
        $safe='Example structure: {"label":"queue","items":[{"count":2}]}'
        Check (-not (Test-SensitiveText $safe)) 'INT-01 accepts harmless nested output'
        foreach ($value in @($nested,$escaped,$encodedKey,('{"body":'+($nested | ConvertTo-Json -Compress)+'}'))) {
            Check (Test-SensitiveText $value) 'INT-01 blocks nested, escaped or encoded structured secrets'
        }
        $broken='Malformed structure: {"password":'
        $deep='{"nested":'+('['*17)+'0'+(']'*17)+'}'
        $fence=([string][char]96)*3
        Check ((Get-CollabContentFinding $broken) -eq 'unverified') 'INT-01 malformed structured fragment is unverified'
        Check ((Get-CollabContentFinding $deep) -eq 'unverified') 'INT-01 depth limit is unverified'
        Check ((Get-CollabContentFinding ('{"s":"'+('x'*262144)+'"}')) -eq 'unverified') 'INT-01 structured size limit is unverified'
        Check ((Get-CollabContentFinding ($fence+'json'+[Environment]::NewLine+'malformed')) -eq 'unverified') 'INT-01 malformed JSON fence is unverified'
        foreach ($text in @($safe,$nested,$broken)) {
            $wire=[pscustomobject]@{event='result';result=@{status='SUCCESS';num_turns=1;response=$text}} | ConvertTo-Json -Depth 8 -Compress
            $raw=@{stdout=$wire;stderr='';exit_code=0;elapsed_ms=1;timed_out=$false}
            $result=ConvertFrom-AgyResult $raw Advisory -TerminalEvidenceOnly
            if ($text -ceq $safe) { Check ($result.response -ceq $safe) 'INT-01 successful harmless response is preserved' }
            else { Check (-not $result.response -and -not $result.terminal_events[0].raw -and $result.terminal_events[0].sha256) 'INT-01 unsafe result preserves safe evidence only' }
        }
        $wire=[pscustomobject]@{event='result';result=@{status='SUCCESS';num_turns=1;response=$nested}} | ConvertTo-Json -Depth 8 -Compress
        $quota='{"event":"result","result":{"status":"ERROR","error":"Quota exceeded","num_turns":1}}'
        $result=ConvertFrom-AgyResult @{stdout=($wire+[Environment]::NewLine+$quota);stderr='';exit_code=0} Advisory -TerminalEvidenceOnly
        Check ($result.terminal_state -ceq 'conflicting' -and -not (($result|ConvertTo-Json -Depth 12 -Compress).Contains($canary))) 'INT-01 conflicting terminals expose no secret'
        $run=Invoke-CallPlan $state.pending.plan { 'fixture' } {
            @{stdout=$wire;stderr='';exit_code=0;elapsed_ms=1;timed_out=$false}
        } {} 'fixture'
        $audit=$run.events | Where-Object event_type -ceq 'call_finished'
        Check (-not (($run.results|ConvertTo-Json -Depth 13 -Compress).Contains($canary)) -and
            -not (($audit|ConvertTo-Json -Depth 13 -Compress).Contains($canary))) 'INT-01 result JSON and audit cannot contain nested canary'
        CompleteFixture $state $run
        Check ($state.messages.Count -eq 1 -and -not (($state|ConvertTo-Json -Depth 20 -Compress).Contains($canary))) 'INT-01 no hidden canary or made-up utterance in discussion'
        $legacy=[pscustomobject]@{message_id=[guid]::NewGuid().ToString();round=1;model_family='gemini';source='antigravity_cli'
            status='success';response=$nested;shareable=$true}
        $state.messages+=@($legacy)
        Save-LocalRecord (Get-LocalRecordPath 'discussions' $sid) $state
        Check (-not (Invoke-DotCollaboration Messages $dotKey).messages[-1].response) 'INT-01 Dot withholds unsafe historical message despite opt-in'
        [void](Invoke-Discussion NextRound $sid)
        Reject { Invoke-Discussion PlanTurn $sid $project ([pscustomobject]@{model='claude';reference_ids=@($legacy.message_id)}) } UNSAFE_TEXT
        Check (-not (Invoke-Discussion Status $sid).pending) 'INT-01 unsafe peer text never reaches a new plan'

        $parent=Submit 'Duo'
        foreach ($mode in @('Team','Auto')) {
            $p.mode=$mode; [void](Invoke-DotCollaboration RegisterLocal $p $project)
            $child=Submit '' $parent.request_id
            $plan=(Prepare $child).plan
            Check ($child.mode -ceq 'Duo' -and ($plan.participants.model_family -join ',') -ceq 'gemini') ('INT-02 inherits Duo over '+$mode)
        }
        $explicit=Submit 'Team' $parent.request_id
        $plan=(Prepare $explicit).plan
        $oldApproval=Join-Path $Fixture 'old-approval.json'
        Approval (Prepare $parent).plan $oldApproval
        Check (($plan.participants.model_family -join ',') -ceq 'gemini,claude') 'INT-02 explicit mode change gets a separate Team plan'
        Reject { Invoke-DotCollaboration ExecuteDevelopmentLocal ([pscustomobject]@{project_id=$config.project_id;request_id=$explicit.request_id}) $null $oldApproval } APPROVAL_REQUIRED
        $childDiscussion=Submit '' $parent.request_id 'discussion'
        [void](Prepare $childDiscussion)
        $d=$childDiscussion.discussion_id
        [void](Invoke-Discussion Pause $d); [void](Invoke-Discussion Resume $d)
        Check ((Invoke-Discussion Status $d).mode -ceq 'Duo') 'INT-02 inherited Duo persists through resume'
        Reject { Invoke-Discussion PlanTurn $d $project ([pscustomobject]@{model='claude'}) } MODEL_NOT_ALLOWED

        $git=Resolve-GitExecutable
        $scratch=Join-Path $Fixture 'git-fixture'
        [void][IO.Directory]::CreateDirectory($scratch)
        foreach ($cmd in @(@('init','-q'), @('-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','--allow-empty','-m','fixture'))) {
            if ((Invoke-Git $git $scratch $cmd).exit_code) { throw 'Fixture Git command failed.' }
        }
        $before=Get-GitRepoSnapshot $git $scratch
        $wt=New-WorkerWorktree $git $scratch (Join-Path $Fixture 'workers') ([guid]::NewGuid().ToString()) 'call-1' 'fixture/'
        try {
            $refs=@("refs/heads/$($wt.branch) $($wt.base_commit)")
            $path=Join-Path $wt.path 'fixture.txt'
            function Gate { Inspect-WorkerChanges $git $scratch $wt.path $before @('*.txt') @() $false $wt.base_commit $null $refs }
            foreach ($size in @(524287,524288)) {
                [IO.File]::WriteAllText($path,('x'*$size),$script:Utf8)
                $gate=Gate
                Check ($gate.inspection_complete -and $gate.secrets_passed -and $gate.apply_eligible) ('INT-03 safe size '+$size)
            }
            foreach ($size in @(524289,524321)) {
                $suffix=[Environment]::NewLine+'password='+$canary
                [IO.File]::WriteAllText($path,(('x'*($size-$suffix.Length))+$suffix),$script:Utf8)
                $gate=Gate
                $decision=Get-ScopeGateDecision $gate
                Check (-not $gate.inspection_complete -and $null -eq $gate.secrets_passed -and -not $decision.apply_eligible -and
                    $decision.common_errors[0] -eq 'GIT_INSPECTION_FAILED' -and $gate.unverified_content[0].reason -eq 'size_limit') ('INT-03 size is unverified '+$size)
            }
            [IO.File]::WriteAllText($path,(('Q'*8189)+[char]10+'password='+$canary),$script:Utf8)
            $gate=Gate
            Check ($gate.inspection_complete -and -not $gate.secrets_passed -and -not $gate.apply_eligible) 'INT-03 matches secret across 8 KiB reads'
            [IO.File]::WriteAllText($path,('password='+$canary),[Text.UnicodeEncoding]::new($true,$true,$true))
            Check ((Get-WorktreeFileContentFinding $path) -eq 'sensitive') 'INT-03 detects UTF-16 BOM secret'
            [IO.File]::WriteAllBytes($path,[byte[]]@(0,11,255,1))
            Check (-not (Gate).inspection_complete) 'INT-03 invalid binary is unverified'
            [IO.File]::WriteAllText($path,'plain normal content',$script:Utf8)
            $held=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
            try {
                $gate=Gate
                Check (-not $gate.inspection_complete -and -not $gate.apply_eligible -and
                    $gate.unverified_content[0].reason -eq 'read_failed') 'INT-03 inaccessible file best effort fails closed'
            } finally { $held.Dispose() }
            Check ((Gate).apply_eligible) 'INT-03 safe file eligible after lock release'
        } finally { [void](Remove-WorkerWorktree $git $scratch $wt.path $wt.branch $wt.temp_dir) }

        $id=Session
        $start=Invoke-Discussion PlanTurn $id $project $gemini
        $same=Invoke-Discussion PlanTurn $id $project $gemini
        Check ($start.pending.plan.job_id -ceq $same.pending.plan.job_id -and $same.reserved_calls -eq 0) 'INT-04 pending repeated request returns existing plan'
        CompleteFixture $start ([pscustomobject]@{state='completed';attempts=1;results=@()})
        Reject { Invoke-Discussion PlanTurn $id $project $gemini } DUPLICATE_TURN
        [void](Invoke-Discussion AddQuestion $id $project ([pscustomobject]@{target='gemini';text='Consider a new estimate.'}))
        $new=Invoke-Discussion PlanTurn $id $project ([pscustomobject]@{model='gemini';retry=$true})
        Check ($new.pending.plan.job_id -cne $start.turns[0].job_id -and $new.pending.plan.retry -and
            $new.pending.plan.call_budget -eq 2) 'INT-04 new question allows separate retry budget'
        CompleteFixture $new $null
        Reject { Invoke-Discussion PlanTurn $id $project $gemini } DUPLICATE_TURN
        Check ($new.turns[-1].failure.external_call_attempted -eq $null -and $new.reserved_calls -eq 3) 'INT-04 uncertain send remains reserved and is not replayed'

        $id=Session
        $releaseName='Local\CollabStableFixture-'+[guid]::NewGuid().ToString('N')
        $release=[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,$releaseName)
        $jobs=@()
        try {
            foreach ($i in 1..2) {
                $readyPath=Join-Path $Fixture ('ready-'+$i)
                $jobs+=Start-Job -ScriptBlock {
                    param($ModulePath,$State,$Project,$Id,$ReleaseName,$Ready)
                    $ErrorActionPreference='Stop'
                    Import-Module $ModulePath -Force
                    $gate=[Threading.EventWaitHandle]::OpenExisting($ReleaseName)
                    try {
                        [IO.File]::WriteAllText($Ready,'ready')
                        if (-not $gate.WaitOne(15000)) { throw 'Concurrent fixture release timed out.' }
                        & (Get-Module Collaboration) {
                            param($State,$Project,$Id)
                            $script:TestState=$State
                            function script:Get-StateDirectory { $script:TestState }
                            (Invoke-Discussion PlanTurn $Id $Project ([pscustomobject]@{model='gemini'})).pending.plan.job_id
                        } $State $Project $Id
                    } finally { $gate.Dispose() }
                } -ArgumentList $ModulePath,$script:TestState,$project,$id,$releaseName,$readyPath
            }
            $timer=[Diagnostics.Stopwatch]::StartNew()
            while ((-not (Test-Path -LiteralPath (Join-Path $Fixture 'ready-1')) -or
                -not (Test-Path -LiteralPath (Join-Path $Fixture 'ready-2'))) -and $timer.ElapsedMilliseconds -lt 12000) {
                Start-Sleep -Milliseconds 50
            }
            if ($timer.ElapsedMilliseconds -ge 12000) { throw 'Concurrent fixture did not rendezvous.' }
            [void]$release.Set()
            $null=Wait-Job -Job $jobs -Timeout 15
            if (@($jobs | Where-Object State -ne 'Completed').Count) { throw 'Concurrent plan request failed.' }
            $got=@($jobs | Receive-Job)
            Check ($got.Count -eq 2 -and $got[0] -ceq $got[1]) 'INT-04 two simultaneous processes receive one plan ID'
        } finally {
            [void]$release.Set()
            if ($jobs.Count) { $jobs | Remove-Job -Force }
            $release.Dispose()
        }

        $queued=Submit 'Duo' '' 'discussion'
        [void](Prepare $queued)
        $d=$queued.discussion_id
        [void](Invoke-Discussion RegisterGpt $d $project ([pscustomobject]@{text='Synthetic independent starting opinion'}))
        $planned=(Invoke-Discussion PlanTurn $d $project $gemini).pending.plan
        $approvalPath=Join-Path $Fixture 'approval.json'
        Approval $planned $approvalPath
        function script:Get-MachineCheck { [pscustomobject]@{os_sandbox_supported=$true} }
        function script:Assert-AgentDiscovery {}
        function script:Invoke-AgyMetadata {
            param($Machine,$StateDirectory,$Command,$ExecutionEvidence)
            $ExecutionEvidence.metadata_process_started=$true
            @{exit_code=0;timed_out=$false;stdout='fixture-model-only';stderr=''}
        }
        $failed=Invoke-Discussion ExecuteTurn $d $project $null $approvalPath
        $turn=$failed.turns[-1]
        $ev=$failed.events | Where-Object event_type -ceq 'discussion_turn_recorded'
        Check ($turn.error -ceq 'MODEL_UNAVAILABLE' -and $turn.failure.stage -ceq 'model_preflight' -and
            $turn.failure.requested_model -ceq $planned.participants[0].requested_model -and $ev.payload.error -ceq $turn.error) 'INT-05 model validation failure preserved in actual execution preflight path'
        Check (-not $turn.failure.external_call_attempted -and -not $turn.failure.worker_process_started -and
            $turn.failure.metadata_process_started -and -not $turn.failure.budget_used -and $turn.failure.attempt_count -eq 0 -and
            $turn.failure.reserved_budget -eq 1 -and -not $turn.failure.automatic_retry) 'INT-05 metadata process and held budget distinguished from actual call and worker'
        $lookup=Invoke-DotCollaboration Status ([pscustomobject]@{project_id=$config.project_id;request_id=$queued.request_id})
        Check ($lookup.turn_failures[0].failure.code -ceq $turn.error -and $failed.messages.Count -eq 1 -and
            $failed.messages[0].model_family -ceq 'gpt') 'INT-05 Dot exposes the same failure and no fictitious Gemini utterance'
        Write-Host "PASSED $script:Count stabilization assertions on PowerShell $($PSVersionTable.PSVersion)"
    } $fixture $modulePath
} finally {
    if ($fixture.StartsWith([IO.Path]::GetFullPath($prefix),[StringComparison]::OrdinalIgnoreCase)) {
        $items=@(Get-ChildItem -Recurse -Force -File -LiteralPath $fixture)
        foreach ($file in $items) {
            if ($file.Attributes -band [IO.FileAttributes]::ReadOnly) {
                [IO.File]::SetAttributes($file.FullName,($file.Attributes -band (-bnot [IO.FileAttributes]::ReadOnly)))
            }
        }
        [IO.Directory]::Delete($fixture,$true)
    }
}
