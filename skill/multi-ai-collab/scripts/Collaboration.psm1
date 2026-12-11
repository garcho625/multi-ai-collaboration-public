. (Join-Path $PSScriptRoot 'Process.ps1')
. (Join-Path $PSScriptRoot 'Worktree.ps1')
. (Join-Path $PSScriptRoot 'Policy.ps1')
. (Join-Path $PSScriptRoot 'Isolation.ps1')
. (Join-Path $PSScriptRoot 'Orchestration.ps1')
$script:ConfigDirectory = Join-Path (Split-Path $PSScriptRoot) 'config'

function Get-CliError {
    param([string] $Diagnostic)
    if ($Diagnostic -match 'CODEX_MULTI_AI_POLICY_MISMATCH') { return 'POLICY_MISMATCH' }
    if ($Diagnostic -match 'CODEX_MULTI_AI_ISOLATION_REJECTED') { return 'ISOLATION_SIGNAL' }
    if ($Diagnostic -match '(?i)service unavailable|(?:^|\D)503(?:$|\D)') { return 'SERVICE_UNAVAILABLE' }
    if ($Diagnostic -match '(?i)too many requests|resource.exhausted|rate.limit|quota.exceeded|(?:^|\D)429(?:$|\D)') { return 'QUOTA' }
    if ($Diagnostic -match '(?i)authenticat|sign.in|unauthori[sz]ed|(?:^|\D)401(?:$|\D)') { return 'AUTHENTICATION' }
    if ($Diagnostic -match '(?i)unknown model|invalid model selection|model.{0,30}not (available|recognized|supported)') { return 'MODEL_UNAVAILABLE' }
    if ($Diagnostic -match '(?i)(?:dns lookup failed|no such host|temporary failure in name resolution|could not resolve host)') { return 'DNS_LOOKUP' }
    if ($Diagnostic -match '(?i)network|dial tcp|connection refused|connection reset|tls handshake|lookup.*host') { return 'NETWORK' }
    if ($Diagnostic -match '(?i)timeout|timed out|deadline exceeded') { return 'TIMEOUT' }
    if ($Diagnostic -match 'CODEX_MULTI_AI_WORKER_FAILURE') { return 'PROCESS_FAILURE' }
    'CLI_FAILURE'
}

function Protect-AgyDiagnostic {
    param([string] $Detail)
    if (-not $Detail) { return $null }
    if (Test-SensitiveText $Detail) { return '[redacted]' }
    if ($Detail.Length -gt 600) { return $Detail.Substring(0,600) }
    $Detail
}

function Get-AgyToolOutcome {
    param($Step)
    $info = $Step.tool_info
    $name = if ($Step.tool_name) { [string]$Step.tool_name } else { [string]$info.name }
    if (Test-SensitiveText $name) { $name=$null }
    $errorType = $null
    $detail = $null
    $status = 'unknown'
    if ($info -and $info.PSObject.Properties['error'] -and $null -ne $info.error) {
        if ($info.error -is [string]) { $detail = $info.error }
        elseif ($info.error -is [pscustomobject]) { $detail = [string]$info.error.message; $errorType = [string]$info.error.type }
        if ($detail -or $errorType) {
            $diagnostic = "$errorType $detail"
            $status = switch -Regex ($diagnostic) {
                '(?i)cancel(l?ed|lation)' { 'cancelled'; break }
                '(?i)user-configured deny rule|permission.{0,40}(denied|approval)|denied_actions|soft.denied|permission_denied' { 'denied'; break }
                default { 'failed' }
            }
        }
    } elseif ($info -and $info.PSObject.Properties['output'] -and $info.output -is [string]) {
        $status = 'success'
    }
    $detail = Protect-AgyDiagnostic $detail
    $errorType = Protect-AgyDiagnostic $errorType
    [pscustomobject]@{tool_name=$name;duration_seconds=$Step.duration_seconds;status=$status;error_type=$errorType;error_detail=$detail;step_index=$Step.step_index}
}

function Test-AgyTaskEvidence {
    param($Result, $Participant)
    if ('error_message' -in $Result.step_types) { return 'CLI_STEP_ERROR_NEEDS_REVIEW' }
    $required = @($Participant.required_tools | Where-Object { $_ })
    $optional = @($Participant.optional_tools | Where-Object { $_ })
    foreach ($name in $required) {
        $calls = @($Result.tool_calls | Where-Object tool_name -ceq $name)
        if (-not $calls.Count -or $calls[-1].status -ne 'success') { return 'REQUIRED_TOOL_UNVERIFIED' }
    }
    foreach ($tool in $Result.tool_calls) {
        if ($tool.status -eq 'unknown') { return 'TOOL_OUTCOME_UNVERIFIED' }
        if ($tool.status -ne 'success' -and $tool.tool_name -cnotin $optional -and $tool.tool_name -cnotin $required) {
            return 'TOOL_ERROR_NEEDS_REVIEW'
        }
    }
    $null
}

function Get-SharedFailure {
    param([string] $ErrorCode)
    if ((Test-SharedEnvironmentFailure $ErrorCode) -or $ErrorCode -in @('APPROVAL_REQUIRED','AUTHENTICATION',
        'SERVICE_UNAVAILABLE','RESPONSE_REDACTED','STOP_UNCONFIRMED')) { $ErrorCode }
}

function ConvertFrom-AgyResult {
    param($Raw, [string] $PermissionMode = 'Advisory', [switch] $TerminalEvidenceOnly)
    $result = [ordered]@{
        status = 'failed'; response = $null; reported_model = $null; elapsed_ms = $Raw.elapsed_ms
        cli_duration_seconds = $null; exit_code = $Raw.exit_code; error = $null; step_types = @()
        tool_calls = @(); permission_notices = @(); initialized = $false; error_detail = $null
        terminal_state = 'not_observed'; terminal_events = @(); terminal_source_lines = @()
    }
    if (-not $TerminalEvidenceOnly -and $Raw.timed_out) { $result.error = 'TIMEOUT'; return [pscustomobject]$result }
    if (-not $TerminalEvidenceOnly -and $Raw.observation_error) { $result.error = $Raw.observation_error; return [pscustomobject]$result }
    $maxStdout = if ($PermissionMode -eq 'Developer') { 4194304 } else { 1048576 }
    if ($Raw.stdout.Length -gt $maxStdout -or $Raw.stderr.Length -gt 262144) {
        $result.error = 'RESPONSE_TOO_LARGE'
        return [pscustomobject]$result
    }
    $terminal = @()
    $terminalLines = [Collections.Generic.List[object]]::new()
    $terminalSource = [Collections.Generic.List[string]]::new()
    $terminalDamaged = $false
    $steps = [Collections.Generic.List[string]]::new()
    $activeTools = @{}
    $toolCalls = [Collections.Generic.List[object]]::new()
    $init = $null
    $malformed = $false
    foreach ($line in ($Raw.stdout -split '\r?\n')) {
        if (-not $line.Trim()) { continue }
        try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        catch {
            $malformed = $true
            if ($line -match '"event"\s*:\s*"result"') {
                $terminalDamaged = $true
                if ($terminalLines.Count -lt 8) {
                    $terminalLines.Add(@{valid_json=$false;sha256=Get-TextSha256 $line;raw=$null})
                    if ($TerminalEvidenceOnly) { $terminalSource.Add('[redacted]') }
                }
            }
            continue
        }
        if ($event.event -eq 'result') {
            $terminal += $event.result
            if ($terminalLines.Count -lt 8) {
                $allowedEvidence = -not (Get-CollabContentFinding $event)
                $terminalLines.Add(@{valid_json=$true;sha256=Get-TextSha256 $line
                    raw=$(if ($allowedEvidence) { $line.Substring(0,[math]::Min(600,$line.Length)) })})
                if ($TerminalEvidenceOnly) { $terminalSource.Add($(if ($allowedEvidence) { $line } else { '[redacted]' })) }
            }
        }
        if ($event.event -eq 'init') { $init = $event.init }
        if ($event.event -cnotin @('init','step_update','result')) { $malformed = $true }
        if ($event.event -eq 'step_update' -and $event.step_update.step_type) {
            $st = [string]$event.step_update.step_type
            if (Test-SensitiveText $st) { $st='unverified_step' }
            $steps.Add($st)
            if ($st -eq 'tool') {
                $step = $event.step_update
                if ($step.state -ceq 'ACTIVE' -and $null -ne $step.step_index) { $activeTools[[string]$step.step_index] = $step }
                elseif ($step.state -ceq 'DONE') {
                    if ($null -ne $step.step_index) { $activeTools.Remove([string]$step.step_index) }
                    $toolCalls.Add((Get-AgyToolOutcome $step))
                } else { $malformed = $true }
            }
        }
    }
    foreach ($step in $activeTools.Values) { $toolCalls.Add((Get-AgyToolOutcome $step)) }
    $result.initialized = $null -ne $init
    $result.step_types = @($steps | Sort-Object -Unique)
    $result.tool_calls = $toolCalls.ToArray()

    $notices = [Collections.Generic.List[string]]::new()
    foreach ($errLine in ($Raw.stderr -split '\r?\n')) {
        if ($errLine -match '(?i)permission|denied|approval|soft-denied') {
            $clean = $errLine.Trim()
            if ($clean -and -not (Test-SensitiveText $clean)) { $notices.Add($clean) }
        }
    }
    $result.permission_notices = $notices.ToArray()

    if (-not $TerminalEvidenceOnly -and $PermissionMode -eq 'Advisory') {
        $allowedSteps = @('user_input','agent_response','thinking','agent_thought')
        if (@($result.step_types | Where-Object { $_ -cnotin $allowedSteps }).Count -or
            $Raw.stderr -match '(?i)sandbox.{0,35}(unavailable|failed|unsupported|disabled)|sandbox.{0,35}(unavailable|failed|unsupported|disabled)|tool call') {
            $result.error = 'ISOLATION_SIGNAL'
            $result.step_types = @($result.step_types | Where-Object { $_ -cin $allowedSteps })
            return [pscustomobject]$result
        }
    } elseif (-not $TerminalEvidenceOnly -and $PermissionMode -eq 'Review') {
        $allowedReadTools = @('view_file','read_file','list_dir','find_by_name','grep_search','finish')
        $disallowedTool = @($result.tool_calls | Where-Object { $_.tool_name -cnotin $allowedReadTools }).Count -gt 0
        if ($disallowedTool -or $Raw.stderr -match '(?i)sandbox.{0,35}(unavailable|failed|unsupported|disabled)') {
            $result.error = 'ISOLATION_SIGNAL'
            return [pscustomobject]$result
        }
    }

    if (-not $TerminalEvidenceOnly -and $Raw.stderr -match '(?i)sandbox.{0,35}(unavailable|failed|unsupported|disabled)') {
        $result.error = 'ISOLATION_SIGNAL'
        $result.error_detail = Protect-AgyDiagnostic $Raw.stderr
        return [pscustomobject]$result
    }
    if ($Raw.stderr -match '(?i)soft.denied|user-configured deny rule|permission.{0,40}(denied|approval)|denied_actions' -and
        -not @($result.tool_calls | Where-Object status -eq 'denied').Count) {
        $result.tool_calls += [pscustomobject]@{tool_name=$null;status='denied';error_type='CLI_PERMISSION_NOTICE'}
    }
    if ($TerminalEvidenceOnly) {
        $result.terminal_events = $terminalLines.ToArray()
        if ($terminal.Count -gt 1) { $result.terminal_state = 'conflicting' }
        elseif ($terminalDamaged -or ($terminal.Count -eq 1 -and
            ($null -eq $terminal[0] -or $terminal[0].num_turns -ne 1 -or
                $terminal[0].status -cnotin @('SUCCESS','ERROR','CANCELED','INTERRUPTED') -or
                ($terminal[0].status -ceq 'ERROR' -and
                    ($terminal[0].error -isnot [string] -or [string]::IsNullOrWhiteSpace($terminal[0].error)))))) {
            $result.terminal_state = 'invalid'
        } elseif ($terminal.Count -eq 1) { $result.terminal_state = 'verified' }
        if ($result.terminal_state -ne 'verified') {
            $result.terminal_source_lines = $terminalSource.ToArray()
            $result.error = 'INVALID_RESPONSE'
            return [pscustomobject]$result
        }
    }
    if ((-not $TerminalEvidenceOnly -and $Raw.exit_code -ne 0) -or ($terminal.Count -eq 1 -and $terminal[0].status -cne 'SUCCESS')) {
        $diagnostic = if ($TerminalEvidenceOnly) { [string]$terminal[0].error } else { [string]$Raw.stderr }
        if (-not $TerminalEvidenceOnly -and $terminal.Count -eq 1) { $diagnostic += [Environment]::NewLine + [string]$terminal[0].error }
        $result.error_detail = Protect-AgyDiagnostic $diagnostic
        if ($terminal.Count -eq 1 -and $terminal[0].status -in @('CANCELED','INTERRUPTED')) {
            $result.status = 'cancelled'
            $result.error = [string]$terminal[0].status
        } else { $result.error = Get-CliError $diagnostic }
        if (-not $TerminalEvidenceOnly -or $terminal[0].response -isnot [string] -or
            [string]::IsNullOrWhiteSpace($terminal[0].response)) { return [pscustomobject]$result }
    }
    if ((-not $TerminalEvidenceOnly -and $malformed) -or $terminal.Count -ne 1 -or $terminal[0].num_turns -ne 1 -or
        $terminal[0].response -isnot [string] -or [string]::IsNullOrWhiteSpace($terminal[0].response)) {
        if ($TerminalEvidenceOnly) { $result.terminal_state = 'invalid' }
        $result.error = 'INVALID_RESPONSE'
        return [pscustomobject]$result
    }
    $body = $terminal[0]
    $cleanResponse=$body.response
    if ($PermissionMode -ne 'Advisory') {
        $userProf = [Environment]::GetFolderPath('UserProfile')
        if ($userProf) {
            $rxProf = [regex]::Escape($userProf) + '|' + [regex]::Escape($userProf.Replace('\', '/'))
            $cleanResponse=[regex]::Replace($cleanResponse,$rxProf,'~',[Text.RegularExpressions.RegexOptions]::IgnoreCase)
        }
    }
    if (Test-SensitiveText $cleanResponse) {
        $result.error = 'RESPONSE_REDACTED'
        return [pscustomobject]$result
    }
    if ($init.model -is [string] -and $init.model -match '^[A-Za-z0-9][A-Za-z0-9 ()_.-]{1,79}$') {
        $result.reported_model = $init.model
    }
    if ($body.duration_seconds -is [ValueType]) { $result.cli_duration_seconds = $body.duration_seconds }
    if (-not $result.error) { $result.status = 'success' }
    $result.response = $cleanResponse
    [pscustomobject]$result
}

function New-RunEvent {
    param([int] $Sequence, $Plan, [string] $Type, $CallId, $Payload, [string] $Source)
    [pscustomobject]@{
        schema_version = 2; event_id = "$($Plan.job_id)/$Sequence"
        seq = $Sequence; event_type = $Type; project_id = $Plan.project_id; job_id = $Plan.job_id; call_id = $CallId
        worker_id = $CallId; approval_ref = $Plan.approval_ref; plan_sha256 = $Plan.plan_sha256
        timestamp_utc = [DateTime]::UtcNow.ToString('o'); source = $Source; payload = $Payload
    }
}

function Invoke-CallPlan {
    param($Plan, [scriptblock] $StartCall, [scriptblock] $FinishCall, [scriptblock] $DisposeCall,
        [string] $Source, [scriptblock] $PostInspect = $null, [scriptblock] $OnEvent = $null, [scriptblock] $CancelCall = $null, $EventBus = $null)
    $permMode = if ($Plan.PSObject.Properties['permission_mode'] -and $Plan.permission_mode) {
        [string]$Plan.permission_mode
    } else { 'Advisory' }
    $events = [Collections.Generic.List[object]]::new()
    $results = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.Queue[object]]::new()
    $ready = [Collections.Generic.Queue[string]]::new()
    $attempts = 0
    $retryUsed = $false
    $hasDependencies = @($Plan.participants | Where-Object { $_.depends_on.Count }).Count -gt 0
    $stopReason = $null
    $observedAbort = $false
    $outcomes = @{}
    $writeAudit = {
        param($event)
        if ($OnEvent) {
            try { & $OnEvent $event }
            catch {
                if ($EventBus) { $EventBus.Abort($null,'EVENT_STORE_FAILED') }
                throw 'EVENT_STORE_FAILED: The job audit could not be persisted.'
            }
        }
    }
    $queue = [Collections.Generic.Queue[object]]::new()
    foreach ($participant in $Plan.participants) { $queue.Enqueue($participant) }
    if ($EventBus -and $Plan.approval_ref) {
        Publish-RunEvent $events $Plan 'job_approved' $null @{call_budget=$Plan.call_budget} $Source $OnEvent $EventBus
    }
    $owner = if ($EventBus) {
        $process = [Diagnostics.Process]::GetCurrentProcess()
        try { @{pid=$PID; started_filetime=$process.StartTime.ToUniversalTime().ToFileTimeUtc().ToString(); lease=$EventBus.StopName} }
        finally { $process.Dispose() }
    }
    $events.Add((New-RunEvent ($events.Count + 1) $Plan 'job_started' $null @{
        mode=$Plan.mode;permission_mode=$permMode;owner=$owner
    } $Source))
    & $writeAudit $events[$events.Count - 1]
    try {
        while ($queue.Count -gt 0 -or $pending.Count -gt 0) {
            $startFailure = $null
            while (-not $stopReason -and (-not $EventBus -or -not $EventBus.StopCode) -and $queue.Count -gt 0 -and $attempts -lt $Plan.call_budget -and
                ($pending.Count -eq 0 -or $Plan.execution -eq 'parallel')) {
                $participant = $queue.Dequeue()
                $unmet = @($participant.depends_on | Where-Object { $_ -and $outcomes[$_] -ne 'success' })
                if ($unmet.Count) {
                    $outcomes[$participant.model_family] = 'dependency_blocked'
                    $results.Add([pscustomobject]@{status='dependency_blocked';model_family=$participant.model_family;
                        requested_model=$participant.requested_model;error='DEPENDENCY_FAILED';apply_eligible=$false;depends_on=$unmet})
                    $events.Add((New-RunEvent ($events.Count + 1) $Plan 'dependency_blocked' $null @{
                        model_family=$participant.model_family;depends_on=$unmet
                    } $Source))
                    & $writeAudit $events[$events.Count - 1]
                    continue
                }
                $attempts++
                $callId = "$($Plan.job_id)-$attempts"
                $events.Add((New-RunEvent ($events.Count + 1) $Plan 'call_attempted' $callId @{
                    requested_model = $participant.requested_model; attempt = $attempts; permission_mode = $permMode
                } $Source))
                & $writeAudit $events[$events.Count - 1]
                $handle = $null
                try { $handle = & $StartCall $participant $Plan.timeout_seconds $callId }
                catch {
                    $stopReason = if ($_.Exception.Message -match '^(WORKTREE_CREATE_FAILED|WORKTREE_INVALID|POLICY_MISMATCH|PROJECT_EXTENSIONS_BLOCKED|GIT_INSPECTION_FAILED|APPROVAL_REQUIRED):') {
                        $Matches[1]
                    } else { 'PROCESS_START_FAILED' }
                    if ($EventBus) { $EventBus.Abort($callId,$stopReason) }
                    $startFailure = [pscustomobject]@{ id = $callId; model = $participant; handle = $null }
                    break
                }
                $pending.Enqueue([pscustomobject]@{ id = $callId; model = $participant; handle = $handle })
            }
            if ($null -ne $startFailure) { $item = $startFailure }
            elseif ($pending.Count -gt 0) {
                $item = if ($EventBus) { Select-ReadyWorker $pending $EventBus $ready $events $Plan $Source $OnEvent }
                    else { $pending.Dequeue() }
                if (-not $item) { continue }
            }
            else { break }
            $inspection = $null
            $scopeDecision = $null
            $gateExpected = $PostInspect -and $null -ne $item.handle
            $originStopConfirmed = $null
            $observation = $item.handle.observer
            $captured = $null
            $modelResult = $null
            $evidence = $null
            try {
                $result = if ($null -ne $item.handle) {
                    $captured = & $FinishCall $item.handle
                    ConvertFrom-AgyResult $captured $permMode
                }
                else { [pscustomobject]@{status='failed'; response=$null; reported_model=$null; elapsed_ms=$null
                    cli_duration_seconds=$null; exit_code=$null; error=$stopReason; step_types=@()
                    tool_calls=@(); permission_notices=@(); initialized=$false} }
                if ($captured.stdout) {
                    # Transport failure cannot erase independently verified model evidence.
                    $evidence = ConvertFrom-AgyResult $captured $permMode -TerminalEvidenceOnly
                    if ($evidence.terminal_state -eq 'verified') { $modelResult = $evidence }
                }
                $initialShared = Get-SharedFailure $result.error
                if (-not $initialShared -and $modelResult) { $initialShared = Get-SharedFailure $modelResult.error }
                if ($initialShared -and $EventBus) { $EventBus.Abort($item.id,$initialShared) }
                if ($observation -and $observation.StopRequested) {
                    try { $originStopConfirmed = $observation.RequestStop().GetAwaiter().GetResult() }
                    catch { $originStopConfirmed = $false }
                }
                if ($gateExpected) {
                    try { $inspection = & $PostInspect $item.handle $item.model $result }
                    catch { $inspection = [pscustomobject]@{inspection_complete=$false;scope_passed=$false;apply_eligible=$false} }
                    $scopeDecision = Get-ScopeGateDecision $inspection
                    if ($EventBus -and $scopeDecision.common_errors.Count) {
                        $EventBus.Abort($item.id,$scopeDecision.common_errors[0])
                    }
                }
            } catch {
                $result = [pscustomobject]@{status='failed'; response=$null; reported_model=$null; elapsed_ms=$null
                    cli_duration_seconds=$null; exit_code=$null; error='PROCESS_FAILURE'; step_types=@()
                    tool_calls=@(); permission_notices=@(); initialized=$false}
            } finally {
                if ($null -ne $item.handle) { & $DisposeCall $item.handle $inspection }
            }

            $finalStatus = $result.status
            $finalError = $result.error
            if (-not $modelResult) { $modelResult = $result }
            $finalResponse = $modelResult.response
            $sharedFailure = Get-SharedFailure $result.error
            if ($EventBus -and $EventBus.FailureCallId -ceq $item.id) { $sharedFailure = $EventBus.StopCode }
            $evidenceError = if ($result.status -eq 'success') { Test-AgyTaskEvidence $result $item.model }
            if ($evidenceError) { $finalStatus = 'review_required'; $finalError = $evidenceError }
            if ($gateExpected -and -not $scopeDecision) { $scopeDecision = Get-ScopeGateDecision $inspection }
            $applyEligible = ($finalStatus -eq 'success') -and [bool]$scopeDecision.apply_eligible
            if ($finalStatus -eq 'success' -and $scopeDecision.error) {
                $finalStatus = $scopeDecision.status
                $finalError = $scopeDecision.error
            }
            if ('SECRET_DETECTED' -in $scopeDecision.common_errors) { $finalResponse = $null }
            if (-not $sharedFailure -and $scopeDecision.common_errors.Count) {
                $sharedFailure = $scopeDecision.common_errors[0]
            }
            if ($sharedFailure) {
                $applyEligible = $false
                if (-not $finalError -or $sharedFailure -in @('ISOLATION_SIGNAL','POLICY_MISMATCH')) {
                    $finalStatus = 'failed'; $finalError = $sharedFailure
                }
                if ($EventBus) { $EventBus.Abort($item.id,$sharedFailure) }
            }
            $jobError = if ($EventBus) { $EventBus.StopCode }
            if ($jobError) {
                $applyEligible = $false
                if ($observation -and $observation.StopRequested -and -not $observation.ExitedBeforeStop -and
                    $EventBus.FailureCallId -cne $item.id -and
                    ($result.error -in @('INVALID_RESPONSE','CLI_FAILURE','PROCESS_FAILURE','OUTPUT_COLLECTION_FAILED'))) {
                    $finalStatus = if ($originStopConfirmed) { 'cancelled' } else { 'stop_unconfirmed' }
                    $finalError = if ($originStopConfirmed) { $jobError } else { 'STOP_UNCONFIRMED' }
                }
            }
            $owned = if ($null -ne $item.model.owned_paths) { @($item.model.owned_paths) } else { @() }
            $wtPath = if ($null -ne $item.handle -and $item.handle.PSObject.Properties['worktree_path']) { $item.handle.worktree_path } else { $null }
            $wtBranch = if ($null -ne $item.handle -and $item.handle.PSObject.Properties['worktree_branch']) { $item.handle.worktree_branch } else { $null }

            $modelUnknown = $modelResult -eq $result -and (
                ($evidence -and $evidence.terminal_state -in @('conflicting','invalid')) -or
                $captured.exit_code -eq 125 -or [bool]$captured.timed_out -or
                ($observation.StopRequested -and -not $observation.ExitedBeforeStop -and
                    $result.error -in @('INVALID_RESPONSE','CLI_FAILURE','PROCESS_FAILURE','OUTPUT_COLLECTION_FAILED','TIMEOUT')) -or
                [bool]$captured.observation_error
            )
            $entry = [pscustomobject]@{
                call_id = $item.id; round = 1; role = $item.model.role; model_family = $item.model.model_family
                permission_mode = $permMode; owned_paths = $owned
                requested_model = $item.model.requested_model; reported_model = $modelResult.reported_model
                status = $finalStatus; response = $finalResponse; elapsed_ms = $result.elapsed_ms
                model_status = $(if ($modelUnknown) { 'unconfirmed' } else { $modelResult.status })
                model_error = $(if (-not $modelUnknown) { $modelResult.error })
                model_error_detail = $(if (-not $modelUnknown) { $modelResult.error_detail })
                model_terminal_state = $(if ($evidence) { $evidence.terminal_state } else { 'not_observed' })
                model_terminal_evidence = @($evidence.terminal_events | Where-Object { $_ })
                model_terminal_source_lines = @(if ('SECRET_DETECTED' -notin $scopeDecision.common_errors) {
                    $evidence.terminal_source_lines | Where-Object { $_ }
                })
                process_error = $(if ($captured.timed_out) { 'TIMEOUT' }
                    elseif ($captured.observation_error) { $captured.observation_error }
                    elseif ($null -ne $result.exit_code -and $result.exit_code -ne 0) { 'CLI_FAILURE' }
                    elseif ($result.error -eq 'PROCESS_FAILURE') { $result.error })
                collection_error = $captured.observation_error
                input_state = $observation.InputState
                service_receipt_confirmed = $null
                cli_duration_seconds = $modelResult.cli_duration_seconds; exit_code = $result.exit_code
                error = $finalError; shared_failure = $sharedFailure; job_block_reason = $jobError
                stop_requested = [bool]($observation -and $observation.StopRequested)
                process_state = $(if ($observation) {
                    if ($observation.ExitedBeforeStop -or $null -ne $result.exit_code -or $originStopConfirmed) { 'exited' }
                    else { 'unconfirmed' }
                })
                task_evidence_error = $evidenceError; step_types = $modelResult.step_types; tool_calls = $modelResult.tool_calls
                permission_notices = $result.permission_notices; cli_initialized = [bool]$result.initialized
                stop_confirmed = $originStopConfirmed
                stop_status = $(if ($null -ne $originStopConfirmed) {
                    if ($originStopConfirmed) { 'cancelled' } else { 'stop_unconfirmed' }
                })
                worktree_path = $wtPath; worktree_branch = $wtBranch
                scope_gate = $inspection; scope_error = $scopeDecision.error; scope_individual_error=$scopeDecision.individual_error; scope_common_errors = @($scopeDecision.common_errors | Where-Object { $_ }); apply_eligible = $applyEligible
                verification_required = ($permMode -eq 'Developer')
                effective_policy_sha256 = $item.handle.effective_policy_sha256
            }
            $results.Add($entry)
            $outcomes[$entry.model_family] = $entry.status
            $events.Add((New-RunEvent ($events.Count + 1) $Plan 'call_finished' $item.id @{
                status = $entry.status; elapsed_ms = $entry.elapsed_ms; exit_code = $entry.exit_code
                error = $entry.error; model_error = $entry.model_error; model_error_detail = $entry.model_error_detail; shared_failure = $entry.shared_failure
                task_evidence_error = $entry.task_evidence_error; scope_gate = $entry.scope_gate; scope_error=$entry.scope_error; scope_individual_error=$entry.scope_individual_error; scope_common_errors=$entry.scope_common_errors; tool_calls = $entry.tool_calls
                stop_confirmed = $entry.stop_confirmed; stop_status = $entry.stop_status
                model_status=$entry.model_status; model_terminal_state=$entry.model_terminal_state; model_terminal_evidence=$entry.model_terminal_evidence; process_error=$entry.process_error; collection_error=$entry.collection_error; input_state=$entry.input_state
                stop_requested = $entry.stop_requested; process_state=$entry.process_state; job_block_reason=$entry.job_block_reason
                apply_eligible = $false; provisional = $entry.apply_eligible; effective_policy_sha256 = $entry.effective_policy_sha256
            } $Source))
            & $writeAudit $events[$events.Count - 1]
            $separateCausePending = $EventBus -and $EventBus.FailureCallId -and
                @($pending | Where-Object id -CEQ $EventBus.FailureCallId).Count
            if (-not $observedAbort -and -not $separateCausePending -and ($sharedFailure -or ($EventBus -and $EventBus.StopCode))) {
                $observedAbort = $true
                $stopReason = if ($EventBus -and $EventBus.StopCode) { $EventBus.StopCode } else { $sharedFailure }
                $sharedFailure = $stopReason
                foreach ($prior in $results) {
                    if ($prior.apply_eligible) {
                        $prior.apply_eligible = $false
                        Publish-RunEvent $events $Plan 'candidate_revoked' $prior.call_id @{error=$stopReason;apply_eligible=$false} $Source $OnEvent $EventBus
                    }
                }
                # Observed workers have already all received stop requests. Drain their real terminal
                # results in normal completion order, including workers that already exited.
                while (-not $EventBus -and $pending.Count -gt 0) {
                    $aborted = $pending.Dequeue()
                    $confirmed = $false
                    if ($null -ne $aborted.handle) {
                        if ($CancelCall) {
                            try { $confirmed = (& $CancelCall $aborted.handle) -eq $true } catch {}
                        }
                        try { & $DisposeCall $aborted.handle $null } catch {}
                    }
                    $abortedStatus = if ($null -eq $aborted.handle) { 'failed' }
                        elseif ($confirmed) { 'cancelled' } else { 'stop_unconfirmed' }
                    $abortedError = if ($abortedStatus -eq 'stop_unconfirmed') { 'STOP_UNCONFIRMED' } else { $sharedFailure }
                    $results.Add([pscustomobject]@{
                        call_id=$aborted.id; round=1; role=$aborted.model.role; model_family=$aborted.model.model_family
                        permission_mode=$permMode; requested_model=$aborted.model.requested_model
                        status=$abortedStatus; error=$abortedError; shared_failure=$sharedFailure; stop_confirmed=$confirmed
                        worktree_path=$aborted.handle.worktree_path; worktree_branch=$aborted.handle.worktree_branch
                        scope_gate=$null; apply_eligible=$false
                    })
                    $events.Add((New-RunEvent ($events.Count + 1) $Plan 'call_stop' $aborted.id @{
                        status=$abortedStatus;error=$abortedError;stop_confirmed=$confirmed
                    } $Source))
                    & $writeAudit $events[$events.Count - 1]
                }
            }
            if (-not $stopReason -and $Plan.retry -and -not $hasDependencies -and -not $retryUsed -and
                $entry.error -eq 'DNS_LOOKUP' -and -not $entry.cli_initialized -and
                'user_input' -notin $entry.step_types -and
                -not @($events | Where-Object { $_.call_id -ceq $item.id -and $_.event_type -in @('worker_input_started','worker_input_sent','worker_input_unconfirmed') }).Count -and
                (-not $observation -or $observation.InputState -eq 'not_started') -and
                ($attempts + $queue.Count) -lt $Plan.call_budget) {
                $retryUsed = $true
                $queue.Enqueue($item.model)
            }
        }
    } catch {
        if ($EventBus) { $EventBus.Abort($null,'ORCHESTRATION_FAILED') }
        throw
    } finally {
        foreach ($item in $pending) {
            if ($null -ne $item.handle) { & $DisposeCall $item.handle $null }
        }
    }
    if ($EventBus -and $EventBus.StopCode) {
        $stopReason = $EventBus.StopCode
        foreach ($entry in $results) {
            if ($entry.PSObject.Properties['job_block_reason']) { $entry.job_block_reason = $stopReason }
        }
    }
    $promptBoundary = if ($EventBus) { $EventBus.ReadPromptBoundary() }
    if ($promptBoundary) {
        Publish-RunEvent $events $Plan 'prompt_stop_boundary' $null @{status=$promptBoundary} $Source $OnEvent $EventBus
    }
    $successful = @($results | Where-Object status -eq 'success' | Select-Object -ExpandProperty model_family -Unique).Count
    $state = if ($stopReason -ceq 'USER_CANCELLED') { 'cancelled' }
        elseif ((Test-SharedEnvironmentFailure $stopReason)) { 'failed' } elseif ($successful -eq $Plan.participants.Count) { 'completed' } elseif ($successful -gt 0) { 'partial' } else { 'failed' }
    $events.Add((New-RunEvent ($events.Count + 1) $Plan 'job_finished' $null @{state=$state;attempts=$attempts} $Source))
    & $writeAudit $events[$events.Count - 1]
    [pscustomobject]@{
        schema_version = 1; job_id = $Plan.job_id; mode = $Plan.mode; permission_mode = $permMode
        source = $Source; state = $state; attempts = $attempts
        results = $results.ToArray(); events = $events.ToArray(); error = $stopReason; prompt_stop_boundary=$promptBoundary
    }
}

function Save-RunAuditRecord {
    param([string] $StateDirectory, $RunObject)
    $runDir = Join-Path (Join-Path $StateDirectory 'runs') $RunObject.job_id
    Assert-NoReparseAncestor $runDir
    [void][IO.Directory]::CreateDirectory($runDir)
    $path = Join-Path $runDir 'run.json'
    $staged = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($staged, ($RunObject | ConvertTo-Json -Depth 12), $script:Utf8)
        [IO.File]::Move($staged,$path)
    } finally { [IO.File]::Delete($staged) }
    $path
}

function Invoke-Collaboration {
    param([string] $Action, [string] $ProjectRoot, [string] $RequestPath, [string] $ApprovalPath, [string] $JobId,
        [Threading.EventWaitHandle] $Cancellation, $ApprovalObject, [hashtable] $ExecutionEvidence)
    if ($ExecutionEvidence) { $ExecutionEvidence.stage='request_validation' }
    $local = Get-StateDirectory
    if ($Action -eq 'Status') {
        if ($JobId -cnotmatch '^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$') {
            throw 'INVALID_INPUT: Status requires a job UUID.'
        }
        $path = Join-Path (Join-Path (Join-Path $local 'runs') $JobId) 'events.ndjson'
        Assert-NoReparseAncestor $path
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'RUN_NOT_FOUND: No local journal exists for the job.' }
        return (Get-RunJournalState $path $JobId | ConvertTo-Json -Depth 8)
    }
    if ($Action -eq 'Check') {
        $machine = Get-MachineCheck $local $script:ConfigDirectory
        Assert-AgentDiscovery (Invoke-AgyMetadata $machine $local 'session')
        return [pscustomobject]@{
            schema_version = 1
            state = 'local_preflight_passed'
            external_calls = 0
            policy_sha256 = (Get-FileHash -LiteralPath $machine.policy -Algorithm SHA256).Hash.ToLowerInvariant()
            os_build = $machine.os_build
            os_sandbox_supported = $machine.os_sandbox_supported
            git_available = [bool]$machine.git_path
            supported_permission_modes = @('Advisory','Review','Developer')
            warnings = $machine.warnings
        } | ConvertTo-Json -Depth 6
    }
    if (-not $ProjectRoot -or -not $RequestPath) { throw 'INVALID_INPUT: Provide the project root and request path.' }
    $root = Get-Item -LiteralPath $ProjectRoot
    if (-not $root.PSIsContainer) { throw 'INVALID_PROJECT: Project root is not a directory.' }
    $policyPath = Join-Path $root.FullName '.codex\multi-ai.json'
    $projectSnapshot = if (Test-Path -LiteralPath $policyPath) { Read-PolicySnapshot $policyPath }
    $project = if ($projectSnapshot) { ConvertFrom-Json -InputObject $projectSnapshot.text -ErrorAction Stop }
    $request = Read-JsonFile $RequestPath
    $defaults = Read-JsonFile (Join-Path $script:ConfigDirectory 'defaults.json')
    $plan = New-CollaborationPlan $request $project $defaults
    $gitExe = $null
    if ($plan.mode -ne 'Solo') {
        Assert-NoReparseAncestor $root.FullName
        $templateName = switch ($plan.permission_mode) {
            'Advisory' { 'agy-session.json' }
            'Review' { 'agy-review-session.json' }
            'Developer' { 'agy-dev-session.json' }
        }
        $template = Join-Path $script:ConfigDirectory $templateName
        $sessionSnapshot = Read-PolicySnapshot $template
        $agentSnapshot = if ($plan.permission_mode -eq 'Advisory') {
            Read-PolicySnapshot (Join-Path $script:ConfigDirectory 'text-only-agent.md')
        }
        $target = [ordered]@{
            project_root = $root.FullName
            project_policy_sha256 = $projectSnapshot.hash
            session_policy_sha256 = $sessionSnapshot.hash
            agent_sha256 = $agentSnapshot.hash
            base_commit = $null
        }
        if ($plan.permission_mode -in @('Developer','Review')) {
            $pcPath = Join-Path $local 'machine.json'
            $gitHint = if (Test-Path -LiteralPath $pcPath) { (Read-JsonFile $pcPath).git_path }
            $gitExe = Resolve-GitExecutable $gitHint
            if (-not $gitExe -or $plan.worktree_mode -eq 'disabled') { throw 'WORKTREE_REQUIRED: A separate Git checkout is required.' }
            $top = (Get-GitOutput $gitExe $root.FullName @('rev-parse','--show-toplevel')).Trim()
            if ([IO.Path]::GetFullPath($top) -ine $root.FullName) { throw 'INVALID_PROJECT: Select the Git checkout root.' }
            $target.base_commit = (Get-GitOutput $gitExe $root.FullName @('rev-parse','--verify','HEAD')).Trim()
            if (-not $plan.allow_project_extensions) { Assert-NoProjectExtensions $root.FullName }
        }
        $plan = New-CollaborationPlan $request $project $defaults $target
    }
    if ($Action -eq 'Plan') { return $plan | ConvertTo-Json -Depth 12 }
    if ($plan.mode -eq 'Solo') {
        return Invoke-CallPlan $plan { throw 'Solo attempted a call.' } {} {} 'local' | ConvertTo-Json -Depth 12
    }
    if ($ExecutionEvidence) { $ExecutionEvidence.stage='approval_validation' }
    if (-not $ApprovalPath -and -not $ApprovalObject) { throw 'APPROVAL_REQUIRED: Provide an explicitly approved plan.' }
    $approval = if ($ApprovalObject) { $ApprovalObject } else { Read-JsonFile $ApprovalPath }
    Assert-Approval $approval $plan
    if ($Cancellation -and $Cancellation.WaitOne(0)) { throw 'USER_CANCELLED: Cancellation observed before external execution.' }
    if ($ExecutionEvidence) { $ExecutionEvidence.stage='machine_preflight' }
    if ($plan.permission_mode -eq 'Developer') { Assert-NonElevatedWorker }
    $machine = Get-MachineCheck $local $script:ConfigDirectory
    if ($plan.permission_mode -eq 'Advisory' -and $plan.require_os_sandbox -and -not $machine.os_sandbox_supported) {
        throw 'ISOLATION_BLOCKED: Project policy requires Windows 11 OS terminal sandbox for Advisory mode.'
    }
    if ($ExecutionEvidence) { $ExecutionEvidence.stage='session_preflight' }
    Assert-AgentDiscovery (Invoke-AgyMetadata $machine $local 'session' $ExecutionEvidence)
    if ($ExecutionEvidence) { $ExecutionEvidence.stage='model_preflight' }
    $models = Invoke-AgyMetadata $machine $local 'models' $ExecutionEvidence
    if ($models.timed_out -or $models.exit_code -ne 0) {
        throw ('MODEL_LIST_FAILED: ' + (Get-CliError $models.stderr))
    }
    foreach ($participant in $plan.participants) {
        $slug = [regex]::Escape($participant.requested_model)
        if ($models.stdout -notmatch "(?m)^$slug\s") { throw 'MODEL_UNAVAILABLE: An approved model is not in this account list.' }
    }

    if ($ExecutionEvidence) { $ExecutionEvidence.stage='policy_preflight' }
    $beforeSnap = $null
    $expectedRefs = [Collections.Generic.List[string]]::new()
    $workerBaselines = @{}
    if ($plan.permission_mode -in @('Review','Developer')) {
        if ($machine.git_path -ine $gitExe) { throw 'WORKTREE_REQUIRED: The verified Git executable changed.' }
        $beforeSnap = Get-GitRepoSnapshot $gitExe $root.FullName
        if (-not $beforeSnap.is_git_repo -or $beforeSnap.head_commit -cne $plan.target.base_commit) {
            throw 'APPROVAL_REQUIRED: The approved Git baseline is unavailable.'
        }
    }
    $sessionSnapshot = Read-PolicySnapshot $template $plan.target.session_policy_sha256
    [void](Read-PolicySnapshot $policyPath $plan.target.project_policy_sha256)
    if ($plan.target.agent_sha256) { $agentSnapshot = Read-PolicySnapshot $machine.agent $plan.target.agent_sha256 }
    if ($Cancellation -and $Cancellation.WaitOne(0)) { throw 'USER_CANCELLED: Cancellation observed before worker setup.' }
    Use-Approval $local $approval
    $journal = Join-Path (Join-Path (Join-Path $local 'runs') $plan.job_id) 'events.ndjson'
    Assert-NoReparseAncestor $journal
    [void][IO.Directory]::CreateDirectory((Split-Path $journal))
    $onEvent = {
        param($Event)
        Write-RunJournalEvent $journal $Event
    }
    $plan | Add-Member -NotePropertyName approval_ref -NotePropertyValue $approval.approval_ref
    Initialize-WorkerEvents
    $eventBus = [CodexMultiAI.WorkerEventBus]::new()
    $cancelWatch = $null
    $start = {
        param($Participant, $Timeout, $CallId)
        $message = @{event='user'; message=@{content=$Participant.prompt}} | ConvertTo-Json -Depth 4 -Compress
        [void](Read-PolicySnapshot $policyPath $plan.target.project_policy_sha256)
        $check = @{slug=$Participant.requested_model; name=$Participant.model_name; permission_mode=$plan.permission_mode}
        if ($plan.permission_mode -eq 'Advisory') {
            $directory = New-CallWorkspace $local $machine $agentSnapshot
            $check.agent_sha256 = Get-TextSha256 $agentSnapshot.text
            $policy = New-RuntimeSessionPolicy 'Advisory' $machine '' '' $false $sessionSnapshot
            $flags = (Get-SessionArguments $machine 'Advisory' $policy) + @('--model',$Participant.requested_model,'--print-timeout',"$($Timeout)s")
            try {
                $call = Start-ManagedCall $machine.executable $flags $directory ($message + "`n") $Timeout -SessionCheck $check -EventBus $eventBus -CallId $CallId
                $call | Add-Member -NotePropertyName call_id -NotePropertyValue $CallId
                $call | Add-Member -NotePropertyName cleanup_kind -NotePropertyValue 'advisory'
                $call | Add-Member -NotePropertyName effective_policy_sha256 -NotePropertyValue (Get-TextSha256 $policy)
                $call
            } catch { [void](Remove-CallWorkspace $directory); throw }
        } else {
            $wt = New-WorkerWorktree $gitExe $root.FullName $local $plan.job_id $CallId $plan.branch_prefix $plan.target.base_commit $plan.allow_project_extensions
            $expectedRefs.Add("refs/heads/$($wt.branch) $($wt.base_commit)")
            $workDir = $wt.path
            $tempDir = $wt.temp_dir
            if (-not $plan.allow_project_extensions) { Assert-NoProjectExtensions $workDir }
            $ignoredBaseline = Get-WorkspaceFileHashes $gitExe $workDir -IgnoredOnly
            $fileBaseline = Get-WorkspaceFileHashes $gitExe $workDir
            $workerBaselines[$CallId] = @{files=$fileBaseline;ignored=$ignoredBaseline}
            [void](Get-GitOutput $gitExe $workDir @('diff','--quiet','HEAD','--'))
            try {
                $runtimePolicy = New-RuntimeSessionPolicy $plan.permission_mode $machine $workDir $tempDir $plan.allow_project_extensions $sessionSnapshot
                $flags = (Get-SessionArguments $machine $plan.permission_mode $runtimePolicy) +
                    @('--model',$Participant.requested_model,'--print-timeout',"$($Timeout)s")
                $inheritPath = ($plan.permission_mode -eq 'Developer')
                $call = Start-ManagedCall $machine.executable $flags $workDir ($message + "`n") $Timeout `
                    -SessionCheck $check -TempDirectory $tempDir -InheritDevPath $inheritPath -EventBus $eventBus -CallId $CallId
                $call | Add-Member -NotePropertyName cleanup_kind -NotePropertyValue $plan.permission_mode
                $call | Add-Member -NotePropertyName effective_policy_sha256 -NotePropertyValue (Get-TextSha256 $runtimePolicy)
                $call | Add-Member -NotePropertyName worktree_path -NotePropertyValue $workDir
                $call | Add-Member -NotePropertyName worktree_branch -NotePropertyValue $(if ($wt) { $wt.branch } else { $null })
                $call | Add-Member -NotePropertyName worktree_base -NotePropertyValue $(if ($wt) { $wt.base_commit } else { $null })
                $call | Add-Member -NotePropertyName call_id -NotePropertyValue $CallId
                $call | Add-Member -NotePropertyName ignored_baseline -NotePropertyValue $ignoredBaseline
                $call | Add-Member -NotePropertyName is_managed_worktree -NotePropertyValue ([bool]$wt)
                $call
            } catch {
                throw
            }
        }
    }

    $postInspect = $null
    if ($plan.permission_mode -in @('Review','Developer')) {
        $postInspect = {
            param($Handle, $Participant, $CallResult)
            $isReadOnly = ($plan.permission_mode -eq 'Review')
            $owned = if ($null -ne $Participant.owned_paths) { @($Participant.owned_paths) } else { @() }
            Inspect-WorkerChanges $machine.git_path $root.FullName $Handle.worktree_path $beforeSnap `
                $owned $plan.protected_paths $isReadOnly $Handle.worktree_base $Handle.ignored_baseline $expectedRefs.ToArray() $workerBaselines[$Handle.call_id].files
        }
    }

    $dispose = {
        param($Handle, $Inspection)
        if ($Handle.observer) { $eventBus.Forget($Handle.call_id) }
        Stop-ManagedCall $Handle
        if ($Handle.cleanup_kind -eq 'advisory') {
            if (-not (Remove-CallWorkspace $Handle.directory)) { Write-Warning 'A CLI workspace retained local artifacts.' }
        }
    }

    try {
        if ($Cancellation) { $cancelWatch = $eventBus.WatchCancellation($Cancellation) }
        if ($ExecutionEvidence) { $ExecutionEvidence.stage='worker_execution' }
        $run = Invoke-CallPlan $plan $start { param($Handle) Read-ManagedCall $Handle } $dispose 'antigravity_cli' $postInspect $onEvent {
            param($Handle)
            $Handle.observer.RequestStop().GetAwaiter().GetResult()
        } $eventBus
        $run | Add-Member -NotePropertyName approval_ref -NotePropertyValue $approval.approval_ref
        $run | Add-Member -NotePropertyName plan_sha256 -NotePropertyValue $plan.plan_sha256
        $run | Add-Member -NotePropertyName approved_target -NotePropertyValue $plan.target
        $run | Add-Member -NotePropertyName warnings -NotePropertyValue $machine.warnings
        $run | Add-Member -NotePropertyName os_sandbox_supported -NotePropertyValue $machine.os_sandbox_supported
        $recheck = {
            param($entry)
            $baseline = $workerBaselines[$entry.call_id]
            Inspect-WorkerChanges $gitExe $root.FullName $entry.worktree_path $beforeSnap `
                $entry.owned_paths $plan.protected_paths ($entry.permission_mode -eq 'Review') `
                $plan.target.base_commit $baseline.ignored $expectedRefs.ToArray() $baseline.files
        }
        if ($ExecutionEvidence) { $ExecutionEvidence.stage='finalization'; $ExecutionEvidence.run=$run }
        $finalEvent = Complete-RunCandidates $run $plan $recheck $onEvent
        $run.events += $finalEvent
        $auditPath = Save-RunAuditRecord $local $run
        & $onEvent $finalEvent
        $run | Add-Member -NotePropertyName run_log_path -NotePropertyValue $auditPath
        foreach ($entry in ($run.results | Where-Object {
            $_.permission_mode -eq 'Review' -and $_.status -eq 'success' -and $_.worktree_branch -and
            $_.scope_gate.scope_passed -and $_.scope_gate.changed_files.Count -eq 0
        })) {
            [void](Remove-WorkerWorktree $gitExe $root.FullName $entry.worktree_path $entry.worktree_branch ($entry.worktree_path + '-tmp'))
        }
        $run | ConvertTo-Json -Depth 12
    } finally {
        if ($cancelWatch) { [void]$cancelWatch.Unregister($null) }
        $eventBus.Dispose()
    }
}

. (Join-Path $PSScriptRoot 'Discussion.ps1')
. (Join-Path $PSScriptRoot 'DotCollab.ps1')
Export-ModuleMember -Function Invoke-Collaboration,Invoke-Discussion,Invoke-DotCollaboration
