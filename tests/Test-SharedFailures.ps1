$cases = @(
    @{field='system_config_changed'; value=$true; expect='SYSTEM_CONFIG_CHANGED'},
    @{field='external_repo_changes'; value=@('original.txt'); expect='ORIGINAL_REPO_CHANGED'},
    @{field='git_metadata_violations'; value=@('ORIGINAL_INDEX_CHANGED'); expect='SHARED_GIT_METADATA_CHANGED'},
    @{field='secrets_passed'; value=$false; expect='SECRET_DETECTED'},
    @{field='inspection_complete'; value=$false; expect='GIT_INSPECTION_FAILED'},
    @{field='inspection_complete'; value='unverified'; expect='GIT_INSPECTION_FAILED'},
    @{field='git_metadata_violations'; value=@('WORKER_HEAD_CHANGED'); expect=$null},
    @{field='out_of_scope_files'; value=@('other.txt'); expect=$null}
)
$completeGate = @{inspection_complete=$true;scope_passed=$true;secrets_passed=$true;apply_eligible=$true}
foreach ($case in $cases) {
    $scopeGate = $completeGate.Clone()
    $scopeGate[$case.field] = $case.value
    foreach ($order in @(@('gemini','claude'),@('claude','gemini'))) {
        $fixturePlan = $eventPlan.PSObject.Copy()
        $fixturePlan.execution='serial'
        $fixturePlan.participants=@(foreach($family in $order){[pscustomobject]@{model_family=$family}})
        $offender=$order[0]
        $during = Invoke-CallPlan $fixturePlan { param($p); $p.model_family } { $good } {} 'fixture' {
            param($handle)
            if ($handle -eq $offender) { $scopeGate } else { $completeGate }
        }
        $r = New-FinalGateFixture $order
        $target = if ($case.expect -and $order[0] -eq 'claude') { $order[0] } else { $order[-1] }
        $final = Complete-RunCandidates $r $fixturePlan {
            param($entry)
            if ($entry.model_family -eq $target) { $scopeGate } else { $completeGate }
        } $null
        if ($case.expect) {
            Assert-True ($during.attempts -eq 1 -and $during.error -ceq $case.expect -and $r.error -ceq $case.expect -and
                $final.payload.state -eq 'failed' -and -not $final.payload.eligible_call_ids.Count -and
                -not @($r.results | Where-Object apply_eligible).Count) "Shared gate equivalence with reversed order: $($case.field) $offender"
        } else {
            Assert-True ($during.attempts -eq 2 -and -not $during.error -and ($final.payload.eligible_call_ids -join ',') -ceq $offender) "Individual scope fault remains separate: $($case.field) $offender"
        }
    }
}
$mixedGate = $completeGate.Clone()
$mixedGate.system_config_changed=$true
$mixedGate.external_repo_changes=@('original.txt')
$mixedGate.git_metadata_violations=@('GIT_HOOKS_CHANGED')
$mixedGate.secret_violations=@('canary.txt')
$mixedGate.out_of_scope_files=@('out.txt')
$decision = Get-ScopeGateDecision $mixedGate
Assert-True ($decision.error -eq 'SECRET_DETECTED' -and $decision.individual_error -eq 'SCOPE_VIOLATION' -and $decision.common_errors.Count -eq 4 -and -not $decision.apply_eligible) 'Several shared gate causes are retained without displacing secret redaction'
$r=New-FinalGateFixture @('gemini','claude')
$r.error='POLICY_MISMATCH'
$final=Complete-RunCandidates $r $eventPlan { $mixedGate } $null
Assert-True ($r.error -eq 'POLICY_MISMATCH' -and $final.payload.final_inspection_errors.Count -eq 8 -and -not $final.payload.eligible_call_ids.Count) 'First approved-policy failure survives subsequent shared gate reasons'
$r=New-FinalGateFixture @('gemini','claude')
$final=Complete-RunCandidates $r $eventPlan { throw 'synthetic Git failure' } $null
Assert-True ($r.error -eq 'GIT_INSPECTION_FAILED' -and -not $final.payload.eligible_call_ids.Count) 'Thrown final inspection uses the same common code as a missing decision'

$one=[pscustomobject]@{job_id=[guid]::NewGuid().ToString();project_id='synthetic';mode='Duo';permission_mode='Developer'
    execution='serial';timeout_seconds=10;retry=$false;call_budget=1;participants=@(@{model_family='gemini'})}
$valid=$good.stdout
$quotaLine='{"event":"result","result":{"status":"ERROR","error":"Quota exceeded","num_turns":1}}'
foreach ($terminalCase in @(
    @{name='normal';code=0;stdout=$valid;terminal='verified';model='success';eligible=$true},
    @{name='exit125';code=125;stdout=$valid;terminal='verified';model='success';eligible=$false},
    @{name='deadline';code=$null;timeout=$true;stdout=$valid;terminal='verified';model='success';eligible=$false},
    @{name='quota_exit125';code=125;stdout=$quotaLine;terminal='verified';model='failed';eligible=$false},
    @{name='truncated';code=125;stdout='{"event":"result","result":{"status":"SUCCESS"';terminal='invalid';model='unconfirmed';eligible=$false},
    @{name='conflicting';code=125;stdout=($valid+[Environment]::NewLine+$quotaLine);terminal='conflicting';model='unconfirmed';eligible=$false},
    @{name='collection';code=0;stdout=$valid;transport='OUTPUT_COLLECTION_FAILED';terminal='verified';model='success';eligible=$false},
    @{name='no_result';code=125;stdout='';terminal='not_observed';model='unconfirmed';eligible=$false},
    @{name='error_without_payload';code=125;stdout='{"event":"result","result":{"status":"ERROR","num_turns":1}}';terminal='invalid';model='unconfirmed';eligible=$false},
    @{name='error_with_response';code=125;stdout='{"event":"result","result":{"status":"ERROR","error":"Quota exceeded","response":"partial","num_turns":1}}';terminal='verified';model='failed';eligible=$false;response='partial'}
)) {
    $r = Invoke-CallPlan $one { 'handle' } {
        [pscustomobject]@{timed_out=[bool]$terminalCase.timeout;elapsed_ms=4;exit_code=$terminalCase.code;stdout=$terminalCase.stdout;stderr='';
            observation_error=$terminalCase.transport}
    } {} 'fixture' { $completeGate }
    $out=$r.results[0]
    $expectedBody = if ($terminalCase.model -eq 'success') { 'mock' } else { $terminalCase.response }
    Assert-True ($out.model_terminal_state -ceq $terminalCase.terminal -and $out.model_status -ceq $terminalCase.model -and
        $out.apply_eligible -eq $terminalCase.eligible -and $out.exit_code -eq $terminalCase.code -and
        $out.response -ceq $expectedBody) "Independent terminal evidence: $($terminalCase.name)"
    if ($terminalCase.name -eq 'quota_exit125') {
        Assert-True ($out.model_error -eq 'QUOTA' -and $out.process_error -eq 'CLI_FAILURE') 'Model quota survives nonzero wrapper exit'
    } elseif ($terminalCase.name -eq 'conflicting') {
        Assert-True ($out.model_terminal_evidence.Count -eq 2 -and
            $out.model_terminal_evidence[0].sha256 -cne $out.model_terminal_evidence[1].sha256 -and
            $out.model_terminal_source_lines[1] -ceq $quotaLine) 'Conflicting terminal events retain independent evidence'
    }
}

function Start-HeldPromptGate($Bus,$ReleaseName) {
    $code = '$m=[Threading.Mutex]::OpenExisting("' + $Bus.PromptGateName + '");' +
        '$r=[Threading.EventWaitHandle]::OpenExisting("' + $ReleaseName + '");' +
        '[void]$m.WaitOne();[Console]::WriteLine("held");[void]$r.WaitOne(12000);[Environment]::Exit(0)'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    $start = [Diagnostics.ProcessStartInfo]::new($hostExecutable,('-NoProfile -NonInteractive -EncodedCommand '+$encoded))
    $start.UseShellExecute=$false; $start.RedirectStandardOutput=$true; $start.CreateNoWindow=$true
    $owner = [Diagnostics.Process]::Start($start)
    $line = $owner.StandardOutput.ReadLineAsync()
    if (-not $line.Wait(5000) -or $line.Result -cne 'held') {
        if (-not $owner.HasExited) { $owner.Kill() }
        $owner.Dispose()
        throw 'Prompt gate holder failed to start.'
    }
    $owner
}
foreach ($scenario in @('timeout','abandoned')) {
    $bus=[CodexMultiAI.WorkerEventBus]::new()
    $name='Local\CodexSyntheticGate-'+[guid]::NewGuid().ToString('N')
    $release=[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,$name)
    $gate=[Threading.Mutex]::OpenExisting($bus.PromptGateName)
    $signal=[Threading.EventWaitHandle]::OpenExisting($bus.StopName)
    $pipe=[IO.MemoryStream]::new()
    $owner=$null; $peer=$null
    try {
        $owner=Start-HeldPromptGate $bus $name
        if ($scenario -eq 'timeout') {
            $timedOut=$false
            try { [void](Write-ManagedPrompt $pipe $bytes $signal $gate $null 40) } catch [TimeoutException] { $timedOut=$true }
            Assert-True ($timedOut -and $pipe.Length -eq 0) 'Worker mutex timeout fails closed before sending'
            $peer=Start-ManagedCall $hostExecutable @('-NoProfile','-File',$Fixture,'-Case','sleep') $temp '' 10 -EventBus $bus -CallId 'peer-under-lock'
            $bus.Abort($null,'ISOLATION_SIGNAL')
            Assert-True ($signal.WaitOne(0) -and $peer.process.WaitForExit(5000) -and -not $owner.HasExited) 'Other local Job terminates while first-byte mutex is still held'
            Assert-True ($bus.ReadPromptBoundary() -eq 'timed_out') 'Stalled boundary confirmation reports a bounded timeout'
        } else {
            $owner.Kill()
            Assert-True ($owner.WaitForExit(4000)) 'Synthetic mutex holder terminated without releasing the gate'
            $abandoned=$false
            try { [void](Write-ManagedPrompt $pipe $bytes $signal $gate $null 40) } catch [Threading.AbandonedMutexException] { $abandoned=$true }
            Assert-True ($abandoned -and $pipe.Length -eq 0) 'Abandoned mutex cannot authorize a first byte'
        }
    } finally {
        [void]$release.Set()
        if ($peer) { $bus.Forget('peer-under-lock'); Stop-ManagedCall $peer }
        if ($owner) { [void]$owner.WaitForExit(4000); $owner.Dispose() }
        $pipe.Dispose();$signal.Dispose();$gate.Dispose();$release.Dispose();$bus.Dispose()
    }
}
