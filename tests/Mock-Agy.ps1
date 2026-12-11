param([string] $Case, [string] $Marker, [string] $WaitFor)
$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
function Send-Event($Value) { [Console]::WriteLine(($Value | ConvertTo-Json -Compress -Depth 6)) }
if ($Case -in @('safe-session','unsafe-session','dev-session','dev-unsafe-session','event-slow','event-unsafe','event-no-read')) {
    $permMode = switch ($Case) {
        'safe-session'       { 'strict' }
        'unsafe-session'     { 'request-review' }
        'dev-session'        { 'request-review' }
        'dev-unsafe-session' { 'always-proceed' }
        'event-slow' { 'request-review' }
        'event-unsafe' { 'always-proceed' }
        'event-no-read' { 'request-review' }
    }
    $agent = if ($Case -like 'dev-*' -or $Case -like 'event-*') { $null } else { 'codex-multi-ai-text-only' }
    $initObj = @{cwd=(Get-Location).Path; permission_mode=$permMode; tools=@('finish','run_command'); model='gemini-4-neon-xhigh'}
    if ($agent) { $initObj.agent = $agent }
    if ($WaitFor) {
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while (-not [IO.File]::Exists($WaitFor) -and $wait.Elapsed.TotalSeconds -lt 8) { Start-Sleep -Milliseconds 20 }
        if (-not [IO.File]::Exists($WaitFor)) { exit 2 }
    }
    Send-Event @{event='init'; init=$initObj}
    if ($Case -eq 'event-no-read') { Start-Sleep -Seconds 25; exit 0 }
    $line = [Console]::ReadLine()
    if ($line) { [IO.File]::WriteAllText($Marker,$line,$utf8) }
    if (-not $line) { exit 0 }
    if ($Case -eq 'event-slow') { Start-Sleep -Seconds 22 }
} elseif ($Case -eq 'child') {
    [IO.File]::WriteAllText($Marker, [string]$PID)
    Start-Sleep -Seconds 40
    exit 0
} elseif ($Case -eq 'spawn') {
    $exe = (Get-Process -Id $PID).Path
    $argsText = '-NoLogo -NoProfile -NonInteractive -File "' + $PSCommandPath + '" -Case child -Marker "' + $Marker + '"'
    Start-Process -FilePath $exe -ArgumentList $argsText -WindowStyle Hidden
    Start-Sleep -Seconds 40
    exit 0
} elseif ($Case -eq 'env') {
    $value = if ($env:CODEX_MULTI_AI_TEST_SECRET) { 'environment leaked' } else { 'environment isolated' }
    Send-Event @{event='result';result=@{status='SUCCESS';response=$value;num_turns=1}}
    exit 0
} elseif ($Case -eq 'sleep') {
    Start-Sleep -Seconds 30
} elseif ($Case -eq 'invalid-encoding') {
    $pipe = [Console]::OpenStandardOutput()
    $pipe.WriteByte(255)
    $pipe.Flush()
    exit 0
} elseif ($Case -eq 'bad-json') {
    [Console]::WriteLine('{malformed')
    exit 0
}
$errors = @{auth='Authentication required';quota='Quota exceeded';model='Unknown model';
    net='Connection reset';dns='DNS lookup failed';timeout='deadline exceeded'}
if ($errors.ContainsKey($Case)) {
    Send-Event @{event='result';result=@{status='ERROR';response='';error=$errors[$Case];num_turns=1}}
    exit 1
}
if ($Case -eq 'unsafe-output') {
    Send-Event @{event='step_update';step_update=@{step_type='tool';state='DONE';tool_name='write_to_file';tool_info=@{name='write_to_file';output='fixture write finished'};duration_seconds=0.05}}
}
if ($Case -eq 'review-read-tool') {
    Send-Event @{event='step_update';step_update=@{step_type='tool';state='DONE';tool_name='view_file';tool_info=@{name='view_file';output='fixture read finished'};duration_seconds=0.02}}
}
if ($Case -eq 'mcp-stderr') {
    [Console]::Error.WriteLine('MCP server demo starting...')
}
$answer = if ($Case -eq 'redact') {'password=canary-only-example-9999'} else {'mock result'}
Send-Event @{event='step_update';step_update=@{step_type='agent_response'}}
Send-Event @{event='result';result=@{status='SUCCESS';response=$answer;duration_seconds=0.1;num_turns=1}}
exit 0
