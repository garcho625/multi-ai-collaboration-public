$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'skill/multi-ai-collab/scripts/Collaboration.psm1') -Force
$module=Get-Module Collaboration
$fixture=[IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('collab-discussion-test-'+[guid]::NewGuid().ToString('N'))))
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
        $project=Join-Path $FixtureRoot 'project'
        [void][IO.Directory]::CreateDirectory((Join-Path $project '.codex'))
        $policy=[pscustomobject]@{schema_version=1;project_id='discussion-fixture';enabled=$true;models=@('gemini','claude')
            max_calls=3;allow_parallel=$true;allow_retry=$true}
        Save-LocalRecord (Join-Path $project '.codex/multi-ai.json') $policy
        $script:RealInvoke=(Get-Command Invoke-Collaboration).ScriptBlock
        $script:Executions=0
        function script:Invoke-Collaboration {
            param($Action,$ProjectRoot,$RequestPath,$ApprovalPath,$JobId,$Cancellation,$ApprovalObject,$ExecutionEvidence)
            if ($Action -ne 'Execute') { return & $script:RealInvoke @PSBoundParameters }
            $script:Executions++
            $approved=& $script:RealInvoke Plan $ProjectRoot $RequestPath | ConvertFrom-Json
            Assert-Approval $ApprovalObject $approved
            $p=$approved.participants[0]
            [pscustomobject]@{state='completed';attempts=1;error=$null;results=@(
                [pscustomobject]@{response=('synthetic reply '+$script:Executions);reported_model=$p.requested_model;model_family=$p.model_family
                    call_id=$approved.job_id+'-1';model_terminal_state='verified';model_status='success';status='success';input_state='sent'}
            )} | ConvertTo-Json -Depth 8
        }
        $inputSpec=[pscustomobject]@{project_id=$policy.project_id;topic='Synthetic architecture';goal='Decide a small design.'
            mode='Duo';style='Debate';permission_mode='Advisory';max_rounds=2;call_budget=2}
        $id=[guid]::NewGuid().ToString()
        $state=Invoke-Discussion Create $id $project $inputSpec
        Assert-Check (($state.participants.model_family -join ',') -eq 'gpt,gemini' -and $state.style -eq 'Debate') 'Create explicit Duo with independent settings'
        Assert-Rejected { Invoke-Discussion Create $id $project $inputSpec } DUPLICATE_DISCUSSION
        $gemini=[pscustomobject]@{model='gemini'}
        Assert-Rejected { Invoke-Discussion PlanTurn $id $project $gemini } FIRST_OPINION_REQUIRED
        $state=Invoke-Discussion RegisterGpt $id $project ([pscustomobject]@{text='Codex first independent opinion'})
        $firstGpt=$state.messages[0].message_id
        Assert-Rejected { Invoke-Discussion PlanTurn $id $project ([pscustomobject]@{model='claude'}) } MODEL_NOT_ALLOWED
        $state=Invoke-Discussion PlanTurn $id $project $gemini
        $first=$state.pending.plan
        Assert-Check ($first.participants[0].prompt -notmatch 'Codex first independent opinion' -and
            $first.participants[0].prompt -match '"peer_messages":\[\]') 'First external turn receives no peer opinion'
        $approvalPath=Join-Path $FixtureRoot 'approval.json'
        $approval=[pscustomobject]@{schema_version=1;approval_ref=[guid]::NewGuid().ToString();job_id=$first.job_id
            approved_input_scope=$first.approved_input_scope;call_budget=$first.call_budget;plan_sha256=('0'*64)}
        Save-LocalRecord $approvalPath $approval
        Assert-Rejected { Invoke-Discussion ExecuteTurn $id $project $null $approvalPath } APPROVAL_REQUIRED
        Assert-Check ($script:Executions -eq 0) 'Wrong approval starts no worker'
        $approval.plan_sha256=$first.plan_sha256
        Save-LocalRecord $approvalPath $approval
        $state=Invoke-Discussion ExecuteTurn $id $project $null $approvalPath
        Assert-Check ($state.reserved_calls -eq 1 -and $state.messages[1].response -eq 'synthetic reply 1' -and
            $state.messages[1].source -eq 'antigravity_cli' -and $state.turns[0].approved_prompt -eq $first.participants[0].prompt) 'Records source, original response and exact approved prompt using mock worker'
        Assert-Rejected { Invoke-Discussion ExecuteTurn $id $project $null $approvalPath } DISCUSSION_NOT_READY
        [void](Invoke-Discussion Pause $id)
        Assert-Rejected { Invoke-Discussion PlanTurn $id $project $gemini } DISCUSSION_NOT_READY
        [void](Invoke-Discussion Resume $id)
        [void](Invoke-Discussion NextRound $id)
        $second=(Invoke-Discussion PlanTurn $id $project $gemini).pending
        Assert-Check ($second.plan.participants[0].prompt -match 'Codex first independent opinion' -and $second.references[0] -eq $firstGpt) 'Second round relays genuine stored counterpart text and ID'
        $approval.job_id=$second.plan.job_id; $approval.plan_sha256=$second.plan.plan_sha256
        $approval.approval_ref=[guid]::NewGuid().ToString()
        Save-LocalRecord $approvalPath $approval
        [void](Invoke-Discussion ExecuteTurn $id $project $null $approvalPath)
        Assert-Rejected { Invoke-Discussion PlanTurn $id $project $gemini } BUDGET_EXCEEDED
        $state=Invoke-Discussion Finish $id $project ([pscustomobject]@{summary='Local synthesis';agreed=@('One design');unresolved=@('Trade-off')})
        Assert-Check ($state.state -eq 'completed' -and (Invoke-Discussion Result $id).result.unresolved[0] -eq 'Trade-off' -and
            $state.events[-1].discussion_id -eq $id -and $script:Executions -eq 2) 'Local synthesis, event identity and completion'
        foreach ($style in @('Brainstorm','Consensus',"Devil's Advocate",'Red Team')) {
            $inputSpec.style=$style
            Assert-Check ((Invoke-Discussion Create ([guid]::NewGuid().ToString()) $project $inputSpec).style -ceq $style) ('Style '+$style)
        }
        $canary='syntheticQuotedSecret'+'12345'
        $secret='password="'+$canary+'"'
        $success=[pscustomobject]@{event='result';result=@{status='SUCCESS';num_turns=1;response=$secret}} | ConvertTo-Json -Depth 8 -Compress
        $quota='{"event":"result","result":{"status":"ERROR","error":"Quota exceeded","num_turns":1}}'
        foreach ($log in @($success,($success+[Environment]::NewLine+$quota))) {
            $raw=@{stdout=$log;stderr='';exit_code=0;timed_out=$false}
            $evidence=ConvertFrom-AgyResult $raw Developer -TerminalEvidenceOnly
            Assert-Check ((($evidence | ConvertTo-Json -Depth 10 -Compress).IndexOf($canary) -lt 0) -and
                $evidence.terminal_events[0].sha256 -and -not $evidence.response) 'Decoded secret omitted from terminal evidence and source'
        }
        Initialize-WorkerEvents
        $testPath=$FixtureRoot
        $handle=$null
        $bus=[CodexMultiAI.WorkerEventBus]::new()
        $signal=[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset)
        $watch=$bus.WatchCancellation($signal)
        try {
            $exe=Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Desktop') {'powershell.exe'}else{'pwsh.exe'})
            $worker=Join-Path (Split-Path -Parent (Get-Module Collaboration).ModuleBase) '../../tests/Mock-Agy.ps1'
            $worker=[IO.Path]::GetFullPath($worker)
            $handle=Start-ManagedCall $exe @('-NoProfile','-File',$worker,'-Case','sleep') $testPath '' 10 -EventBus $bus -CallId 'cancel'
            [void]$signal.Set()
            Assert-Check ($handle.process.WaitForExit(6000) -and $bus.StopCode -eq 'USER_CANCELLED' -and
                $handle.observer.RequestStop().GetAwaiter().GetResult()) 'User control event stops real Windows Job and confirms exit'
        } finally {
            [void]$watch.Unregister($null)
            if ($handle) { $bus.Forget('cancel'); Stop-ManagedCall $handle }
            $signal.Dispose(); $bus.Dispose()
        }

        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
public sealed class CollabTestHeldOutput : Stream
{
    public readonly TaskCompletionSource<int> Eof = new TaskCompletionSource<int>();
    public readonly TaskCompletionSource<bool> ReadLine = new TaskCompletionSource<bool>();
    private readonly byte[] bytes = Encoding.UTF8.GetBytes("{\"event\":\"result\",\"result\":{\"status\":\"SUCCESS\",\"response\":\"synthetic result\",\"num_turns\":1}}\n{\"unfinished\":");
    private int index;
    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken token)
    {
        int length = Math.Min(count, bytes.Length - index);
        if (length == 0) { ReadLine.TrySetResult(true); return Eof.Task; }
        Array.Copy(bytes, index, buffer, offset, length);
        index += length;
        return Task.FromResult(length);
    }
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override int Read(byte[] b, int a, int c) { throw new NotSupportedException(); }
    public override void Flush() { throw new NotSupportedException(); }
    public override long Seek(long a, SeekOrigin b) { throw new NotSupportedException(); }
    public override void SetLength(long a) { throw new NotSupportedException(); }
    public override void Write(byte[] b, int a, int c) { throw new NotSupportedException(); }
}
'@
        $enc=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('$null=[Console]::ReadLine()'))
        $start=[Diagnostics.ProcessStartInfo]::new($exe,('-NoProfile -NonInteractive -EncodedCommand '+$enc))
        $start.UseShellExecute=$false; $start.CreateNoWindow=$true
        $start.RedirectStandardInput=$true; $start.RedirectStandardOutput=$true; $start.RedirectStandardError=$true
        $child=[Diagnostics.Process]::Start($start)
        $testBus=[CodexMultiAI.WorkerEventBus]::new()
        $testJob=[CodexMultiAI.ProcessJob]::new($child,15)
        $heldOutput=[CollabTestHeldOutput]::new()
        $originalOutput=$child.StandardOutput
        $replacement=[IO.StreamReader]::new($heldOutput)
        try {
            $field=[Diagnostics.Process].GetFields([Reflection.BindingFlags]'Instance,NonPublic') |
                Where-Object { $_.Name -in @('_standardOutput','standardOutput') } | Select-Object -First 1
            if (-not $field) { throw 'Could not attach the test stream to child stdout.' }
            $field.SetValue($child,$replacement)
            $obs=[CodexMultiAI.WorkerObservation]::new($child,$testJob,$testBus,'held-output',$null,1048576,'Developer')
            $obs.Start(15)
            if (-not $heldOutput.ReadLine.Task.Wait(5000)) { throw 'The test reader did not deliver the full terminal event.' }
            $child.StandardInput.Close()
            if (-not $obs.Completion.Wait(8000)) { throw 'The test observer did not finish its time-bounded collection.' }
            Assert-Check ($obs.Error -eq 'OUTPUT_COLLECTION_FAILED' -and $obs.Stdout -match 'synthetic result' -and
                $obs.Stdout -notmatch 'unfinished' -and -not $heldOutput.Eof.Task.IsCompleted) 'Observer preserves a full terminal line while EOF remains stalled'
            $raw=@{stdout=$obs.Stdout;stderr=$obs.Stderr;exit_code=$obs.ExitCode;timed_out=$false;observation_error=$obs.Error}
            $evidence=ConvertFrom-AgyResult $raw Developer -TerminalEvidenceOnly
            $operational=ConvertFrom-AgyResult $raw Developer
            Assert-Check ($evidence.response -eq 'synthetic result' -and $operational.error -eq 'OUTPUT_COLLECTION_FAILED' -and
                $operational.status -eq 'failed') 'Preserved terminal text remains separate from collection failure'
        } finally {
            [void]$heldOutput.Eof.TrySetResult(0)
            $testJob.Dispose()
            [void]$child.WaitForExit(3000)
            $originalOutput.Dispose(); $replacement.Dispose(); $child.Dispose(); $testBus.Dispose()
        }
        Write-Host "PASSED $script:Count direct discussion assertions on PowerShell $($PSVersionTable.PSVersion)"
    } $fixture
} finally {
    $tempPrefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
    if ($fixture.StartsWith($tempPrefix+'collab-discussion-test-',[StringComparison]::OrdinalIgnoreCase)) {
        [IO.Directory]::Delete($fixture,$true)
    }
}
