Initialize-WorkerEvents
$eventPlan = [pscustomobject]@{
    job_id=[guid]::NewGuid().ToString(); project_id='synthetic'; mode='Team'; permission_mode='Developer'
    execution='parallel'; timeout_seconds=20; retry=$false; call_budget=2
    participants=@([pscustomobject]@{model_family='gemini'},[pscustomobject]@{model_family='claude'})
}
$slowMarker = Join-Path $temp 'event-slow-input'
$blockedMarker = Join-Path $temp 'event-unsafe-input'
$check = @{slug='gemini-4-neon-xhigh';name='Gemini 4 Neon (XHigh)';permission_mode='Developer'}
$bus = [CodexMultiAI.WorkerEventBus]::new()
$observedHandles = @{}
$blockedCoordinator = @{peer_exited=$false}
try {
    $parallelRun = Invoke-CallPlan $eventPlan {
        param($p,$seconds,$id)
        $case = if ($p.model_family -eq 'gemini') {
            @('-Case','event-slow','-Marker',$slowMarker)
        } else {
            @('-Case','event-unsafe','-Marker',$blockedMarker,'-WaitFor',$slowMarker)
        }
        $argsForWorker = @('-NoProfile','-NonInteractive','-File',$Fixture) + $case
        $call = Start-ManagedCall $hostExecutable $argsForWorker $temp 'input-synthetic' $seconds -SessionCheck $check -EventBus $bus -CallId $id
        $call | Add-Member -NotePropertyName event_test_id -NotePropertyValue $id
        $observedHandles[$p.model_family] = $call
        if ($p.model_family -eq 'claude') {
            # Hold the PowerShell coordinator here to model a slow synchronous Git or audit callback.
            $blockedCoordinator.peer_exited = $observedHandles['gemini'].process.WaitForExit(8000)
        }
        $call
    } { param($h) Read-ManagedCall $h } {
        param($h)
        $bus.Forget($h.event_test_id)
        Stop-ManagedCall $h
    } 'mock-process' {
        [pscustomobject]@{inspection_complete=$true;scope_passed=$true;secrets_passed=$true;apply_eligible=$true}
    } $null { param($h) $h.observer.RequestStop().GetAwaiter().GetResult() } $bus
    Assert-True ($parallelRun.results[0].model_family -eq 'claude' -and $parallelRun.error -eq 'ISOLATION_SIGNAL') 'Later local worker exposes isolation failure before slow first worker'
    Assert-True $blockedCoordinator.peer_exited 'Native abort stops peers even while the PowerShell coordinator is blocked'
    Assert-True ($parallelRun.results[1].status -eq 'cancelled' -and $parallelRun.results[1].stop_confirmed) 'Slow local worker is stopped and verified independently'
    Assert-True ((Test-Path -LiteralPath $slowMarker) -and -not (Test-Path -LiteralPath $blockedMarker)) 'Rejected worker never receives its prompt'
    Assert-True (@($parallelRun.events | Where-Object event_type -eq 'worker_started').Count -eq 2 -and
        @($parallelRun.events | Where-Object event_type -eq 'worker_input_sent').Count -eq 1) 'Audit distinguishes reservation, worker start and prompt write'
    Assert-True (@($parallelRun.events | Where-Object event_type -eq 'shared_failure_observed').Count -eq 1 -and
        -not ($parallelRun.results | Where-Object apply_eligible)) 'Common failure is visible and clears all candidates'
    Assert-Throws { Start-ManagedCall $hostExecutable @() $temp 'blocked' 1 -EventBus $bus -CallId 'late' } 'JOB_ABORTED'
} finally { $bus.Dispose() }

$bus = [CodexMultiAI.WorkerEventBus]::new()
try {
    $eventRun = Invoke-CallPlan $eventPlan {
        param($p,$seconds,$id)
        $bus.Post([CodexMultiAI.WorkerEvent]::new($id,'worker_ready',$null),$false)
        if ($p.model_family -eq 'gemini') { $bus.Post([CodexMultiAI.WorkerEvent]::new($id,'worker_ready',$null),$false) }
        $p.model_family
    } {
        param($family)
        if ($family -eq 'claude') { $isolation } else { $good }
    } {} 'mock-event' {
        [pscustomobject]@{inspection_complete=$true;scope_passed=$true;secrets_passed=$true;apply_eligible=$true}
    } $null $null $bus
    Assert-True ($eventRun.results.Count -eq 2 -and $eventRun.results[0].status -eq 'success') 'Duplicate completion consumes a worker only once'
    Assert-True ($eventRun.state -eq 'failed' -and -not $eventRun.results[0].apply_eligible -and
        @($eventRun.events | Where-Object event_type -eq 'candidate_revoked').Count -eq 1) 'Later common failure revokes an already completed candidate'
    Assert-True (-not ($eventRun.events | Where-Object { $_.event_type -eq 'call_finished' -and $_.payload.apply_eligible })) 'Intermediate audit never publishes an eligible candidate'
} finally { $bus.Dispose() }

$bus = [CodexMultiAI.WorkerEventBus]::new()
try {
    Assert-Throws {
        Invoke-CallPlan $eventPlan { throw 'start must not run without a durable reservation' } {} {} 'mock-event' $null {
            param($event)
            if ($event.event_type -eq 'call_attempted') { throw 'synthetic disk failure' }
        } $null $bus
    } 'EVENT_STORE_FAILED'
    Assert-True ($bus.StopCode -eq 'EVENT_STORE_FAILED') 'Audit exception closes dispatch before launch'
} finally { $bus.Dispose() }

$journalTest = Join-Path $temp 'event-recovery.ndjson'
$id = $eventPlan.job_id
$firstEvent = New-RunEvent 1 $eventPlan 'call_attempted' "$id-1" @{} 'test'
$sentEvent = New-RunEvent 2 $eventPlan 'worker_input_sent' "$id-1" @{} 'test'
Write-RunJournalEvent $journalTest $sentEvent
Write-RunJournalEvent $journalTest $firstEvent
Write-RunJournalEvent $journalTest $sentEvent
$replay = Get-RunJournalState $journalTest $id
Assert-True ($replay.replay_only -and $replay.state -eq 'unknown' -and $replay.last_seq -eq 2 -and $replay.calls["$id-1"] -eq 'input_sent') 'Replay deduplicates and orders events without dispatch'
$next = New-RunEvent 3 $eventPlan 'call_attempted' "$id-2" @{} 'test'
Write-RunJournalEvent $journalTest $next
Assert-True ((Get-RunJournalState $journalTest $id).calls["$id-2"] -eq 'input_unconfirmed') 'Interrupted handoff stays unconfirmed in recovery'
$next.event_type = 'worker_input_sent'
Write-RunJournalEvent $journalTest $next
Assert-True ((Get-RunJournalState $journalTest $id).state -eq 'journal_incomplete') 'Conflicting reuse of an event identity is detected'

$bus = [CodexMultiAI.WorkerEventBus]::new()
try {
    $argsForWorker = @('-NoProfile','-NonInteractive','-File',$Fixture,'-Case','invalid-encoding')
    $outputCall = Start-ManagedCall $hostExecutable $argsForWorker $temp '' 10 -EventBus $bus -CallId 'broken-output'
    try {
        $rawOutput = Read-ManagedCall $outputCall
        Assert-True ($rawOutput.observation_error -eq 'OUTPUT_COLLECTION_FAILED' -and $rawOutput.exit_code -eq 0) 'Successful process exit with invalid output is held'
        $telemetry = @()
        while ($notice = $bus.TryTake()) { $telemetry += $notice.Type }
        Assert-True ('worker_exited' -in $telemetry -and 'worker_output_failed' -in $telemetry -and 'worker_ready' -in $telemetry) 'Process exit and bounded output collection produce separate observations'
    } finally { $bus.Forget('broken-output'); Stop-ManagedCall $outputCall }

    $argsForWorker = @('-NoProfile','-NonInteractive','-File',$Fixture,'-Case','sleep')
    $timedWorker = Start-ManagedCall $hostExecutable $argsForWorker $temp '' 1 -EventBus $bus -CallId 'deadline'
    try {
        $timeoutOutput = Read-ManagedCall $timedWorker
        $null = $timedWorker.observer.RequestStop().GetAwaiter().GetResult()
        Assert-True ($timeoutOutput.timed_out -and $timedWorker.process.HasExited) 'Late cancellation cannot turn timeout into success'
    } finally { $bus.Forget('deadline'); Stop-ManagedCall $timedWorker }
} finally { $bus.Dispose() }

$approvalRoot = Join-Path $temp 'event-approval'
[void][IO.Directory]::CreateDirectory($approvalRoot)
$singleApproval = [pscustomobject]@{job_id=$eventPlan.job_id;plan_sha256=('a' * 64);approval_ref=[guid]::NewGuid().ToString()}
Use-Approval $approvalRoot $singleApproval
Assert-Throws { Use-Approval $approvalRoot $singleApproval } 'APPROVAL_ALREADY_USED'
$changedApproval = $singleApproval.PSObject.Copy()
$changedApproval.plan_sha256 = 'b' * 64
Assert-Throws { Use-Approval $approvalRoot $changedApproval } 'APPROVAL_ALREADY_USED'
