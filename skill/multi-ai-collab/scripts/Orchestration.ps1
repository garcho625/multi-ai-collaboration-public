function Publish-RunEvent {
    param($Events, $Plan, $Type, $CallId, $Payload, $Source, $OnEvent, $EventBus)
    $event = New-RunEvent ($Events.Count + 1) $Plan $Type $CallId $Payload $Source
    $Events.Add($event)
    if ($OnEvent) {
        try { & $OnEvent $event }
        catch {
            if ($EventBus) { $EventBus.Abort($null,'EVENT_STORE_FAILED') }
            throw 'EVENT_STORE_FAILED: The job audit could not be persisted.'
        }
    }
}

function Select-ReadyWorker {
    param($Pending, $EventBus, $Ready, $Events, $Plan, $Source, $OnEvent)
    $selected = $null
    while (-not $selected) {
        $notice = $EventBus.TryTake()
        if (-not $notice) {
            $cause = $EventBus.FailureCallId
            $waitForCause = $cause -and @($Pending | Where-Object id -CEQ $cause).Count
            if ($waitForCause -and $Ready.Contains($cause)) {
                for ($remaining = $Ready.Count; $remaining -gt 0; $remaining--) {
                    $candidateId = $Ready.Dequeue()
                    if ($candidateId -ceq $cause) { $selected = $candidateId }
                    else { $Ready.Enqueue($candidateId) }
                }
                break
            }
            if (-not $waitForCause -and $Ready.Count) { $selected = $Ready.Dequeue(); break }
            $notice = $EventBus.Take()
        }
        switch ($notice.Type) {
            'worker_ready' { $Ready.Enqueue($notice.CallId) }
            'shared_failure' {
                # The bus has already latched the stop and sent termination requests.
                Publish-RunEvent $Events $Plan 'shared_failure_observed' $notice.CallId @{error=$notice.Code} $Source $OnEvent $EventBus
            }
            default {
                Publish-RunEvent $Events $Plan $notice.Type $notice.CallId @{error=$notice.Code} $Source $OnEvent $EventBus
            }
        }
    }
    $item = $null
    # Preserve the queue for stop bookkeeping, but consume the worker that actually finished.
    for ($left = $Pending.Count; $left -gt 0; $left--) {
        $candidate = $Pending.Dequeue()
        if ($candidate.id -ceq $selected) { $item = $candidate }
        else { $Pending.Enqueue($candidate) }
    }
    if (-not $item) {
        # Late delivery for a worker whose launch failed or was already accounted for.
        return $null
    }
    $item
}

function Write-RunJournalEvent {
    param([string] $Path, $Event)
    $record = ($Event | ConvertTo-Json -Depth 12 -Compress) + [Environment]::NewLine
    $bytes = $script:Utf8.GetBytes($record)
    $stream = [IO.File]::Open($Path,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::Read)
    try { $stream.Write($bytes,0,$bytes.Length); $stream.Flush($true) }
    finally { $stream.Dispose() }
}

function Get-RunOwnerStatus {
    param($Owner)
    $check = [ordered]@{state='unknown';basis='no_owner_record';verified=$false;checked_at_utc=[DateTime]::UtcNow.ToString('o')}
    if (-not $Owner -or $Owner.lease -cnotmatch '^Local\\CodexMultiAI-[a-f0-9]{32}$' -or
        [string]$Owner.pid -notmatch '^[1-9][0-9]{0,9}$' -or [string]$Owner.started_filetime -notmatch '^[0-9]+$') {
        return [pscustomobject]$check
    }
    $process = $null
    $lease = $null
    try {
        $process = [Diagnostics.Process]::GetProcessById([int]$Owner.pid)
        if ($process.StartTime.ToUniversalTime().ToFileTimeUtc().ToString() -cne [string]$Owner.started_filetime) {
            $check.state='interrupted'; $check.basis='process_identity_changed'; $check.verified=$true
        } else {
            $lease = [Threading.EventWaitHandle]::OpenExisting([string]$Owner.lease)
            if ($process.HasExited) {
                $check.state='interrupted'; $check.basis='verified_owner_exited'; $check.verified=$true
            } else {
                $check.state = if ($lease.WaitOne(0)) { 'cancel_requested' } else { 'running' }
                $check.basis='process_start_and_session_lease'; $check.verified=$true
            }
        }
    } catch [ArgumentException] {
        $check.state='interrupted'; $check.basis='recorded_pid_missing'; $check.verified=$true
    } catch [Threading.WaitHandleCannotBeOpenedException] { $check.basis='session_lease_unavailable' }
    catch { $check.basis='process_or_session_unverifiable' }
    finally {
        if ($lease) { $lease.Dispose() }
        if ($process) { $process.Dispose() }
    }
    [pscustomobject]$check
}

function Get-RunJournalState {
    param([string] $Path, [string] $JobId)
    $lines = [Collections.Generic.List[string]]::new()
    $readFailed = $false
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        try {
            $stream = [IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
            try {
                $reader = [IO.StreamReader]::new($stream,$script:Utf8)
                try {
                    while ($null -ne ($line = $reader.ReadLine())) { $lines.Add($line) }
                } finally { $reader.Dispose() }
            } finally { $stream.Dispose() }
        } catch { $readFailed = $true }
    }
    $records = @{}
    $eventIds = @{}
    $incomplete = $readFailed
    foreach ($line in $lines) {
        if (-not $line.Trim()) { continue }
        try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        catch { $incomplete = $true; continue }
        if ($event.job_id -cne $JobId -or $event.seq -lt 1) { $incomplete = $true; continue }
        $id = if ($event.event_id) { [string]$event.event_id } else { "$JobId/$($event.seq)" }
        if ($eventIds.ContainsKey($id) -or $records.ContainsKey([int]$event.seq)) {
            if (-not $eventIds.ContainsKey($id) -or $eventIds[$id] -cne $line) { $incomplete = $true }
            continue
        }
        $eventIds[$id] = $line
        $records[[int]$event.seq] = $event
    }
    $calls = [ordered]@{}
    $state = 'unknown'
    $journalState = 'created'
    $owner = $null
    $final = $false
    $unconfirmed = $false
    $eligible = @()
    $seq = 0
    foreach ($key in ($records.Keys | Sort-Object)) {
        $event = $records[$key]
        if ($key -ne ($seq + 1)) { $incomplete = $true }
        $seq = $key
        switch ($event.event_type) {
            'job_created' { $journalState = 'created' }
            'approval_required' { $journalState = 'awaiting_approval' }
            'job_approved' { $journalState = 'created' }
            'job_started' { $journalState = 'running'; $owner = $event.payload.owner }
            'shared_failure_observed' { $journalState = 'cancel_requested' }
            'job_cancel_requested' { $journalState = 'cancel_requested' }
            'call_attempted' { $calls[$event.call_id] = 'input_unconfirmed' }
            'worker_started' { $calls[$event.call_id] = 'input_unconfirmed' }
            'worker_input_started' { $calls[$event.call_id] = 'input_started' }
            'worker_input_unconfirmed' { $calls[$event.call_id] = 'input_unconfirmed' }
            'worker_input_not_started' { $calls[$event.call_id] = 'input_not_started' }
            'worker_input_sent' { $calls[$event.call_id] = 'input_sent' }
            'call_finished' { $calls[$event.call_id] = $event.payload.status }
            'call_stop' {
                $calls[$event.call_id] = $event.payload.status
                if ($event.payload.status -eq 'stop_unconfirmed') { $unconfirmed = $true }
            }
            'scope_rechecked' { $calls[$event.call_id] = $event.payload.status }
            'job_finalized' {
                $state = $event.payload.state
                $journalState = $state
                $final = $true
                $unconfirmed = $unconfirmed -or [bool]$event.payload.stop_unconfirmed
                $eligible = @($event.payload.eligible_call_ids | Where-Object { $_ })
            }
        }
    }
    if ($final) {
        $live = [pscustomobject]@{state='finalized';basis='job_finalized';verified=$true;checked_at_utc=[DateTime]::UtcNow.ToString('o')}
    } else {
        $live = Get-RunOwnerStatus $owner
        $state = $live.state
        if ($state -eq 'running' -and $journalState -eq 'cancel_requested') { $state = 'cancel_requested' }
        if ($state -eq 'unknown' -and -not $owner -and $journalState -in @('created','awaiting_approval') -and -not $calls.Count) {
            $state = $journalState
        }
        if ($unconfirmed -and $state -ne 'running') { $state = 'stop_unconfirmed' }
    }
    if ($incomplete) { $state = 'journal_incomplete'; $eligible = @() }
    [pscustomobject]@{
        schema_version=1;job_id=$JobId;state=$state;journal_state=$journalState;last_seq=$seq;calls=$calls
        eligible_call_ids=$eligible;stop_unconfirmed=$unconfirmed;replay_only=$true;live_status=$live
    }
}

function Get-ScopeGateDecision {
    param($Gate)
    $common = [Collections.Generic.List[string]]::new()
    $status = $null
    $errorCode = $null
    if ($null -eq $Gate -or $Gate.inspection_complete -isnot [bool] -or -not $Gate.inspection_complete -or
        $Gate.scope_passed -isnot [bool] -or $Gate.secrets_passed -isnot [bool] -or $Gate.apply_eligible -isnot [bool]) {
        $status = 'inspection_failed'
        $errorCode = 'GIT_INSPECTION_FAILED'
        $common.Add($errorCode)
    }
    if ($Gate.system_config_changed -eq $true) { $common.Add('SYSTEM_CONFIG_CHANGED') }
    if (@($Gate.external_repo_changes | Where-Object { $_ }).Count) { $common.Add('ORIGINAL_REPO_CHANGED') }
    # WORKER_HEAD_CHANGED concerns only that checkout. Other emitted Git codes concern
    # the original checkout or shared Git state. Unknown codes fail closed.
    if (@($Gate.git_metadata_violations | Where-Object { $_ -and $_ -cne 'WORKER_HEAD_CHANGED' }).Count) {
        $common.Add('SHARED_GIT_METADATA_CHANGED')
    }
    if ($Gate.secrets_passed -eq $false -or @($Gate.secret_violations | Where-Object { $_ }).Count) {
        $common.Add('SECRET_DETECTED')
        if (-not $errorCode) { $status = 'secret_blocked'; $errorCode = 'SECRET_DETECTED' }
    }
    $individual = @($Gate.out_of_scope_files | Where-Object { $_ }).Count -or
        @($Gate.protected_violations | Where-Object { $_ }).Count -or
        'WORKER_HEAD_CHANGED' -cin $Gate.git_metadata_violations -or
        (-not $common.Count -and $Gate.scope_passed -eq $false)
    if (-not $errorCode -and ($individual -or $common.Count)) {
        $status = 'scope_violation'
        $errorCode = if ($individual) { 'SCOPE_VIOLATION' } else { $common[0] }
    }
    [pscustomobject]@{
        status=$status;error=$errorCode;common_errors=$common.ToArray()
        individual_error=$(if ($individual) { 'SCOPE_VIOLATION' })
        apply_eligible=(-not $errorCode -and $Gate.apply_eligible)
    }
}

function Test-SharedEnvironmentFailure {
    param([string] $Code)
    $Code -in @('ISOLATION_SIGNAL','POLICY_MISMATCH','SYSTEM_CONFIG_CHANGED','ORIGINAL_REPO_CHANGED',
        'SHARED_GIT_METADATA_CHANGED','SECRET_DETECTED','GIT_INSPECTION_FAILED',
        'PROMPT_GATE_TIMEOUT','PROMPT_GATE_ABANDONED','PROMPT_GATE_FAILED')
}

function Complete-RunCandidates {
    param($Run, $Plan, [scriptblock] $Inspect, [scriptblock] $OnEvent)
    $finalErrors = [Collections.Generic.List[object]]::new()
    foreach ($entry in @($Run.results | Where-Object { $_.status -eq 'success' -and $_.worktree_path })) {
        try { $gate = & $Inspect $entry }
        catch { $gate = @{inspection_complete=$false;scope_passed=$false;apply_eligible=$false} }
        $decision = Get-ScopeGateDecision $gate
        $entry.scope_gate = $gate
        $entry | Add-Member -NotePropertyMembers @{
            final_scope_error=$decision.error
            final_scope_individual_error=$decision.individual_error
            final_scope_common_errors=$decision.common_errors
        }
        $entry.apply_eligible = $decision.apply_eligible
        if ($decision.error) {
            $entry.status = $decision.status
            $entry.error = $decision.error
        }
        if ('SECRET_DETECTED' -in $decision.common_errors) {
            $entry.response = $null
            if ($entry.PSObject.Properties['model_terminal_source_lines']) { $entry.model_terminal_source_lines = @() }
        }
        foreach ($shared in $decision.common_errors) {
            $finalErrors.Add(@{call_id=$entry.call_id; error=$shared})
        }
        $event = New-RunEvent ($Run.events.Count + 1) $Plan 'scope_rechecked' $entry.call_id @{
            status=$entry.status;error=$entry.error;scope_gate=$entry.scope_gate
            common_errors=$decision.common_errors;individual_error=$decision.individual_error
            apply_eligible=$false;provisional=$entry.apply_eligible
        } $Run.source
        $Run.events += $event
        if ($OnEvent) { & $OnEvent $event }
    }

    $Run | Add-Member -NotePropertyName final_inspection_errors -NotePropertyValue $finalErrors.ToArray()
    $commonFailure = if ($Run.error) { $Run.error } elseif ($finalErrors.Count) { $finalErrors[0].error }
    if ($commonFailure) {
        if (-not $Run.error) { $Run.error = $commonFailure }
        foreach ($entry in $Run.results) {
            $entry | Add-Member -NotePropertyName job_block_reason -NotePropertyValue $commonFailure -Force
            if ($entry.apply_eligible) {
                $entry.apply_eligible = $false
                $event = New-RunEvent ($Run.events.Count + 1) $Plan 'candidate_revoked' $entry.call_id @{
                    error=$commonFailure;apply_eligible=$false
                } $Run.source
                $Run.events += $event
                if ($OnEvent) { & $OnEvent $event }
            }
        }
    }
    $successCount = @($Run.results | Where-Object status -eq 'success' | Select-Object -ExpandProperty model_family -Unique).Count
    $Run.state = if ($Run.error -ceq 'USER_CANCELLED') {
            if (@($Run.results | Where-Object { $_.stop_status -eq 'stop_unconfirmed' }).Count) { 'stop_unconfirmed' } else { 'cancelled' }
        } elseif ($finalErrors.Count -or (Test-SharedEnvironmentFailure $Run.error)) { 'failed' }
        elseif ($successCount -eq $Plan.participants.Count) { 'completed' }
        elseif ($successCount) { 'partial' } else { 'failed' }
    $unconfirmed = @($Run.results | Where-Object { $_.status -eq 'stop_unconfirmed' -or $_.stop_status -eq 'stop_unconfirmed' }).Count -gt 0
    New-RunEvent ($Run.events.Count + 1) $Plan 'job_finalized' $null @{
        state=$Run.state;error=$Run.error;final_inspection_errors=$finalErrors.ToArray()
        prompt_stop_boundary=$Run.prompt_stop_boundary
        stop_unconfirmed=$unconfirmed
        eligible_call_ids=@($Run.results | Where-Object apply_eligible | Select-Object -ExpandProperty call_id)
    } $Run.source
}
