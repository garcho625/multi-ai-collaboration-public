using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace CodexMultiAI
{
    public sealed class WorkerEvent
    {
        public string CallId { get; private set; }
        public string Type { get; private set; }
        public string Code { get; private set; }

        public WorkerEvent(string callId, string type, string code)
        {
            CallId = callId;
            Type = type;
            Code = code;
        }
    }

    public sealed class WorkerEventBus : IDisposable
    {
        private readonly ConcurrentQueue<WorkerEvent> urgent = new ConcurrentQueue<WorkerEvent>();
        private readonly ConcurrentQueue<WorkerEvent> normal = new ConcurrentQueue<WorkerEvent>();
        private readonly SemaphoreSlim available = new SemaphoreSlim(0);
        private readonly ConcurrentDictionary<string, WorkerObservation> workers =
            new ConcurrentDictionary<string, WorkerObservation>();
        private readonly EventWaitHandle stop;
        private readonly Mutex promptGate;
        private readonly object gate = new object();
        private string stopCode;
        private string failureCallId;
        private Task<string> promptBoundary;
        private bool disposed;

        public string StopName { get; private set; }
        public string PromptGateName { get { return StopName + "-input"; } }
        public string FailureCallId { get { lock (gate) { return failureCallId; } } }
        public string StopCode { get { lock (gate) { return stopCode; } } }

        public WorkerEventBus()
        {
            StopName = @"Local\CodexMultiAI-" + Guid.NewGuid().ToString("N");
            stop = new EventWaitHandle(false, EventResetMode.ManualReset, StopName);
            promptGate = new Mutex(false, PromptGateName);
        }

        public RegisteredWaitHandle WatchCancellation(WaitHandle request)
        {
            if (request.WaitOne(0)) Abort(null, "USER_CANCELLED");
            return ThreadPool.RegisterWaitForSingleObject(request,
                (state, timedOut) => Abort(null, "USER_CANCELLED"), null, Timeout.Infinite, true);
        }

        public void Post(WorkerEvent value, bool priority)
        {
            lock (gate)
            {
                if (disposed)
                    return;
                (priority ? urgent : normal).Enqueue(value);
                available.Release();
            }
        }

        public WorkerEvent Take()
        {
            available.Wait();
            return Dequeue();
        }

        public WorkerEvent TryTake()
        {
            return available.Wait(0) ? Dequeue() : null;
        }

        private WorkerEvent Dequeue()
        {
            WorkerEvent value;
            if (urgent.TryDequeue(out value) || normal.TryDequeue(out value))
                return value;
            throw new InvalidOperationException("Event signal without a message.");
        }

        public void Register(string id, WorkerObservation worker)
        {
            lock (gate)
            {
                if (!workers.TryAdd(id, worker))
                    throw new InvalidOperationException("Duplicate worker observation.");
                if (stopCode != null)
                    worker.RequestStop();
            }
        }

        public void Forget(string id)
        {
            WorkerObservation ignored;
            workers.TryRemove(id, out ignored);
        }

        public void Abort(string id, string code)
        {
            lock (gate)
            {
                if (disposed || stopCode != null)
                    return;
                // Close admission immediately, before waiting on a possibly wedged sender.
                // An in-flight start is only fully fenced once the mutex barrier is observed.
                failureCallId = id;
                stopCode = code;
                stop.Set();
                foreach (var worker in workers.Values)
                    worker.RequestStop();
                Post(new WorkerEvent(id, "shared_failure", code), true);
                if (code != "JOB_DISPOSED")
                    promptBoundary = Task.Run(() => ObservePromptBoundary(PromptGateName));
            }
        }

        private static string ObservePromptBoundary(string name)
        {
            try
            {
                using (var boundary = Mutex.OpenExisting(name))
                {
                    bool held = false;
                    try
                    {
                        held = boundary.WaitOne(1000);
                        return held ? "confirmed" : "timed_out";
                    }
                    catch (AbandonedMutexException)
                    {
                        held = true;
                        return "owner_abandoned";
                    }
                    finally { if (held) boundary.ReleaseMutex(); }
                }
            }
            catch (Exception) { return "unverifiable"; }
        }

        public string ReadPromptBoundary()
        {
            Task<string> observation;
            lock (gate) { observation = promptBoundary; }
            if (observation == null)
                return null;
            return observation.Wait(1500) ? observation.Result : "unverifiable";
        }

        public void Dispose()
        {
            Abort(null, "JOB_DISPOSED");
            lock (gate)
            {
                disposed = true;
                stop.Dispose();
                promptGate.Dispose();
                available.Dispose();
            }
        }
    }

    public sealed class WorkerObservation
    {
        private readonly Process process;
        private readonly ProcessJob job;
        private readonly WorkerEventBus bus;
        private readonly string id;
        private readonly string marker;
        private readonly int stdoutLimit;
        private readonly string permissionMode;
        private readonly object stopGate = new object();
        private readonly StringBuilder stdoutBuffer = new StringBuilder();
        private readonly TaskCompletionSource<bool> exited = new TaskCompletionSource<bool>();
        private Task<bool> stopping;
        private readonly Stopwatch elapsed = Stopwatch.StartNew();
        private volatile bool streamFailed;
        private volatile string inputState = "unconfirmed";

        public Task Completion { get; private set; }
        public string Stdout { get; private set; }
        public string Stderr { get; private set; }
        public long ElapsedMs { get; private set; }
        public int? ExitCode { get; private set; }
        public string Error { get; private set; }
        public string InputState { get { return inputState; } }
        public bool TimedOut { get { return job.TimedOut; } }
        public bool ExitedBeforeStop { get; private set; }
        public bool StopRequested { get { lock (stopGate) { return stopping != null; } } }

        public WorkerObservation(Process process, ProcessJob job, WorkerEventBus bus, string id,
            string marker, int stdoutLimit, string permissionMode)
        {
            this.process = process;
            this.job = job;
            this.bus = bus;
            this.id = id;
            this.marker = marker;
            this.stdoutLimit = stdoutLimit;
            this.permissionMode = permissionMode;
        }

        public void Start(int timeoutSeconds)
        {
            process.Exited += OnExit;
            process.EnableRaisingEvents = true;
            if (process.HasExited)
                exited.TrySetResult(true);
            // Publish the process before any pipe callback can publish input or completion.
            bus.Post(new WorkerEvent(id, "worker_started", null), false);
            Completion = Observe(timeoutSeconds);
        }

        private void OnExit(object sender, EventArgs args)
        {
            exited.TrySetResult(true);
        }

        public Task<bool> RequestStop()
        {
            lock (stopGate)
            {
                if (stopping == null)
                {
                    try { ExitedBeforeStop = process.HasExited; }
                    catch (InvalidOperationException) { }
                    stopping = Task.Run(() => job.StopAndConfirm(3000));
                }
                return stopping;
            }
        }

        private async Task<string> Drain(StreamReader reader, int limit, bool diagnostics)
        {
            var result = diagnostics ? new StringBuilder() : stdoutBuffer;
            var line = new StringBuilder();
            // Read bounded chunks so a missing newline cannot cause an unbounded allocation.
            var buffer = new char[2048];
            bool observeLines = diagnostics || permissionMode == "Advisory" || permissionMode == "Review";
            int count;
            try
            {
                while ((count = await reader.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) != 0)
                {
                    lock (result)
                    {
                        if (result.Length < limit + 1)
                            result.Append(buffer, 0, Math.Min(count, limit + 1 - result.Length));
                    }
                    if (!observeLines)
                        continue;
                    for (var i = 0; i < count; i++)
                    {
                        char c = buffer[i];
                        if (c == '\n')
                        {
                            ObserveLine(line.ToString().TrimEnd('\r'), diagnostics);
                            line.Clear();
                        }
                        else if (line.Length < 16384)
                            line.Append(c);
                    }
                }
                if (observeLines && line.Length != 0)
                    ObserveLine(line.ToString(), diagnostics);
            }
            catch (IOException) { streamFailed = true; }
            catch (ObjectDisposedException) { streamFailed = true; }
            catch (DecoderFallbackException) { streamFailed = true; }
            lock (result) { return result.ToString(); }
        }

        private string SnapshotCompleteOutput()
        {
            lock (stdoutBuffer)
            {
                if (stdoutBuffer.Length > stdoutLimit) return stdoutBuffer.ToString();
                int last = stdoutBuffer.Length - 1;
                while (last >= 0 && stdoutBuffer[last] != '\n') last--;
                return stdoutBuffer.ToString(0, last + 1);
            }
        }

        private static readonly Regex ToolEvent = new Regex(
            @"^\s*\{\s*""event""\s*:\s*""step_update""|(?<!\\)""event""\s*:\s*""step_update""");
        private static readonly Regex ToolStep = new Regex(@"(?<!\\)""step_type""\s*:\s*""tool""");
        private static readonly Regex ToolName = new Regex(@"(?<!\\)""tool_name""\s*:\s*""([a-z_]+)""");
        private static readonly Regex ReadTool = new Regex(@"^(view_file|read_file|list_dir|find_by_name|grep_search|finish)$");

        private void ObserveLine(string value, bool diagnostics)
        {
            if (!diagnostics)
            {
                // Early positive detection for documented tool fields; final review still parses JSON.
                if (ToolEvent.IsMatch(value) && ToolStep.IsMatch(value))
                {
                    var name = ToolName.Match(value);
                    if (permissionMode == "Advisory" ||
                        (name.Success && !ReadTool.IsMatch(name.Groups[1].Value)))
                        bus.Abort(id, "ISOLATION_SIGNAL");
                }
                return;
            }
            if (marker != null && value.StartsWith(marker + ":", StringComparison.Ordinal))
            {
                var notification = value.Substring(marker.Length + 1);
                switch (notification)
                {
                    case "input_not_started":
                    case "input_started":
                    case "input_sent":
                    case "input_unconfirmed":
                        inputState = notification.Substring(6);
                        bus.Post(new WorkerEvent(id, "worker_" + notification, null), false);
                        return;
                }
            }
            if (value == marker + ":isolation")
                bus.Abort(id, "ISOLATION_SIGNAL");
            else if (value == marker + ":policy")
                bus.Abort(id, "POLICY_MISMATCH");
            else if (value == marker + ":gate_timeout")
                bus.Abort(id, "PROMPT_GATE_TIMEOUT");
            else if (value == marker + ":gate_abandoned")
                bus.Abort(id, "PROMPT_GATE_ABANDONED");
            else if (value == marker + ":gate_failed")
                bus.Abort(id, "PROMPT_GATE_FAILED");
            else if (Regex.IsMatch(value, @"sandbox.{0,35}(unavailable|failed|unsupported|disabled)",
                RegexOptions.IgnoreCase))
                bus.Abort(id, "ISOLATION_SIGNAL");
        }

        private async Task Observe(int timeoutSeconds)
        {
            try
            {
                var output = Drain(process.StandardOutput, stdoutLimit, false);
                var errors = Drain(process.StandardError, 262144, true);
                if (await Task.WhenAny(exited.Task, Task.Delay(TimeSpan.FromSeconds(timeoutSeconds + 1))).ConfigureAwait(false) != exited.Task)
                {
                    Error = "TIMEOUT";
                    await RequestStop().ConfigureAwait(false);
                }
                else
                {
                    bus.Post(new WorkerEvent(id, "worker_exited", null), false);
                    ExitCode = process.ExitCode;
                }
                var streams = Task.WhenAll(output, errors);
                if (await Task.WhenAny(streams, Task.Delay(2000)).ConfigureAwait(false) != streams)
                {
                    await RequestStop().ConfigureAwait(false);
                    // Retain either stream that actually settled, even when its peer is unavailable.
                    Stdout = output.Status == TaskStatus.RanToCompletion ? output.Result : SnapshotCompleteOutput();
                    if (errors.Status == TaskStatus.RanToCompletion) Stderr = errors.Result;
                    Error = Error ?? "OUTPUT_COLLECTION_FAILED";
                    bus.Post(new WorkerEvent(id, "worker_output_failed", Error), false);
                }
                else
                {
                    var captured = await streams.ConfigureAwait(false);
                    Stdout = captured[0];
                    Stderr = captured[1];
                    if (streamFailed)
                        Error = Error ?? "OUTPUT_COLLECTION_FAILED";
                    bus.Post(new WorkerEvent(id, streamFailed ? "worker_output_failed" : "worker_output_closed", Error), false);
                }
            }
            catch (Exception) { Error = Error ?? "PROCESS_FAILURE"; }
            finally
            {
                ElapsedMs = elapsed.ElapsedMilliseconds;
                process.Exited -= OnExit;
                bus.Post(new WorkerEvent(id, "worker_ready", null), false);
            }
        }
    }
}
