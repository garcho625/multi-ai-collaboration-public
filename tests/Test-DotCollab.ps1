$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'skill/multi-ai-collab/scripts/Collaboration.psm1') -Force
$module=Get-Module Collaboration
$fixture=[IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('collab-dot-test-'+[guid]::NewGuid().ToString('N'))))
[void][IO.Directory]::CreateDirectory($fixture)
try {
    & $module {
        param($FixtureRoot)
        $script:TestHome=$FixtureRoot
        function script:Get-StateDirectory { Join-Path $script:TestHome 'state' }
        $script:Count=0
        function Assert-Check($Ok,[string]$Label) {
            if (-not $Ok) { throw ('FAIL: '+$Label) }
            $script:Count++; Write-Host ('PASS: '+$Label)
        }
        function Assert-Rejected([scriptblock]$Code,[string]$Expected) {
            $rejected=$false
            try { & $Code | Out-Null } catch { $rejected=$_.Exception.Message.StartsWith($Expected+':') }
            Assert-Check $rejected $Expected
        }
        $config=[pscustomobject]@{schema_version=1;project_id='dot-fixture';enabled=$true;models=@('gemini','claude')
            max_calls=3;allow_parallel=$false;allow_retry=$false}
        $reg=[pscustomobject]@{project_id=$config.project_id;goal='Manage synthetic work';priority=10;pc_id='fixture-pc'
            mode='Duo';share_messages=$false;share_results=$false}
        $projectRoot=Join-Path $FixtureRoot 'project'
        Save-LocalRecord (Join-Path $projectRoot '.codex/multi-ai.json') $config
        $first=Invoke-DotCollaboration RegisterLocal $reg $projectRoot
        Assert-Check ($first.access -eq 'available_locally' -and $first.native_connection -eq 'unverified' -and -not $first.root) 'Registered project shows local availability with no absolute path'
        $config2=$config.PSObject.Copy();$config2.project_id='dot-fixture-two'
        $root2=Join-Path $FixtureRoot 'other'
        Save-LocalRecord (Join-Path $root2 '.codex/multi-ai.json') $config2
        $reg2=$reg.PSObject.Copy();$reg2.project_id=$config2.project_id
        [void](Invoke-DotCollaboration RegisterLocal $reg2 $root2)
        Assert-Check ((Invoke-DotCollaboration ListProjects).projects.Count -eq 2) 'Lists two project identities'
        $request=[pscustomobject]@{project_id=$config.project_id;request_id=[guid]::NewGuid().ToString();kind='discussion'
            topic='Synthetic discussion';goal='Compare two options';style='Consensus';pc_id=$reg.pc_id}
        $requestKey=[pscustomobject]@{project_id=$request.project_id;request_id=$request.request_id}
        $submitted=Invoke-DotCollaboration Submit $request
        Assert-Check ($submitted.state -eq 'queued' -and $submitted.mode -eq 'Duo' -and
            (Invoke-DotCollaboration Submit $request).work_id -eq $submitted.work_id) 'Duplicate request returns same work without replanning'
        $conflict=$request.PSObject.Copy();$conflict.goal='Different objective'
        Assert-Rejected { Invoke-DotCollaboration Submit $conflict } REQUEST_CONFLICT
        $untrusted=$request.PSObject.Copy();$untrusted | Add-Member -NotePropertyName command -NotePropertyValue 'synthetic command'
        Assert-Rejected { Invoke-DotCollaboration Submit $untrusted } INVALID_INPUT
        $unavailable=$request.PSObject.Copy();$unavailable.pc_id='other-pc'
        Assert-Rejected { Invoke-DotCollaboration Submit $unavailable } PC_UNAVAILABLE
        $unknown=[pscustomobject]@{project_id=$config2.project_id;request_id=$request.request_id}
        Assert-Rejected { Invoke-DotCollaboration Status $unknown } WORK_NOT_FOUND
        $local=$requestKey.PSObject.Copy();$local | Add-Member -NotePropertyName permission_mode -NotePropertyValue Advisory
        $prepared=Invoke-DotCollaboration PrepareLocal $local
        Assert-Check ($prepared.status.discussion_id -eq $submitted.discussion_id -and $prepared.status.state -eq 'ready') 'Local Codex prepares the matching discussion'
        [void](Invoke-Discussion RegisterGpt $submitted.discussion_id $projectRoot ([pscustomobject]@{text='A synthetic Codex contribution'}))
        Assert-Check (-not (Invoke-DotCollaboration Messages $requestKey).messages[0].response) 'Dot body withheld by default'
        $reg.share_messages=$true
        [void](Invoke-DotCollaboration RegisterLocal $reg $projectRoot)
        Assert-Check ((Invoke-DotCollaboration Messages $requestKey).messages[0].response -eq 'A synthetic Codex contribution') 'Local opt-in exposes safe synthetic original'
        [void](Invoke-Discussion Pause $submitted.discussion_id)
        Assert-Check ((Invoke-DotCollaboration Status $requestKey).state -eq 'paused') 'Reads actual discussion pause'
        [void](Invoke-Discussion Resume $submitted.discussion_id)
        [void](Invoke-Discussion PlanTurn $submitted.discussion_id $projectRoot ([pscustomobject]@{model='gemini'}))
        Assert-Check ((Invoke-DotCollaboration Approval $requestKey).approval_state -eq 'required') 'Reports a pending exact-plan approval'
        Assert-Check ((Invoke-DotCollaboration Cancel $requestKey).state -eq 'cancelled') 'Cancels an unlaunched pending discussion turn'
        $reg.share_results=$true
        [void](Invoke-DotCollaboration RegisterLocal $reg $projectRoot)
        $modeInput=[pscustomobject]@{project_id=$config.project_id;mode='Solo'}
        Assert-Check ((Invoke-DotCollaboration SetMode $modeInput).mode -eq 'Solo') 'Sets future default mode without executing anything'
        # A follow-up inherits its parent unless the caller explicitly picks a new mode.
        $follow=[pscustomobject]@{project_id=$config.project_id;request_id=[guid]::NewGuid().ToString();kind='development'
            topic='Synthetic task';goal='Report one improvement';follow_up_to=$request.request_id;mode='Solo'}
        $dev=Invoke-DotCollaboration Submit $follow
        $devKey=[pscustomobject]@{project_id=$follow.project_id;request_id=$follow.request_id}
        $devLocal=$devKey.PSObject.Copy();$devLocal | Add-Member -NotePropertyName permission_mode -NotePropertyValue Advisory
        Assert-Check ($dev.state -eq 'queued' -and (Invoke-DotCollaboration PrepareLocal $devLocal).status.state -eq 'codex_ready') 'Follow-up development delegates to local Codex in Solo'
        $done=$devKey.PSObject.Copy()
        $done | Add-Member -NotePropertyMembers @{status='partial';summary='Local Codex recorded a partial result'}
        [void](Invoke-DotCollaboration CompleteLocal $done)
        $result=Invoke-DotCollaboration Result $devKey
        Assert-Check ($result.state -eq 'partial' -and $result.result.report -eq $done.summary) 'Returns known partial result without claiming success'
        Assert-Check ((Invoke-DotCollaboration ProjectStatus ([pscustomobject]@{project_id=$config.project_id})).work.Count -eq 2) 'Project reports scoped local work'

        [void](Invoke-DotCollaboration SetMode ([pscustomobject]@{project_id=$config.project_id;mode='Duo'}))
        $script:OriginalInvoke=(Get-Command Invoke-Collaboration).ScriptBlock
        $script:SimulatedExecutions=0
        function script:Invoke-Collaboration {
            param($Action,$ProjectRoot,$RequestPath,$ApprovalPath,$JobId,$Cancellation,$ApprovalObject,$ExecutionEvidence)
            if ($Action -ne 'Execute') { return & $script:OriginalInvoke @PSBoundParameters }
            $fresh=& $script:OriginalInvoke Plan $ProjectRoot $RequestPath | ConvertFrom-Json
            Assert-Approval $ApprovalObject $fresh
            $script:SimulatedExecutions++
            [pscustomobject]@{state='failed';error=$null;attempts=1;results=@(
                [pscustomobject]@{model_family='gemini';model_status='failed';status='failed';model_error='QUOTA';model_terminal_state='verified'}
            )} | ConvertTo-Json -Depth 8
        }
        $remoteDev=$follow.PSObject.Copy(); $remoteDev.request_id=[guid]::NewGuid().ToString(); $remoteDev.mode='Duo'
        [void](Invoke-DotCollaboration Submit $remoteDev)
        $remoteKey=[pscustomobject]@{project_id=$remoteDev.project_id;request_id=$remoteDev.request_id}
        $remoteLocal=$remoteKey.PSObject.Copy();$remoteLocal | Add-Member -NotePropertyName permission_mode -NotePropertyValue Advisory
        $remotePlan=(Invoke-DotCollaboration PrepareLocal $remoteLocal).plan
        Assert-Check ($remotePlan.participants.Count -eq 1 -and $remotePlan.participants[0].model_family -eq 'gemini') 'Delegated Duo development plans Gemini only'
        $file=Join-Path $FixtureRoot 'approval.json'
        $approval=[pscustomobject]@{schema_version=1;approval_ref=[guid]::NewGuid().ToString();job_id=$remotePlan.job_id
            approved_input_scope=$remotePlan.approved_input_scope;call_budget=$remotePlan.call_budget;plan_sha256=('0'*64)}
        Save-LocalRecord $file $approval
        Assert-Rejected { Invoke-DotCollaboration ExecuteDevelopmentLocal $remoteKey $null $file } APPROVAL_REQUIRED
        $approval.plan_sha256=$remotePlan.plan_sha256
        Save-LocalRecord $file $approval
        $remoteResult=Invoke-DotCollaboration ExecuteDevelopmentLocal $remoteKey $null $file
        Assert-Check ($remoteResult.state -eq 'failed' -and $remoteResult.models[0].error -eq 'QUOTA' -and $script:SimulatedExecutions -eq 1) 'Approved execution propagates mock QUOTA without inventing completion'
        Assert-Rejected { Invoke-DotCollaboration ExecuteDevelopmentLocal $remoteKey $null $file } WORK_NOT_READY
        $config.enabled=$false
        Save-LocalRecord (Join-Path $projectRoot '.codex/multi-ai.json') $config
        Assert-Rejected { Invoke-DotCollaboration Status $requestKey } PROJECT_UNAVAILABLE
        Write-Host "PASSED $script:Count direct Dot assertions on PowerShell $($PSVersionTable.PSVersion)"
    } $fixture
} finally {
    $prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if ($fixture.StartsWith($prefix+'collab-dot-test-',[StringComparison]::OrdinalIgnoreCase)) { [IO.Directory]::Delete($fixture,$true) }
}
