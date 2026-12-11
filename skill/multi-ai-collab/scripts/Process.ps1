$script:Utf8 = New-Object Text.UTF8Encoding($false, $true)

function ConvertTo-WindowsArguments {
    param([string[]] $Values)
    # Quote arguments for Windows CommandLineToArgvW, including backslashes at the end.
    $encoded = foreach ($value in $Values) {
        $escaped = [regex]::Replace($value, '(\\*)"', '$1$1\"')
        $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        '"' + $escaped + '"'
    }
    $encoded -join ' '
}

function Initialize-WorkerEvents {
    if (-not ('CodexMultiAI.WorkerEventBus' -as [type])) {
        Add-Type -Path @((Join-Path $PSScriptRoot 'ProcessJob.cs'), (Join-Path $PSScriptRoot 'WorkerEvents.cs'))
    }
}

function Write-ManagedPrompt {
    param($Pipe, [byte[]] $Bytes, $Stop, $PromptGate, [scriptblock] $OnStarted, [int] $GateTimeoutMs = 1000)
    if (-not $Bytes.Length) { return $true }
    if (-not $PromptGate) {
        $Pipe.Write($Bytes,0,$Bytes.Length)
        return $true
    }
    # This is the first write by the only writer to a fresh child stdin pipe.
    # Flush one byte under the shared mutex so Abort and actual transfer start are ordered.
    try { $acquired = $PromptGate.WaitOne($GateTimeoutMs) }
    catch [Threading.AbandonedMutexException] {
        $PromptGate.ReleaseMutex()
        throw
    } catch {
        throw [InvalidOperationException]::new('PROMPT_GATE_ACQUIRE_FAILED', $_.Exception)
    }
    if (-not $acquired) { throw [TimeoutException]::new('The prompt start mutex could not be acquired in time.') }
    try {
        if ($Stop.WaitOne(0)) { return $false }
        $Pipe.Write($Bytes,0,1)
        $Pipe.Flush()
    } finally { $PromptGate.ReleaseMutex() }
    if ($OnStarted) { & $OnStarted }
    # Remainder may block on pipe capacity. A Job stop can close either end independently.
    if ($Stop.WaitOne(0)) { throw [IO.IOException]::new('Prompt transfer was interrupted after its first byte.') }
    if ($Bytes.Length -gt 1) { $Pipe.Write($Bytes,1,$Bytes.Length - 1); $Pipe.Flush() }
    $true
}

function Start-ManagedCall {
    param([string] $Executable, [string[]] $Arguments, [string] $Directory, [string] $InputText,
        [int] $TimeoutSeconds, [hashtable] $TestEnvironment = @{}, $SessionCheck,
        [string] $TempDirectory = $null, [bool] $InheritDevPath = $false, $EventBus, [string] $CallId)
    Initialize-WorkerEvents
    $start = New-Object Diagnostics.ProcessStartInfo
    $hostName = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' }
    $start.FileName = Join-Path $PSHOME $hostName
    $start.Arguments = ConvertTo-WindowsArguments @('-NoLogo', '-NoProfile', '-NonInteractive',
        '-File', (Join-Path $PSScriptRoot 'Invoke-AgyWorker.ps1'))
    $start.WorkingDirectory = $Directory
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $script:Utf8
    $start.StandardErrorEncoding = $script:Utf8
    $start.EnvironmentVariables.Clear()
    $allowedEnv = @('SystemRoot','WINDIR','ComSpec','USERPROFILE','APPDATA','LOCALAPPDATA',
        'HOMEDRIVE','HOMEPATH','ProgramData','ProgramFiles','ProgramFiles(x86)','ProgramW6432',
        'OS','PROCESSOR_ARCHITECTURE','NUMBER_OF_PROCESSORS','SystemDrive','PATHEXT')
    foreach ($key in $allowedEnv) {
        $value = [Environment]::GetEnvironmentVariable($key)
        if ($value) { $start.EnvironmentVariables[$key] = $value }
    }
    if ($InheritDevPath) {
        $parentPath = [Environment]::GetEnvironmentVariable('Path')
        $start.EnvironmentVariables['Path'] = if ($parentPath) { $parentPath } else { Join-Path $env:SystemRoot 'System32' }
        $start.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    } else {
        $start.EnvironmentVariables['Path'] = Join-Path $env:SystemRoot 'System32'
    }
    $effectiveTemp = if ($TempDirectory) { $TempDirectory } else { $Directory }
    $start.EnvironmentVariables['TEMP'] = $effectiveTemp
    $start.EnvironmentVariables['TMP'] = $effectiveTemp
    foreach ($key in $TestEnvironment.Keys) { $start.EnvironmentVariables[$key] = $TestEnvironment[$key] }
    if ($EventBus -and $EventBus.StopCode) { throw 'JOB_ABORTED: The job is no longer accepting workers.' }
    $process = [Diagnostics.Process]::Start($start)
    $job = $null
    try {
        $job = [CodexMultiAI.ProcessJob]::new($process, $TimeoutSeconds)
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $observer = $null
        $workerMarker = $null
        $stopName = $null
        $promptGateName = $null
        if ($EventBus) {
            $stopName = $EventBus.StopName
            $promptGateName = $EventBus.PromptGateName
            $workerMarker = 'CODEX_WORKER_' + [guid]::NewGuid().ToString('N')
            $outputLimit = if ($SessionCheck.permission_mode -eq 'Developer') { 4194304 } else { 1048576 }
            $observer = [CodexMultiAI.WorkerObservation]::new($process,$job,$EventBus,$CallId,$workerMarker,$outputLimit,$SessionCheck.permission_mode)
            $EventBus.Register($CallId,$observer)
            $observer.Start($TimeoutSeconds)
        } else {
            $output = $process.StandardOutput.ReadToEndAsync()
            $errors = $process.StandardError.ReadToEndAsync()
        }
        $spec = @{
            executable = $Executable
            arguments = ConvertTo-WindowsArguments $Arguments
            directory = $Directory
            input = $InputText
            session_check = $SessionCheck
            stop_name = $stopName
            prompt_gate_name = $promptGateName
            worker_marker = $workerMarker
        } | ConvertTo-Json -Depth 6 -Compress
        $bytes = $script:Utf8.GetBytes($spec + [Environment]::NewLine)
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.Close()
        [pscustomobject]@{
            process = $process; job = $job; timer = $timer; timeout = $TimeoutSeconds
            output = $output; errors = $errors; observer = $observer; directory = $Directory; temp_directory = $effectiveTemp
        }
    } catch {
        if ($EventBus) { $EventBus.Forget($CallId) }
        if ($null -ne $job) { $job.Dispose() }
        if (-not $process.HasExited) { $process.Kill() }
        [void]$process.WaitForExit(3000)
        $process.Dispose()
        throw
    }
}

function Stop-ManagedCall {
    param($Call)
    $Call.job.Dispose()
    try { [void] $Call.process.WaitForExit(3000) } finally { $Call.process.Dispose() }
}

function Read-ManagedCall {
    param($Call)
    if ($Call.observer) {
        $observation = $Call.observer
        $observation.Completion.GetAwaiter().GetResult()
        return [pscustomobject]@{
            timed_out = $observation.TimedOut -or $observation.Error -eq 'TIMEOUT'
            elapsed_ms = $observation.ElapsedMs
            exit_code = $observation.ExitCode
            stdout = [string]$observation.Stdout
            stderr = [string]$observation.Stderr
            observation_error = $observation.Error
        }
    }
    while (-not $Call.process.WaitForExit(100)) {
        if ($Call.job.TimedOut -or $Call.timer.Elapsed.TotalSeconds -ge ($Call.timeout + 1)) {
            $Call.job.Dispose()
            [void]$Call.process.WaitForExit(3000)
            return [pscustomobject]@{
                timed_out = $true; elapsed_ms = $Call.timer.ElapsedMilliseconds
                exit_code = $null; stdout = ''; stderr = ''
            }
        }
    }
    # Close the job even if a child kept the inherited pipe handles open.
    $Call.job.Dispose()
    $Call.timer.Stop()
    $elapsed = [long]($Call.process.ExitTime - $Call.process.StartTime).TotalMilliseconds
    if ($Call.job.TimedOut) {
        return [pscustomobject]@{ timed_out=$true; elapsed_ms=$elapsed; exit_code=$null; stdout=''; stderr='' }
    }
    [pscustomobject]@{
        timed_out = $false; elapsed_ms = $elapsed
        exit_code = $Call.process.ExitCode
        stdout = $Call.output.GetAwaiter().GetResult()
        stderr = $Call.errors.GetAwaiter().GetResult()
    }
}
