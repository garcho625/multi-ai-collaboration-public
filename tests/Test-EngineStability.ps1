$bytes = [Text.Encoding]::UTF8.GetBytes('synthetic')
foreach ($abortFirst in @($true,$false)) {
    $bus = [CodexMultiAI.WorkerEventBus]::new()
    $stop = [Threading.EventWaitHandle]::OpenExisting($bus.StopName)
    $gate = [Threading.Mutex]::OpenExisting($bus.PromptGateName)
    $pipe = [IO.MemoryStream]::new()
    try {
        if ($abortFirst) {
            $bus.Abort($null,'ISOLATION_SIGNAL')
            $wrote = Write-ManagedPrompt $pipe $bytes $stop $gate { throw 'No input may start' }
            Assert-True (-not $wrote -and $pipe.Length -eq 0) 'Stop committed before transport start permits zero bytes'
        } else {
            $firstByte = @{length=0}
            $interrupted = $false
            try {
                [void](Write-ManagedPrompt $pipe $bytes $stop $gate {
                    $firstByte.length = $pipe.Length
                    $bus.Abort($null,'ISOLATION_SIGNAL')
                })
            } catch [IO.IOException] { $interrupted = $true }
            Assert-True ($interrupted -and $firstByte.length -eq 1 -and $pipe.Length -eq 1) 'Start is a flushed byte; later stop leaves partial transfer unconfirmed'
        }
    } finally { $pipe.Dispose(); $gate.Dispose(); $stop.Dispose(); $bus.Dispose() }
}

$bus = [CodexMultiAI.WorkerEventBus]::new()
$blocked = $null
$peer = $null
try {
    $blockedArgs = @('-NoProfile','-NonInteractive','-File',$Fixture,'-Case','event-no-read')
    $peerArgs = @('-NoProfile','-NonInteractive','-File',$Fixture,'-Case','sleep')
    $peer = Start-ManagedCall $hostExecutable $peerArgs $temp '' 18 -EventBus $bus -CallId 'active-peer'
    $blocked = Start-ManagedCall $hostExecutable $blockedArgs $temp ('x' * 262144) 18 -EventBus $bus -CallId 'blocked-input' -SessionCheck $check
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($blocked.observer.InputState -ne 'started' -and $watch.Elapsed.TotalSeconds -lt 8) {
        Start-Sleep -Milliseconds 15
    }
    Assert-True ($blocked.observer.InputState -eq 'started' -and -not $blocked.process.HasExited) 'Real child leaves a started input pipe blocked without confirming full write'
    $bus.Abort($null,'ISOLATION_SIGNAL')
    Assert-True ($peer.process.WaitForExit(4000) -and $blocked.process.WaitForExit(4000)) 'Blocked remainder does not hold the gate or delay independent Job stops'
    Assert-True ($blocked.observer.InputState -ne 'sent') 'Killed pipe never reports a confirmed full write'
} finally {
    if ($blocked) { $bus.Forget('blocked-input'); Stop-ManagedCall $blocked }
    if ($peer) { $bus.Forget('active-peer'); Stop-ManagedCall $peer }
    $bus.Dispose()
}

$ownerJournal = Join-Path $temp 'owner.ndjson'
$ownerPlan = [pscustomobject]@{job_id=[guid]::NewGuid().ToString()}
$ownerProcess = [Diagnostics.Process]::GetCurrentProcess()
$lease = [CodexMultiAI.WorkerEventBus]::new()
try {
    $owner = @{pid=$PID;started_filetime=$ownerProcess.StartTime.ToUniversalTime().ToFileTimeUtc().ToString();lease=$lease.StopName}
    Write-RunJournalEvent $ownerJournal (New-RunEvent 1 $ownerPlan 'job_started' $null @{owner=$owner} 'test')
    $status = Get-RunJournalState $ownerJournal $ownerPlan.job_id
    Assert-True ($status.state -eq 'running' -and $status.live_status.verified -and $status.replay_only) 'Live owner requires matching Process creation and session lease'
    $wrong = $owner.Clone(); $wrong.started_filetime = '1'
    Assert-True ((Get-RunOwnerStatus $wrong).basis -eq 'process_identity_changed') 'Reused PID with different creation time is interrupted'
    $lease.Abort($null,'ISOLATION_SIGNAL')
    Assert-True ((Get-RunJournalState $ownerJournal $ownerPlan.job_id).state -eq 'cancel_requested') 'Signaled live lease reports cancellation requested'
} finally { $lease.Dispose(); $ownerProcess.Dispose() }
Assert-True ((Get-RunJournalState $ownerJournal $ownerPlan.job_id).state -eq 'unknown') 'Live PID without recorded session lease is unverifiable'
Write-RunJournalEvent $ownerJournal (New-RunEvent 2 $ownerPlan 'call_stop' 'pending' @{status='stop_unconfirmed'} 'test')
Assert-True ((Get-RunJournalState $ownerJournal $ownerPlan.job_id).state -eq 'stop_unconfirmed') 'Replay keeps stop unconfirmed'
Write-RunJournalEvent $ownerJournal (New-RunEvent 3 $ownerPlan 'job_finalized' $null @{state='failed';stop_unconfirmed=$true} 'test')
$status = Get-RunJournalState $ownerJournal $ownerPlan.job_id
Assert-True ($status.state -eq 'failed' -and $status.stop_unconfirmed -and $status.live_status.basis -eq 'job_finalized') 'Authoritative terminal job state preserves separate stop confirmation'

function New-FinalGateFixture($order) {
    [pscustomobject]@{error=$null; state='completed';source='test';events=@();results=@(
        foreach ($name in $order) {
            [pscustomobject]@{call_id=$name;model_family=$name;status='success';model_status='success';error=$null;response='synthetic';worktree_path=$name;scope_gate=$null;apply_eligible=$true}
        }
    )}
}
foreach ($order in @(@('gemini','claude'),@('claude','gemini'))) {
    $r = New-FinalGateFixture $order
    $final = Complete-RunCandidates $r $eventPlan {
        param($entry)
        $clean = $entry.model_family -eq 'gemini'
        [pscustomobject]@{inspection_complete=$true;scope_passed=$true;secrets_passed=$clean;apply_eligible=$clean}
    } $null
    $normal = $r.results | Where-Object model_family -eq 'gemini'
    Assert-True ($r.error -eq 'SECRET_DETECTED' -and -not $final.payload.eligible_call_ids.Count -and -not $normal.apply_eligible -and
        $normal.response -eq 'synthetic' -and $normal.model_status -eq 'success' -and $r.final_inspection_errors.Count -eq 1) 'Final secret revokes peer in either inspection order and preserves normal model result'
}
$r = New-FinalGateFixture @('gemini','claude')
$r.error = 'ISOLATION_SIGNAL'
$final = Complete-RunCandidates $r $eventPlan {
    param($entry)
    if ($entry.model_family -eq 'claude') { throw 'mock failed Git'; }
    [pscustomobject]@{inspection_complete=$true;scope_passed=$true;secrets_passed=$false;apply_eligible=$false}
} $null
Assert-True ($r.error -eq 'ISOLATION_SIGNAL' -and $final.payload.final_inspection_errors.Count -eq 2 -and
    -not $final.payload.eligible_call_ids.Count) 'Simultaneous final faults retain initial error and withhold all candidates'
$r = New-FinalGateFixture @('gemini','claude')
$final = Complete-RunCandidates $r $eventPlan {
    param($entry)
    $goodScope = $entry.model_family -eq 'gemini'
    [pscustomobject]@{inspection_complete=$true;scope_passed=$goodScope;secrets_passed=$true;apply_eligible=$goodScope}
} $null
Assert-True (-not $r.error -and ($final.payload.eligible_call_ids -join ',') -eq 'gemini' -and
    (@($r.results | Where-Object apply_eligible).call_id -join ',') -eq 'gemini') 'Individual scope rejection retains peer and matches finalized JSON candidate set'

foreach ($peerCase in @('normal','quota','collection_error','terminal_with_collection_error')) {
    $bus = [CodexMultiAI.WorkerEventBus]::new()
    try {
        $r = Invoke-CallPlan $eventPlan {
            param($p,$seconds,$id)
            $bus.Post([CodexMultiAI.WorkerEvent]::new($id,'worker_ready',$null),$false)
            if ($p.model_family -eq 'claude') { $bus.Abort($id,'ISOLATION_SIGNAL') }
            $p.model_family
        } {
            param($family)
            if ($family -eq 'claude') { $isolation }
            elseif ($peerCase -eq 'quota') { @{timed_out=$false;elapsed_ms=2;exit_code=1;stdout='';stderr='quota exceeded'} }
            elseif ($peerCase -eq 'collection_error') {
                [pscustomobject]@{timed_out=$false;elapsed_ms=2;exit_code=0;stdout='';stderr='';observation_error='OUTPUT_COLLECTION_FAILED'}
            } elseif ($peerCase -eq 'terminal_with_collection_error') {
                [pscustomobject]@{timed_out=$false;elapsed_ms=2;exit_code=0;stdout=$good.stdout;stderr='';observation_error='OUTPUT_COLLECTION_FAILED'}
            } else { $good }
        } {} 'mock-event' $null $null $null $bus
        $peerResult=$r.results | Where-Object model_family -eq 'gemini'
        $kept = switch ($peerCase) {
            normal { $peerResult.model_status -eq 'success' -and [bool]$peerResult.response }
            quota { $peerResult.model_error -eq 'QUOTA' }
            collection_error { $peerResult.model_status -eq 'unconfirmed' -and $peerResult.collection_error -eq 'OUTPUT_COLLECTION_FAILED' }
            terminal_with_collection_error { $peerResult.model_status -eq 'success' -and $peerResult.response -eq 'mock' -and $peerResult.collection_error -eq 'OUTPUT_COLLECTION_FAILED' }
        }
        Assert-True ($kept -and $peerResult.job_block_reason -eq 'ISOLATION_SIGNAL' -and -not $peerResult.apply_eligible) "Simultaneously ready peer retains $peerCase evidence separate from job-wide block"
    } finally { $bus.Dispose() }
}

$lease = [CodexMultiAI.WorkerEventBus]::new()
$finishedOwner = $null
try {
    $start = [Diagnostics.ProcessStartInfo]::new($hostExecutable,'-NoProfile -NonInteractive -Command "exit 0"')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $finishedOwner = [Diagnostics.Process]::Start($start)
    $record = @{pid=$finishedOwner.Id;started_filetime=$finishedOwner.StartTime.ToUniversalTime().ToFileTimeUtc().ToString();lease=$lease.StopName}
    $null = $finishedOwner.WaitForExit(5000)
    Assert-True ((Get-RunOwnerStatus $record).state -eq 'interrupted') 'Real exited owner without final event is interrupted even while lease remains open'
} finally { if ($finishedOwner) { $finishedOwner.Dispose() }; $lease.Dispose() }

$retryPlan = $eventPlan.PSObject.Copy()
$retryPlan.participants = @($eventPlan.participants[0])
$retryPlan.execution='serial'; $retryPlan.retry=$true; $retryPlan.call_budget=2
foreach ($inputEvidence in @('started','unconfirmed','not_started')) {
    $launches = @{count=0}
    $r = Invoke-CallPlan $retryPlan {
        $launches.count++
        [pscustomobject]@{observer=[pscustomobject]@{InputState=$inputEvidence;StopRequested=$false}}
    } { $bad } {} 'mock-event'
    $expectedAttempts = if ($inputEvidence -eq 'not_started') { 2 } else { 1 }
    Assert-True ($launches.count -eq $expectedAttempts -and $r.attempts -eq $expectedAttempts) "Retry obeys verified transport evidence: $inputEvidence"
}
