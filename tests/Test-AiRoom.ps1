$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'skill/multi-ai-collab/scripts/Collaboration.psm1') -Force
$module=Get-Module Collaboration
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('ai-room-test-'+[guid]::NewGuid().ToString('N'))
try {
    & $module {
        param($FixtureRoot)
        $script:TestHome=$FixtureRoot
        function script:Get-StateDirectory { Join-Path $script:TestHome 'state' }
        function Check($Ok,[string]$Label) {
            if (-not $Ok) { throw ('FAIL: '+$Label) }
            Write-Output ('PASS: '+$Label)
        }
        function Reject([scriptblock]$Code,[string]$Expected) {
            $rejected=$false
            try { & $Code | Out-Null } catch { $rejected=$_.Exception.Message.StartsWith($Expected+':') }
            Check $rejected $Expected
        }
        $root=Join-Path $FixtureRoot 'project'
        $policy=[pscustomobject]@{schema_version=1;project_id='room-fixture';enabled=$true;models=@('gemini','claude')
            max_calls=3;allow_parallel=$false;allow_retry=$false}
        Save-LocalRecord (Join-Path $root '.codex/multi-ai.json') $policy
        [void](Invoke-DotCollaboration RegisterLocal ([pscustomobject]@{project_id=$policy.project_id;goal='Check exact selection'
            priority=10;pc_id='fixture-pc';mode='Duo';share_messages=$false;share_results=$false}) $root)
        $gpt=[pscustomobject]@{model='gpt-6.2-sol';effort='low'}
        $selection=[pscustomobject]@{gemini='gemini-4-neon-low'}
        $req=[pscustomobject]@{project_id=$policy.project_id;request_id=[guid]::NewGuid().ToString();kind='discussion'
            topic='Synthetic menu';goal='Choose one lunch';style='Debate';mode='Duo';call_budget=2;max_rounds=2
            codex_selection=$gpt;model_selection=$selection}
        $work=Invoke-DotCollaboration Submit $req
        $local=[pscustomobject]@{project_id=$req.project_id;request_id=$req.request_id;permission_mode='Advisory'}
        Reject { Invoke-DotCollaboration PrepareLocal $local } CODEX_SELECTION_UNVERIFIED
        $local | Add-Member -NotePropertyName observed_codex -NotePropertyValue ([pscustomobject]@{model='gpt-6.2-astra';effort='low'})
        Reject { Invoke-DotCollaboration PrepareLocal $local } CODEX_SELECTION_MISMATCH
        $local.observed_codex=$gpt
        $prepared=Invoke-DotCollaboration PrepareLocal $local
        $id=$prepared.status.discussion_id
        $discussion=Invoke-Discussion Status $id $root
        Check (($discussion.participants.model_family -join ',') -ceq 'gpt,gemini') 'Duo excludes Claude'
        $opinion=[pscustomobject]@{text='A synthetic independent opinion.'}
        Reject { Invoke-Discussion RegisterGpt $id $root $opinion } CODEX_SELECTION_UNVERIFIED
        $opinion | Add-Member -NotePropertyName observed_codex -NotePropertyValue $gpt
        [void](Invoke-Discussion RegisterGpt $id $root $opinion)
        $turn=Invoke-Discussion PlanTurn $id $root ([pscustomobject]@{model='gemini'})
        Check ($turn.pending.plan.participants[0].requested_model -ceq 'gemini-4-neon-low' -and
            $turn.pending.plan.participants[0].reasoning_effort -ceq 'low') 'Duo carries the selected model and effort through planning'
        $plan=$turn.pending.plan
        $revised=$turn.pending.request.PSObject.Copy()
        $revised.model_selection=[pscustomobject]@{gemini='gemini-4-neon-medium'}
        $updated=Invoke-LocalCollaborationRequest Plan $root $revised
        Check ($plan.plan_sha256 -cne $updated.plan_sha256) 'Changing only effort changes the plan hash'
        $approval=[pscustomobject]@{schema_version=1;approval_ref=[guid]::NewGuid().ToString();job_id=$plan.job_id
            plan_sha256=$plan.plan_sha256;approved_input_scope=$plan.approved_input_scope;call_budget=$plan.call_budget}
        Reject { Assert-Approval $approval $updated } APPROVAL_REQUIRED
        $changed=$req.PSObject.Copy()
        $changed.model_selection=[pscustomobject]@{gemini='gemini-4-neon-medium'}
        Reject { Invoke-DotCollaboration Submit $changed } REQUEST_CONFLICT
        $changed.request_id=[guid]::NewGuid().ToString()
        $changed.model_selection=[pscustomobject]@{gemini='unknown-model'}
        Reject { Invoke-DotCollaboration Submit $changed } MODEL_NOT_ALLOWED
        Check (-not (Test-Path -LiteralPath (Join-Path (Get-StateDirectory) 'runs'))) 'No external run occurred'
    } $fixture
} finally {
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
