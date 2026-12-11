# The parent assigns this worker to a kill-on-close Job before writing its stdin.
$ErrorActionPreference = 'Stop'
$utf8 = New-Object Text.UTF8Encoding($false, $true)
$reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), $utf8)
$process = $null
$agentFile = $null
$stop = $null
$promptGate = $null
try {
    $line = $reader.ReadLine()
    if ([string]::IsNullOrWhiteSpace($line)) { exit 125 }
    $spec = ConvertFrom-Json -InputObject $line
    if ($spec.stop_name -is [string] -and $spec.stop_name) {
        $stop = [Threading.EventWaitHandle]::OpenExisting([string]$spec.stop_name)
        try { $promptGate = [Threading.Mutex]::OpenExisting([string]$spec.prompt_gate_name) }
        catch {
            [Console]::Error.WriteLine($spec.worker_marker + ':gate_failed')
            exit 125
        }
        . (Join-Path $PSScriptRoot 'Process.ps1')
        if ($stop.WaitOne(0)) { exit 125 }
    }
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $spec.executable
    $start.Arguments = $spec.arguments
    $start.WorkingDirectory = $spec.directory
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    if ($spec.session_check -and $spec.session_check.agent_sha256) {
        try {
            $agentPath = Join-Path $spec.directory '.agents/agents/codex-multi-ai-text-only.md'
            $agentFile = [IO.File]::Open($agentPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actual = ([BitConverter]::ToString($sha.ComputeHash($agentFile))).Replace('-', '') }
            finally { $sha.Dispose() }
            if ($actual -ine $spec.session_check.agent_sha256) { throw 'Agent definition mismatch.' }
        } catch {
            if ($spec.worker_marker) { [Console]::Error.WriteLine($spec.worker_marker + ':policy') }
            [Console]::Error.WriteLine('CODEX_MULTI_AI_POLICY_MISMATCH')
            exit 126
        }
    }
    if ($stop -and $stop.WaitOne(0)) { exit 125 }
    $process = [Diagnostics.Process]::Start($start)
    $errors = $process.StandardError.BaseStream.CopyToAsync([Console]::OpenStandardError())
    $output = $null
    $stdout = [Console]::OpenStandardOutput()
    if ($null -ne $spec.session_check) {
        . (Join-Path $PSScriptRoot 'Isolation.ps1')
        $permMode = if ($spec.session_check.PSObject.Properties['permission_mode'] -and $spec.session_check.permission_mode) {
            [string]$spec.session_check.permission_mode
        } else { 'Advisory' }
        # The streaming CLI emits init before receiving any user message.
        # Read only the handshake bytes, leaving the rest of the stream for live forwarding.
        $stream = $process.StandardOutput.BaseStream
        $headerBytes = [Collections.Generic.List[byte]]::new()
        while ($headerBytes.Count -lt 65536) {
            $value = $stream.ReadByte()
            if ($value -lt 0 -or $value -eq 10) { break }
            $headerBytes.Add([byte]$value)
        }
        $first = if ($value -eq 10) { $utf8.GetString($headerBytes.ToArray()).TrimEnd([char]13) }
        $init = Get-SessionInit $first $spec.directory $spec.session_check.slug $spec.session_check.name $permMode
        $toolsOk = ($permMode -ne 'Advisory') -or ($null -ne $init -and 'finish' -cin $init.tools)
        if ($null -eq $init -or -not $toolsOk) {
            $process.StandardInput.Close()
            if ($spec.worker_marker) { [Console]::Error.WriteLine($spec.worker_marker + ':isolation') }
            [Console]::Error.WriteLine('CODEX_MULTI_AI_ISOLATION_REJECTED')
            exit 126
        }
        $header = $utf8.GetBytes($first + [Environment]::NewLine)
        $stdout.Write($header, 0, $header.Length)
        $output = $stream.CopyToAsync($stdout)
    } else {
        $output = $process.StandardOutput.BaseStream.CopyToAsync($stdout)
    }
    try {
        if ($null -ne $spec.input) {
            $bytes = $utf8.GetBytes([string]$spec.input)
            if ($promptGate) {
                $sent = Write-ManagedPrompt $process.StandardInput.BaseStream $bytes $stop $promptGate {
                    [Console]::Error.WriteLine($spec.worker_marker + ':input_started')
                }
                if (-not $sent) {
                    [Console]::Error.WriteLine($spec.worker_marker + ':input_not_started')
                    exit 125
                }
                [Console]::Error.WriteLine($spec.worker_marker + ':input_sent')
            } else {
                $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            }
        }
    } catch [TimeoutException] {
        [Console]::Error.WriteLine($spec.worker_marker + ':gate_timeout')
        exit 125
    } catch [Threading.AbandonedMutexException] {
        [Console]::Error.WriteLine($spec.worker_marker + ':gate_abandoned')
        exit 125
    } catch [InvalidOperationException] {
        if ($_.Exception.Message -cne 'PROMPT_GATE_ACQUIRE_FAILED') { throw }
        [Console]::Error.WriteLine($spec.worker_marker + ':gate_failed')
        exit 125
    } catch [IO.IOException] {
        if ($spec.worker_marker) { [Console]::Error.WriteLine($spec.worker_marker + ':input_unconfirmed') }
        # An early CLI exit is represented by its stderr and exit code.
    } finally {
        $process.StandardInput.Close()
    }
    $process.WaitForExit()
    [void]$output.GetAwaiter().GetResult()
    [void]$errors.GetAwaiter().GetResult()
    exit $process.ExitCode
} catch {
    [Console]::Error.WriteLine(('CODEX_MULTI_AI_WORKER_FAILURE {0} at line {1}' -f $_.Exception.GetType().Name,$_.InvocationInfo.ScriptLineNumber))
    exit 125
} finally {
    if ($null -ne $process) { $process.Dispose() }
    if ($null -ne $agentFile) { $agentFile.Dispose() }
    if ($null -ne $promptGate) { $promptGate.Dispose() }
    if ($null -ne $stop) { $stop.Dispose() }
    $reader.Dispose()
}
