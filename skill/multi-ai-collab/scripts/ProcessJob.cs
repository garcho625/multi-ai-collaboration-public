using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace CodexMultiAI
{
    public sealed class ProcessJob : IDisposable
    {
        private readonly SafeFileHandle job;
        private readonly Timer deadline;
        private readonly object gate = new object();
        private bool disposed;
        private volatile bool timedOut;

        public bool TimedOut { get { return timedOut; } }

        [StructLayout(LayoutKind.Sequential)]
        private struct BasicLimits
        {
            public long ProcessTime, JobTime;
            public uint Flags;
            public UIntPtr MinimumWorkingSet, MaximumWorkingSet;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint Priority, SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct IoCounters
        {
            public ulong Reads, Writes, Other, ReadBytes, WriteBytes, OtherBytes;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ExtendedLimits
        {
            public BasicLimits Basic;
            public IoCounters Io;
            public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern SafeFileHandle CreateJobObject(IntPtr attributes, string name);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(
            SafeFileHandle job, int informationClass, ref ExtendedLimits limits, uint size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(SafeFileHandle job, IntPtr process);

        [StructLayout(LayoutKind.Sequential)]
        private struct Accounting
        {
            public long User, Kernel, PeriodUser, PeriodKernel;
            public uint PageFaults, TotalProcesses, ActiveProcesses, TerminatedProcesses;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool TerminateJobObject(SafeFileHandle job, uint exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool QueryInformationJobObject(SafeFileHandle job, int kind,
            out Accounting accounting, uint size, IntPtr returned);

        public bool StopAndConfirm(int timeoutMilliseconds)
        {
            lock (gate)
            {
                if (disposed || job.IsClosed || !TerminateJobObject(job, 125))
                    return false;
                var wait = Stopwatch.StartNew();
                do
                {
                    Accounting accounting;
                    if (!QueryInformationJobObject(job, 1, out accounting,
                        (uint)Marshal.SizeOf(typeof(Accounting)), IntPtr.Zero))
                        return false;
                    if (accounting.ActiveProcesses == 0)
                        return true;
                    Thread.Sleep(25);
                } while (wait.ElapsedMilliseconds < timeoutMilliseconds);
                return false;
            }
        }

        public ProcessJob(Process process, int timeoutSeconds)
        {
            job = CreateJobObject(IntPtr.Zero, null);
            if (job.IsInvalid)
                throw new Win32Exception();

            var limits = new ExtendedLimits();
            // KILL_ON_JOB_CLOSE, with no breakaway flags.
            limits.Basic.Flags = 0x2000;
            if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits))) ||
                !AssignProcessToJobObject(job, process.Handle))
            {
                var error = new Win32Exception();
                job.Dispose();
                throw error;
            }

            deadline = new Timer(delegate
            {
                lock (gate)
                {
                    if (disposed || process.HasExited)
                        return;
                    timedOut = true;
                    job.Dispose();
                }
            }, null, TimeSpan.FromSeconds(timeoutSeconds), Timeout.InfiniteTimeSpan);
        }

        public void Dispose()
        {
            lock (gate)
            {
                if (disposed)
                    return;
                disposed = true;
                deadline.Dispose();
                job.Dispose();
            }
        }
    }
}
