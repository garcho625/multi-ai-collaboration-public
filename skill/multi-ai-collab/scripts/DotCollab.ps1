function Assert-RoomCodexMatch {
    param($Expected,$Observed)
    Assert-RoomCodexSelection $Expected
    Assert-RoomCodexSelection $Observed
    if ($Observed.model -cne $Expected.model -or $Observed.effort -cne $Expected.effort) {
        throw 'CODEX_SELECTION_MISMATCH: Verify the actual Codex task model and effort before continuing.'
    }
}

function Assert-RoomCodexSelection {
    param($Selection)
    if ($null -eq $Selection) { throw 'CODEX_SELECTION_UNVERIFIED: Read the actual Codex task model and effort.' }
    Assert-Fields $Selection @('model','effort')
    if ($Selection.model -isnot [string] -or $Selection.effort -isnot [string] -or
        $Selection.model -cnotin @('gpt-6.2-sol','gpt-6.2-astra') -or
        $Selection.effort -cnotin @('low','medium','high')) {
        throw 'CODEX_SELECTION_UNVERIFIED: Select and verify a supported Codex model and effort.'
    }
}

function Assert-DotProjectId {
    param([string] $Id)
    if ($Id -cnotmatch '^[a-z0-9][a-z0-9-]{1,63}$') { throw 'INVALID_PROJECT: Use the registered project identifier.' }
}

function Get-DotProject {
    param([string] $Id,[switch] $RequireAccess)
    Assert-DotProjectId $Id
    $record=Read-LocalRecord (Get-LocalRecordPath 'dot-projects' $Id)
    if ($RequireAccess) {
        $policy=Join-Path $record.root '.codex/multi-ai.json'
        Assert-NoReparseAncestor $policy
        if (-not (Test-Path -LiteralPath $policy -PathType Leaf)) { throw 'PROJECT_UNAVAILABLE: The registered project is inaccessible.' }
        $current=Read-JsonFile $policy
        if ($current.project_id -cne $Id -or $current.enabled -ne $true) {
            throw 'PROJECT_UNAVAILABLE: Dot access requires the matching enabled project.'
        }
    }
    $record
}

function Get-DotPublicProject {
    param($Record)
    $available=$false
    try { $available=[bool](Get-DotProject $Record.project_id -RequireAccess) } catch {}
    [pscustomobject]@{project_id=$Record.project_id;goal=$Record.goal;priority=$Record.priority
        mode=$Record.mode;pc_id=$Record.pc_id;access=$(if ($available) { 'available_locally' } else { 'unavailable' })
        native_connection='unverified'}
}

function Get-DotJobView {
    param($Record,$Project,[string] $Action)
    $state=$Record.state
    $approval_state=$Record.approval_state
    $run=$null
    $messages=@()
    $result=$null
    $status=$null
    $turnFailures=@()
    if ($Record.discussion_id -and $state -eq 'ready') {
        $disc=Invoke-Discussion Status $Record.discussion_id
        $state=$disc.state
        $approval_state=if ($disc.pending) { 'required' } elseif ($disc.active) { 'reserved' } else { 'per_turn' }
        if ($Action -eq 'Messages') {
            foreach ($message in $disc.messages) {
                $text=$null
                if ($Project.share_messages -and $message.shareable -and $disc.settings.approved_input_scope -ceq 'synthetic') {
                    try { Assert-CollabText $message.response; $text=$message.response } catch {}
                }
                $messages+=[pscustomobject]@{message_id=$message.message_id;source=$message.source
                    model_family=$message.model_family;round=$message.round;status=$message.status
                    model_error=$message.model_error;error=$message.error;response=$text}
            }
        }
        if ($Action -eq 'Result' -and $Project.share_results -and $disc.result -and
            $disc.settings.approved_input_scope -ceq 'synthetic' -and -not (Get-CollabContentFinding $disc.result)) {
            $result=$disc.result
        }
        $turnFailures=@($disc.turns | Where-Object { $_.failure } | ForEach-Object {
            [pscustomobject]@{job_id=$_.job_id;round=$_.round;model_family=$_.model_family;failure=$_.failure}
        })
        if ($disc.active) {
            $status=$disc.live_status.state
            if ($state -eq 'running' -and $status -in @('interrupted','unknown','cancel_requested')) { $state=$status }
        }
    } elseif ($Record.plan -and $state -in @('running','cancel_requested','stop_unconfirmed','completed','failed','partial','cancelled')) {
        $path=Join-Path (Join-Path (Join-Path (Get-StateDirectory) 'runs') $Record.plan.job_id) 'events.ndjson'
        Assert-NoReparseAncestor $path
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $journal=Get-RunJournalState $path $Record.plan.job_id
            $status=$journal.state
            if ($journal.stop_unconfirmed) { $state='stop_unconfirmed' }
            elseif ($journal.state -eq 'journal_incomplete') { $state='unknown' }
            elseif ($journal.live_status.state -eq 'finalized' -or $journal.state -in @('interrupted','unknown')) { $state=$journal.state }
        } elseif ($Record.owner -and $state -in @('running','cancel_requested')) {
            $status=(Get-RunOwnerStatus $Record.owner).state
            if ($status -in @('interrupted','unknown')) { $state=$status }
        }
        $run=$Record.summary
        if ($Action -eq 'Result' -and $Project.share_results -and -not (Get-CollabContentFinding $run)) { $result=$run }
    }
    [pscustomobject]@{schema_version=1;project_id=$Record.project_id;request_id=$Record.request_id
        work_id=$Record.work_id;discussion_id=$Record.discussion_id;job_id=$Record.plan.job_id;kind=$Record.kind
        mode=$Record.mode;state=$state;approval_state=$approval_state;local_execution_state=$status
        error=$Record.error;models=@($run.models | Where-Object { $_ } | ForEach-Object { @{model=$_.model;status=$_.status;error=$_.error} })
        messages=$messages;result=$result;turn_failures=$turnFailures;pc_id=$Project.pc_id;native_connection='unverified'}
}

function Start-DotDevelopment {
    param([string] $Path,$Project,[string] $ApprovalPath)
    if (-not $ApprovalPath) { throw 'APPROVAL_REQUIRED: Supply the approved development plan locally.' }
    $approval=Read-JsonFile $ApprovalPath
    $name='Local\CodexMultiAI-'+[guid]::NewGuid().ToString('N')
    $stop=[Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,$name)
    try {
        $launch=Invoke-WithLocalRecordLock $Path {
            $entry=Read-LocalRecord $Path
            if ($entry.state -ne 'awaiting_approval' -or $entry.kind -ne 'development') {
                throw 'WORK_NOT_READY: This request has no unconsumed development plan.'
            }
            Assert-Approval $approval $entry.plan
            $fresh=Invoke-LocalCollaborationRequest Plan $Project.root $entry.request
            Assert-Approval $approval $fresh
            $proc=[Diagnostics.Process]::GetCurrentProcess()
            try { $started=$proc.StartTime.ToUniversalTime().ToFileTimeUtc().ToString() } finally { $proc.Dispose() }
            $entry.owner=[pscustomobject]@{pid=$PID;started_filetime=$started;lease=$name}
            $entry.state='running'; $entry.approval_state='reserved'
            Save-LocalRecord $Path $entry
            $entry
        }
        $run=$null; $failure=$null
        try { $run=Invoke-LocalCollaborationRequest Execute $Project.root $launch.request $null $stop $approval }
        catch { $failure=if ($_.Exception.Message -cmatch '^([A-Z_]+):') { $Matches[1] } else { 'EXECUTION_UNCONFIRMED' } }
        Invoke-WithLocalRecordLock $Path {
            $entry=Read-LocalRecord $Path
            $entry.state=if ($run) { $run.state } elseif ($failure -eq 'USER_CANCELLED') { 'cancelled' }
                elseif ($entry.state -in @('cancel_requested','stop_unconfirmed')) { 'stop_unconfirmed' } else { 'failed' }
            $entry.error=if ($run) { $run.error } else { $failure }
            $entry.summary=[pscustomobject]@{attempts=$run.attempts;models=@(foreach ($call in $run.results) {
                if (-not $call) { continue }
                $text=$null
                if ($call.model_terminal_state -ceq 'verified' -and $entry.request.approved_input_scope -eq 'synthetic') {
                    try { Assert-CollabText $call.response; $text=$call.response } catch {}
                }
                @{model=$call.model_family;status=$call.status;error=$call.model_error;response=$text}
            })}
            Save-LocalRecord $Path $entry
            Get-DotJobView $entry $Project 'Status'
        }
    } finally { $stop.Dispose() }
}

function Invoke-DotCollaboration {
    param([string] $Action,$Data,[string] $LocalProjectRoot,[string] $ApprovalPath)
    if ($Action -ceq 'ListProjects') {
        $root=Split-Path -Parent (Get-LocalRecordPath 'dot-projects' '_')
        $projects=@(if (Test-Path -LiteralPath $root -PathType Container) {
            foreach ($file in Get-ChildItem -LiteralPath $root -Filter '*.json' -File) {
                Get-DotPublicProject (Get-DotProject $file.BaseName)
            }
        })
        return [pscustomobject]@{projects=$projects;native_connection='unverified'}
    }
    Assert-DotProjectId $Data.project_id
    if ($Action -ceq 'RegisterLocal') {
        Assert-Fields $Data @('project_id','goal','priority','pc_id','mode','share_messages','share_results')
        if (-not $LocalProjectRoot -or $Data.pc_id -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]{1,39}$' -or
            $Data.mode -cnotin @('Solo','Duo','Team','Red Team','Auto') -or
            $Data.share_messages -isnot [bool] -or $Data.share_results -isnot [bool]) {
            throw 'INVALID_PROJECT: Local registration requires explicit display and sharing settings.'
        }
        Assert-CollabText $Data.goal 1000
        Assert-Integer $Data.priority 1 100
        $dir=(Get-Item -LiteralPath $LocalProjectRoot -ErrorAction Stop).FullName
        $policy=Join-Path $dir '.codex/multi-ai.json'
        Assert-NoReparseAncestor $policy
        $config=Read-JsonFile $policy
        if ($config.enabled -ne $true -or $config.project_id -cne $Data.project_id) { throw 'INVALID_PROJECT: Register a matching enabled collaboration checkout.' }
        $record=[pscustomobject]@{project_id=$Data.project_id;root=$dir;mode=$Data.mode
            goal=$Data.goal;priority=$Data.priority;pc_id=$Data.pc_id;share_messages=$Data.share_messages;share_results=$Data.share_results}
        $file=Get-LocalRecordPath 'dot-projects' $Data.project_id
        return Invoke-WithLocalRecordLock $file {
            if (Test-Path -LiteralPath $file -PathType Leaf) {
                $registered=Read-LocalRecord $file
                if ($registered.root -ine $dir -or $registered.pc_id -cne $Data.pc_id) {
                    throw 'PROJECT_ID_CONFLICT: This project is already bound to a checkout and PC.'
                }
            }
            Save-LocalRecord $file $record
            Get-DotPublicProject $record
        }
    }
    if ($Action -ceq 'ProjectStatus') {
        Assert-Fields $Data @('project_id')
        $project=Get-DotProject $Data.project_id
        $view=Get-DotPublicProject $project
        $dir=Split-Path -Parent (Get-LocalRecordPath 'dot-work' '_')
        $work=@(if ($view.access -eq 'available_locally' -and (Test-Path -LiteralPath $dir -PathType Container)) {
            foreach ($file in Get-ChildItem -LiteralPath $dir -Filter '*.json' -File) {
                Assert-NoReparseAncestor $file.FullName
                $entry=Read-LocalRecord $file.FullName
                if ($entry.project_id -ceq $project.project_id) { Get-DotJobView $entry $project 'Status' }
            }
        })
        $view | Add-Member -NotePropertyName work -NotePropertyValue $work
        return $view
    }
    $project=if ($Action -ceq 'Cancel') { Get-DotProject $Data.project_id } else { Get-DotProject $Data.project_id -RequireAccess }
    if ($Action -ceq 'SetMode') {
        Assert-Fields $Data @('project_id','mode')
        if ($Data.mode -cnotin @('Solo','Duo','Team','Red Team','Auto')) { throw 'INVALID_MODE: Select a collaboration mode.' }
        $file=Get-LocalRecordPath 'dot-projects' $Data.project_id
        return Invoke-WithLocalRecordLock $file {
            $current=Get-DotProject $Data.project_id -RequireAccess
            $current.mode=$Data.mode
            Save-LocalRecord $file $current
            Get-DotPublicProject $current
        }
    }
    Assert-CollabId $Data.request_id
    $path=Get-LocalRecordPath 'dot-work' $Data.request_id
    if ($Action -ceq 'ExecuteDevelopmentLocal') {
        Assert-Fields $Data @('project_id','request_id')
        $bound=Read-LocalRecord $path
        if ($bound.project_id -cne $project.project_id) { throw 'WORK_NOT_FOUND: No matching project request.' }
        return Start-DotDevelopment $path $project $ApprovalPath
    }
    Invoke-WithLocalRecordLock $path {
        if ($Action -ceq 'Submit') {
            Assert-Fields $Data @('request_id','project_id','kind','topic','goal','mode','style','pc_id','follow_up_to','max_rounds','call_budget','model_selection','codex_selection')
            if ($Data.kind -cnotin @('discussion','development')) { throw 'INVALID_REQUEST: Select discussion or development.' }
            Assert-CollabText $Data.topic 500
            Assert-CollabText $Data.goal 1200
            if ($Data.pc_id -and $Data.pc_id -cne $project.pc_id) { throw 'PC_UNAVAILABLE: This request belongs on another registered PC.' }
            $parent=$null
            if ($Data.follow_up_to) {
                Assert-CollabId $Data.follow_up_to
                if ($Data.follow_up_to -ceq $Data.request_id) { throw 'INVALID_FOLLOW_UP: Select an earlier request.' }
                $parent=Read-LocalRecord (Get-LocalRecordPath 'dot-work' $Data.follow_up_to)
                if ($parent.project_id -cne $Data.project_id) { throw 'INVALID_FOLLOW_UP: The earlier request belongs to a different project.' }
            }
            if ($Data.PSObject.Properties['model_selection']) { Assert-RoomExternalSelection $Data.model_selection }
            if ($Data.PSObject.Properties['codex_selection']) { Assert-RoomCodexSelection $Data.codex_selection }
            foreach ($key in @('model_selection','codex_selection')) {
                if ($parent -and -not $Data.PSObject.Properties[$key] -and $parent.input.PSObject.Properties[$key]) {
                    $Data | Add-Member -NotePropertyName $key -NotePropertyValue $parent.input.$key
                }
            }
            $fingerprintFields=[ordered]@{project_id=$Data.project_id;request_id=$Data.request_id
                kind=$Data.kind;topic=$Data.topic;goal=$Data.goal;mode=$Data.mode;style=$Data.style;pc_id=$Data.pc_id
                follow_up_to=$Data.follow_up_to;max_rounds=$Data.max_rounds;call_budget=$Data.call_budget}
            foreach ($key in @('model_selection','codex_selection')) {
                if ($Data.PSObject.Properties[$key]) { $fingerprintFields[$key]=$Data.$key }
            }
            $fingerprint=Get-TextSha256 ($fingerprintFields | ConvertTo-Json -Depth 6 -Compress)
            if (Test-Path -LiteralPath $path) {
                $previous=Read-LocalRecord $path
                if ($previous.fingerprint -cne $fingerprint) { throw 'REQUEST_CONFLICT: This request ID is already bound to different input.' }
                return Get-DotJobView $previous $project 'Status'
            }
            $mode=if ($Data.mode) { $Data.mode }
                elseif ($parent.plan.mode) { $parent.plan.mode }
                elseif ($parent.discussion_id -and $parent.state -eq 'ready') {
                    (Invoke-Discussion Status $parent.discussion_id).mode
                } elseif ($parent) { $parent.mode } else { $project.mode }
            if ($mode -cnotin @('Solo','Duo','Team','Red Team','Auto')) { throw 'INVALID_MODE: Select a collaboration mode.' }
            if ($Data.kind -eq 'discussion' -and $Data.style -cnotin @('Brainstorm','Debate','Consensus',"Devil's Advocate",'Red Team')) {
                throw 'INVALID_REQUEST: Select a discussion style.'
            }
            if ($null -ne $Data.max_rounds) { Assert-Integer $Data.max_rounds 1 24 }
            if ($null -ne $Data.call_budget) { Assert-Integer $Data.call_budget 0 72 }
            $entry=[pscustomobject]@{request_id=$Data.request_id;project_id=$Data.project_id;fingerprint=$fingerprint
                pc_id=$project.pc_id;work_id=[guid]::NewGuid().ToString();kind=$Data.kind;mode=$mode
                discussion_id=$(if ($Data.kind -eq 'discussion') { [guid]::NewGuid().ToString() })
                input=$Data;request=$null;plan=$null;summary=$null;state='queued';approval_state='not_requested'
                owner=$null;error=$null}
            Save-LocalRecord $path $entry
            return Get-DotJobView $entry $project 'Status'
        }
        $entry=Read-LocalRecord $path
        if ($entry.project_id -cne $project.project_id -or $entry.pc_id -cne $project.pc_id) { throw 'WORK_NOT_FOUND: No matching project request on this PC.' }
        if ($Action -cne 'PrepareLocal' -and $Action -cne 'CompleteLocal') { Assert-Fields $Data @('project_id','request_id') }
        switch -CaseSensitive ($Action) {
            'PrepareLocal' {
                Assert-Fields $Data @('project_id','request_id','permission_mode','participant_tasks','timeout_seconds','observed_codex')
                if ($entry.state -ne 'queued') { throw 'WORK_NOT_READY: Only queued requests can be prepared.' }
                if ($Data.permission_mode -cnotin @('Advisory','Review','Developer')) { throw 'INVALID_REQUEST: Codex must choose the permission mode locally.' }
                $payload=$entry.input
                if ($payload.PSObject.Properties['codex_selection']) {
                    Assert-RoomCodexMatch $payload.codex_selection $Data.observed_codex
                }
                if ($entry.kind -ceq 'discussion') {
                    $options=[ordered]@{project_id=$entry.project_id;topic=$payload.topic;goal=$payload.goal
                        mode=$entry.mode;style=$payload.style;permission_mode=$Data.permission_mode
                        max_rounds=$payload.max_rounds;call_budget=$payload.call_budget;approved_input_scope='synthetic'}
                    if ($payload.PSObject.Properties['model_selection']) { $options.model_selection=$payload.model_selection }
                    if ($payload.PSObject.Properties['codex_selection']) { $options.codex_selection=$payload.codex_selection }
                    if ($Data.participant_tasks) { $options.participant_tasks=$Data.participant_tasks }
                    $discussionPath=Get-LocalRecordPath 'discussions' $entry.discussion_id
                    if (-not (Test-Path -LiteralPath $discussionPath -PathType Leaf)) {
                        [void](Invoke-Discussion Create $entry.discussion_id $project.root ([pscustomobject]$options))
                    }
                    $entry.state='ready'; $entry.approval_state='per_turn'
                } else {
                    $limit=if ($null -ne $payload.call_budget) { $payload.call_budget } else { 2 }
                    Assert-Integer $limit 0 3
                    $request=[ordered]@{schema_version=1;job_id=$entry.work_id;project_id=$entry.project_id
                        mode=$entry.mode;permission_mode=$Data.permission_mode;task_kind='implement';complexity='complex'
                        execution='serial';call_budget=$limit;retry=$false;approved_input_scope='synthetic'
                        input=($payload.topic+[Environment]::NewLine+$payload.goal)}
                    if ($payload.PSObject.Properties['model_selection']) { $request.model_selection=$payload.model_selection }
                    if ($Data.participant_tasks) { $request.participant_tasks=$Data.participant_tasks }
                    if ($Data.PSObject.Properties['timeout_seconds']) { $request.timeout_seconds=$Data.timeout_seconds }
                    $entry.request=[pscustomobject]$request
                    $entry.plan=Invoke-LocalCollaborationRequest Plan $project.root $entry.request
                    if ($entry.plan.mode -eq 'Solo') {
                        $entry.state='codex_ready'; $entry.approval_state='local_codex'
                    } else { $entry.state='awaiting_approval'; $entry.approval_state='required' }
                }
                Save-LocalRecord $path $entry
                return [pscustomobject]@{status=(Get-DotJobView $entry $project 'Status');plan=$entry.plan
                    codex_task=$(if ($entry.state -eq 'codex_ready') { @{topic=$payload.topic;goal=$payload.goal} })}
            }
            'CompleteLocal' {
                Assert-Fields $Data @('project_id','request_id','status','summary')
                if ($entry.state -ne 'codex_ready' -or $Data.status -cnotin @('completed','failed','partial')) {
                    throw 'WORK_NOT_READY: A local Codex work item and actual completion status are required.'
                }
                Assert-CollabText $Data.summary
                $entry.state=$Data.status
                $entry.summary=[pscustomobject]@{source='codex_registered';report=$Data.summary;models=@();attempts=0}
                Save-LocalRecord $path $entry
            }
            'Cancel' {
                if ($entry.discussion_id -and $entry.state -eq 'ready') {
                    $disc=Invoke-Discussion Status $entry.discussion_id
                    if ($disc.state -notin @('completed','cancelled')) { [void](Invoke-Discussion Cancel $entry.discussion_id) }
                } elseif ($entry.state -in @('running','cancel_requested','stop_unconfirmed')) {
                    $current=Get-DotJobView $entry $project Status
                    if ($current.state -notin @('completed','partial','failed','cancelled')) {
                        $entry.state='cancel_requested'
                        Save-LocalRecord $path $entry
                        try {
                            $evt=[Threading.EventWaitHandle]::OpenExisting($entry.owner.lease)
                            try { [void]$evt.Set() } finally { $evt.Dispose() }
                        } catch { $entry.state='stop_unconfirmed'; Save-LocalRecord $path $entry }
                    }
                } elseif ($entry.state -in @('queued','awaiting_approval','codex_ready')) {
                    $entry.state='cancelled'; Save-LocalRecord $path $entry
                }
            }
            { $_ -cin @('Status','Approval','Messages','Result') } {}
            default { throw 'INVALID_ACTION: Unknown Dot management operation.' }
        }
        Get-DotJobView $entry $project $Action
    }
}
