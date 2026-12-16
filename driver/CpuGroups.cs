using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace ComsolCli
{
    public sealed class CpuGroup
    {
        public ushort Id;
        public int Count;
        public ulong Mask;
        public double Idle; // Equivalent number of idle logical processors over the sample.
    }

    public static class CpuGroups
    {
        const int JobGroupInformation = 11;
        const int JobGroupInformationEx = 14;
        [StructLayout(LayoutKind.Sequential)]
        internal struct Affinity
        {
            public UIntPtr Mask;
            public ushort Group, Reserved1, Reserved2, Reserved3;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct CpuNumber { public ushort Group; public byte Number, Reserved; }
        [StructLayout(LayoutKind.Sequential)]
        struct Startup
        {
            public int Size;
            public IntPtr Reserved, Desktop, Title;
            public int X, Y, Width, Height, Cols, Rows, Fill, Flags;
            public short Show, ReservedBytes;
            public IntPtr ReservedData, Input, Output, Error;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct StartupEx { public Startup Basic; public IntPtr Attributes; }
        [StructLayout(LayoutKind.Sequential)]
        struct ProcessInfo { public IntPtr Process, Thread; public int Pid, Tid; }

        [DllImport("kernel32", SetLastError=true)] static extern bool GetLogicalProcessorInformationEx(int relation, IntPtr data, ref int length);
        [DllImport("kernel32")] public static extern ushort GetActiveProcessorGroupCount();
        [DllImport("kernel32")] public static extern uint GetActiveProcessorCount(ushort group);
        [DllImport("kernel32")] static extern IntPtr GetCurrentThread();
        [DllImport("kernel32", SetLastError=true)] static extern bool SetThreadGroupAffinity(IntPtr thread, ref Affinity value, IntPtr previous);
        [DllImport("kernel32", SetLastError=true)] static extern bool GetSystemTimes(out long idle, out long kernel, out long user);
        [DllImport("kernel32")] static extern void GetCurrentProcessorNumberEx(out CpuNumber number);
        [DllImport("kernel32", SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job, int kind, [Out] Affinity[] data, int size, out int written);
        [DllImport("kernel32", SetLastError=true)] static extern SafeFileHandle CreateJobObject(IntPtr security, string name);
        [DllImport("kernel32", SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job, int kind, ref Affinity data, int size);
        [DllImport("kernel32", EntryPoint="SetInformationJobObject", SetLastError=true)]
        static extern bool SetJobGroups(IntPtr job, int kind, ref ushort group, int size);
        [DllImport("kernel32", SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool CreateProcess(string exe, StringBuilder command, IntPtr ps, IntPtr ts, bool inherit, uint flags, IntPtr env, string dir, ref StartupEx startup, out ProcessInfo pi);
        [DllImport("kernel32", SetLastError=true)] static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
        [DllImport("kernel32", SetLastError=true)] static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr key, IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);
        [DllImport("kernel32")] static extern void DeleteProcThreadAttributeList(IntPtr list);
        [DllImport("kernel32", SetLastError=true)] static extern uint ResumeThread(IntPtr thread);
        [DllImport("kernel32")] static extern bool TerminateProcess(IntPtr process, uint exitCode);
        [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);

        static CpuGroup[] detected;
        // Only immutable topology belongs in local state. Never persist a load sample.
        public static void Configure(string file, bool refresh)
        {
            if (!refresh && detected != null) return;
            if (!refresh && File.Exists(file)) {
                try {
                    string[] lines = File.ReadAllLines(file);
                    if (lines.Length < 2 || lines[0] != "v1 " + Environment.MachineName)
                        throw new InvalidDataException();
                    var cached = new CpuGroup[lines.Length - 1];
                    for (int i = 0; i < cached.Length; i++) {
                        string[] fields = lines[i + 1].Split(' ');
                        int size, id;
                        ulong mask;
                        if (fields.Length != 3 || !int.TryParse(fields[0], out id) || id != i ||
                            !int.TryParse(fields[1], out size) || size < 1 ||
                            !ulong.TryParse(fields[2], System.Globalization.NumberStyles.HexNumber,
                                System.Globalization.CultureInfo.InvariantCulture, out mask))
                            throw new InvalidDataException();
                        int bits = 0;
                        for (ulong m = mask; m != 0; m &= m - 1) bits++;
                        if (bits != size) throw new InvalidDataException();
                        cached[i] = new CpuGroup { Id = checked((ushort)i), Count = size, Mask = mask };
                    }
                    detected = cached;
                    return;
                } catch (InvalidDataException) { }
            }
            detected = Detect();
            var data = new StringBuilder().AppendLine("v1 " + Environment.MachineName);
            foreach (var g in detected) data.AppendLine(g.Id + " " + g.Count + " " + g.Mask.ToString("X16"));
            Directory.CreateDirectory(Path.GetDirectoryName(file));
            string tmp = file + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try {
                File.WriteAllText(tmp, data.ToString());
                if (File.Exists(file)) File.Replace(tmp, file, null);
                else {
                    try { File.Move(tmp, file); }
                    catch (IOException) { if (!File.Exists(file)) throw; }
                }
            } finally { File.Delete(tmp); }
        }

        public static CpuGroup[] Topology()
        {
            if (detected == null) detected = Detect();
            return Array.ConvertAll(detected, g => new CpuGroup { Id=g.Id, Count=g.Count, Mask=g.Mask });
        }

        static CpuGroup[] Detect()
        {
            if (IntPtr.Size != 8) throw new PlatformNotSupportedException("Use 64-bit PowerShell");
            const int relationGroup = 4;
            int length = 0;
            GetLogicalProcessorInformationEx(relationGroup, IntPtr.Zero, ref length);
            if (length < 32) throw new Win32Exception();
            IntPtr buffer = Marshal.AllocHGlobal(length);
            try {
                if (!GetLogicalProcessorInformationEx(relationGroup, buffer, ref length)) throw new Win32Exception();
                // Header + GROUP_RELATIONSHIP prefix = 32 bytes; PROCESSOR_GROUP_INFO on Win64 = 48.
                int count = (ushort)Marshal.ReadInt16(buffer, 10);
                if (count < 1 || 32 + 48 * count > length) throw new InvalidDataException("Invalid group topology");
                var groups = new CpuGroup[count];
                for (ushort g = 0; g < count; g++) {
                    int offset = 32 + 48 * g;
                    groups[g] = new CpuGroup { Id=g, Count=Marshal.ReadByte(buffer, offset+1),
                        Mask=unchecked((ulong)Marshal.ReadInt64(buffer, offset+40)) };
                }
                return groups;
            } finally { Marshal.FreeHGlobal(buffer); }
        }

        struct Times { public long Idle, Kernel, User; }
        static Times ReadTimes(CpuGroup group)
        {
            CpuNumber cpu;
            GetCurrentProcessorNumberEx(out cpu);
            if (cpu.Group != group.Id || (group.Mask & (1UL << cpu.Number)) == 0)
                throw new InvalidDataException("Unexpected sampler location for G" + group.Id);
            Times t;
            if (!GetSystemTimes(out t.Idle, out t.Kernel, out t.User)) throw new Win32Exception();
            return t;
        }

        public static CpuGroup[] Sample()
        {
            return Sample(null);
        }

        public static CpuGroup[] Sample(WaitHandle cancel)
        {
            var groups = Topology();
            var errors = new Exception[groups.Length];
            var clock = Stopwatch.StartNew();
            // Stay in the same group for both readings. No affinity change on the
            // controller, console or worker threads. Group intervals overlap.
            var readers = Array.ConvertAll(groups, group => new Thread(delegate() {
                try {
                    var affinity = new Affinity { Group=group.Id, Mask=new UIntPtr(group.Mask) };
                    if (!SetThreadGroupAffinity(GetCurrentThread(), ref affinity, IntPtr.Zero)) throw new Win32Exception();
                    var first = ReadTimes(group);
                    if (cancel == null) Thread.Sleep(2000);
                    else if (cancel.WaitOne(1000)) return;
                    var last = ReadTimes(group);
                    long total = last.Kernel-first.Kernel + last.User-first.User;
                    long idle = last.Idle-first.Idle;
                    if (total <= 0 || idle < 0 || idle > total)
                        throw new InvalidDataException("Invalid CPU time delta for G" + group.Id);
                    group.Idle = group.Count * (idle/(double)total);
                } catch (Exception e) { errors[group.Id] = e; }
            }) { IsBackground = true });
            foreach (var reader in readers) reader.Start();
            foreach (var reader in readers) reader.Join();
            if (cancel != null && cancel.WaitOne(0)) return null;
            foreach (var error in errors) if (error != null) throw error;
            if (cancel != null && clock.ElapsedMilliseconds > 4000) return null;
            return groups;
        }

        // The suspended worker joins its own job before any user code (or child process) runs.
        // Without KILL_ON_JOB_CLOSE the worker tree survives closing the CLI.
        public static Process Start(CpuGroup group, string exe, string args, string dir, string output, string error)
        {
            using (var job = NewJob())
                return StartWorker(job, group, exe, args, dir, output, error);
        }

        // Self-checks own a separate job per attempt. Closing its last handle also
        // releases the recorder's descendants if a probe stalls or the console closes.
        [StructLayout(LayoutKind.Sequential)]
        struct BasicLimits {
            public long ProcessTime, JobTime;
            public uint Flags;
            public UIntPtr MinWorkingSet, MaxWorkingSet;
            public uint ActiveProcesses;
            public UIntPtr Affinity;
            public uint Priority, Scheduling;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct ExtendedLimits {
            public BasicLimits Basic;
            public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
            public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
        }
        [DllImport("kernel32", EntryPoint="SetInformationJobObject", SetLastError=true)]
        static extern bool SetJobLimits(SafeFileHandle job, int kind, ref ExtendedLimits limits, int size);

        public sealed class ProbeRun : IDisposable
        {
            readonly SafeFileHandle job;
            public Process Worker { get; private set; }
            internal ProbeRun(SafeFileHandle job, Process worker) { this.job = job; Worker = worker; }
            public void Dispose() { job.Dispose(); Worker.Dispose(); }
        }

        static SafeFileHandle NewJob()
        {
            var job = CreateJobObject(IntPtr.Zero, null);
            if (job.IsInvalid) throw new Win32Exception();
            return job;
        }

        public static ProbeRun StartProbe(CpuGroup group, string exe, string args, string dir, string output, string error)
        {
            var job = NewJob();
            try {
                var limits = new ExtendedLimits();
                limits.Basic.Flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
                if (!SetJobLimits(job, 9, ref limits, Marshal.SizeOf(typeof(ExtendedLimits)))) throw new Win32Exception();
                return new ProbeRun(job, StartWorker(job, group, exe, args, dir, output, error));
            } catch {
                job.Dispose();
                throw;
            }
        }

        static Process StartWorker(SafeFileHandle owner, CpuGroup group, string exe, string args, string dir, string output, string error)
        {
            var startup = new StartupEx();
            startup.Basic.Size = Marshal.SizeOf(typeof(Startup));
            IntPtr list = IntPtr.Zero, handles = IntPtr.Zero;
            var affinity = new Affinity { Group=group.Id, Mask=new UIntPtr(group.Mask) };
            IntPtr job = owner.DangerousGetHandle();
            ProcessInfo pi = new ProcessInfo();
            FileStream stdout = null, stderr = null;
            SafeFileHandle stdin = null;
            Process worker = null;
            try {
                ushort selected = group.Id;
                if (!SetJobGroups(job, JobGroupInformation, ref selected, sizeof(ushort))) throw new Win32Exception();
                if (!SetInformationJobObject(job, JobGroupInformationEx, ref affinity, Marshal.SizeOf(typeof(Affinity)))) throw new Win32Exception();
                bool redirect = !String.IsNullOrEmpty(output);
                uint flags = 0x08000004; // CREATE_NO_WINDOW | CREATE_SUSPENDED
                if (redirect) {
                    const FileShare share = FileShare.ReadWrite | FileShare.Delete | FileShare.Inheritable;
                    stdout = new FileStream(output, FileMode.Create, FileAccess.Write, share);
                    stderr = new FileStream(error, FileMode.Create, FileAccess.Write, share);
                    // An empty, inheritable pipe would also work. NUL provides immediate EOF.
                    stdin = OpenNull();
                    startup.Basic.Flags = 0x100;
                    startup.Basic.Input = stdin.DangerousGetHandle();
                    startup.Basic.Output = stdout.SafeFileHandle.DangerousGetHandle();
                    startup.Basic.Error = stderr.SafeFileHandle.DangerousGetHandle();
                    // Whitelist only the three standard handles. No queue locks or other workers' logs.
                    IntPtr size = IntPtr.Zero;
                    InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
                    list = Marshal.AllocHGlobal(size);
                    if (!InitializeProcThreadAttributeList(list, 1, 0, ref size)) throw new Win32Exception();
                    startup.Attributes = list;
                    handles = Marshal.AllocHGlobal(3 * IntPtr.Size);
                    Marshal.Copy(new[] { startup.Basic.Input, startup.Basic.Output, startup.Basic.Error }, 0, handles, 3);
                    if (!UpdateProcThreadAttribute(list, 0, (IntPtr)0x20002, handles, (IntPtr)(3 * IntPtr.Size), IntPtr.Zero, IntPtr.Zero)) throw new Win32Exception();
                    startup.Basic.Size = Marshal.SizeOf(typeof(StartupEx));
                    flags |= 0x80000; // EXTENDED_STARTUPINFO_PRESENT
                }
                var command = new StringBuilder("\"" + exe + "\" " + args);
                if (!CreateProcess(exe, command, IntPtr.Zero, IntPtr.Zero, redirect, flags, IntPtr.Zero, dir, ref startup, out pi)) throw new Win32Exception();
                if (!AssignProcessToJobObject(job, pi.Process)) throw new Win32Exception();
                VerifyJobAffinity(job, group.Id, group.Mask);
                worker = Process.GetProcessById(pi.Pid);
                GC.KeepAlive(worker.Handle); // Own a handle even if a short-lived worker exits immediately.
                if (ResumeThread(pi.Thread) == UInt32.MaxValue) throw new Win32Exception();
                return worker;
            } catch {
                if (pi.Process != IntPtr.Zero) TerminateProcess(pi.Process, 1);
                if (worker != null) worker.Dispose();
                throw;
            } finally {
                if (pi.Process != IntPtr.Zero) CloseHandle(pi.Process);
                if (pi.Thread != IntPtr.Zero) CloseHandle(pi.Thread);
                GC.KeepAlive(owner);
                if (startup.Attributes != IntPtr.Zero) DeleteProcThreadAttributeList(startup.Attributes);
                Marshal.FreeHGlobal(handles);
                Marshal.FreeHGlobal(list);
                if (stdin != null) stdin.Dispose();
                if (stderr != null) stderr.Dispose();
                if (stdout != null) stdout.Dispose();
            }
        }

        [StructLayout(LayoutKind.Sequential)]
        struct Security { public int Size; public IntPtr Descriptor; public int Inherit; }
        [DllImport("kernel32", SetLastError=true, CharSet=CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, ref Security security, uint mode, uint flags, IntPtr template);
        static SafeFileHandle OpenNull()
        {
            var security = new Security { Size=Marshal.SizeOf(typeof(Security)), Inherit=1 };
            var file = CreateFile("NUL", 0x80000000, 3, ref security, 3, 0, IntPtr.Zero);
            if (file.IsInvalid) throw new Win32Exception();
            return file;
        }

        // Windows returns a GROUP_AFFINITY array, including on machines where only one group is requested.
        static void VerifyJobAffinity(IntPtr job, ushort expectedGroup, ulong expectedMask)
        {
            int stride = Marshal.SizeOf(typeof(Affinity));
            int capacity = 0;
            while (capacity <= UInt16.MaxValue) {
                // Ask Windows for the byte count first, then retry if it changes between calls.
                var entries = capacity == 0 ? null : new Affinity[capacity];
                int written;
                if (QueryInformationJobObject(job, JobGroupInformationEx, entries, capacity * stride, out written)) {
                    if (entries == null) throw new InvalidDataException("Missing job affinity data");
                    ValidateAffinity(entries, written, expectedGroup, expectedMask);
                    return;
                }
                int error = Marshal.GetLastWin32Error();
                if (error != 122 && error != 234 && !(capacity == 0 && error == 87)) throw new Win32Exception(error);
                if (written > capacity * stride) capacity = (written - 1) / stride + 1;
                else if (capacity == 0) capacity = Math.Max(1, (int)GetActiveProcessorGroupCount());
                else capacity *= 2;
            }
            throw new InvalidDataException("Job affinity size exceeds the Windows group limit");
        }

        internal static void ValidateAffinity(Affinity[] entries, int written, ushort expectedGroup, ulong expectedMask)
        {
            int stride = Marshal.SizeOf(typeof(Affinity));
            if (written <= 0 || written % stride != 0 || written / stride > entries.Length)
                throw new InvalidDataException("Invalid job affinity length: " + written);

            int activeEntries = 0;
            bool matched = false;
            var observed = new StringBuilder();
            for (int i = 0; i < written / stride; i++) {
                ulong mask = entries[i].Mask.ToUInt64();
                if (mask == 0) continue;
                if (observed.Length > 0) observed.Append(", ");
                observed.AppendFormat("G{0}=0x{1:X}", entries[i].Group, mask);
                activeEntries++;
                if (entries[i].Group == expectedGroup && mask == expectedMask) matched = true;
            }
            if (!matched || activeEntries != 1)
                throw new InvalidDataException(String.Format("Expected G{0}=0x{1:X}; observed [{2}]",
                    expectedGroup, expectedMask, observed));
        }

        // Called inside the independent probe, including the child of the real batch recorder.
        public static string Verify(ushort expectedGroup, ulong expectedMask)
        {
            VerifyJobAffinity(IntPtr.Zero, expectedGroup, expectedMask);
            for (int i=0; i<16; i++) {
                CpuNumber cpu;
                GetCurrentProcessorNumberEx(out cpu);
                if (cpu.Group != expectedGroup || (expectedMask & (1UL << cpu.Number)) == 0)
                    throw new InvalidDataException("Observed execution outside expected group: G" + cpu.Group);
                Thread.Sleep(8);
            }
            return "G" + expectedGroup;
        }
    }
}
