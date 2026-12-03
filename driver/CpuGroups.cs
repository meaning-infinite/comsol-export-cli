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
        [StructLayout(LayoutKind.Sequential)]
        struct Affinity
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
        [DllImport("kernel32", SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job, int kind, out Affinity data, int size, out int written);
        [DllImport("kernel32", SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr security, string name);
        [DllImport("kernel32", SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job, int kind, ref Affinity data, int size);
        [DllImport("kernel32", SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool CreateProcess(string exe, StringBuilder command, IntPtr ps, IntPtr ts, bool inherit, uint flags, IntPtr env, string dir, ref StartupEx startup, out ProcessInfo pi);
        [DllImport("kernel32", SetLastError=true)] static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
        [DllImport("kernel32", SetLastError=true)] static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr key, IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);
        [DllImport("kernel32")] static extern void DeleteProcThreadAttributeList(IntPtr list);
        [DllImport("kernel32", SetLastError=true)] static extern uint ResumeThread(IntPtr thread);
        [DllImport("kernel32")] static extern bool TerminateProcess(IntPtr process, uint exitCode);
        [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);

        public static CpuGroup[] Topology()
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
            var affinity = new Affinity { Group=group.Id, Mask=new UIntPtr(group.Mask) };
            if (!SetThreadGroupAffinity(GetCurrentThread(), ref affinity, IntPtr.Zero)) throw new Win32Exception();
            Times t;
            if (!GetSystemTimes(out t.Idle, out t.Kernel, out t.User)) throw new Win32Exception();
            return t;
        }

        public static CpuGroup[] Sample()
        {
            var groups = Topology();
            Exception error = null;
            // Use a dedicated OS thread: the CLI and its future children keep their original affinity.
            var sampler = new Thread(delegate() {
                try {
                    var first = Array.ConvertAll(groups, ReadTimes);
                    Thread.Sleep(1000);
                    for (int i = 0; i < groups.Length; i++) {
                        var t = ReadTimes(groups[i]);
                        long total = t.Kernel-first[i].Kernel + t.User-first[i].User;
                        if (total <= 0) throw new InvalidDataException("No processor time sample");
                        groups[i].Idle = groups[i].Count * Math.Min(1, Math.Max(0, (t.Idle-first[i].Idle)/(double)total));
                    }
                } catch (Exception e) { error = e; }
            });
            sampler.Start();
            sampler.Join();
            if (error != null) throw error;
            return groups;
        }

        // The suspended worker joins its own job before any user code (or child process) runs.
        // Without KILL_ON_JOB_CLOSE the worker tree survives closing the CLI.
        public static Process Start(CpuGroup group, string exe, string args, string dir, string output, string error)
        {
            var startup = new StartupEx();
            startup.Basic.Size = Marshal.SizeOf(typeof(Startup));
            IntPtr list = IntPtr.Zero, handles = IntPtr.Zero;
            var affinity = new Affinity { Group=group.Id, Mask=new UIntPtr(group.Mask) };
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) throw new Win32Exception();
            ProcessInfo pi = new ProcessInfo();
            FileStream stdout = null, stderr = null;
            SafeFileHandle stdin = null;
            Process worker = null;
            try {
                if (!SetInformationJobObject(job, 14, ref affinity, Marshal.SizeOf(typeof(Affinity)))) throw new Win32Exception();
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
                CloseHandle(job);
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

        // Called inside the independent probe, including the child of the real batch recorder.
        public static string Verify(ushort expectedGroup, ulong expectedMask)
        {
            Affinity actual;
            int written;
            if (!QueryInformationJobObject(IntPtr.Zero, 14, out actual, Marshal.SizeOf(typeof(Affinity)), out written)) throw new Win32Exception();
            if (actual.Group != expectedGroup || actual.Mask.ToUInt64() != expectedMask)
                throw new InvalidDataException("Unexpected effective job affinity: G" + actual.Group);
            for (int i=0; i<16; i++) {
                CpuNumber cpu;
                GetCurrentProcessorNumberEx(out cpu);
                if (cpu.Group != expectedGroup || (expectedMask & (1UL << cpu.Number)) == 0)
                    throw new InvalidDataException("Observed execution outside expected group: G" + cpu.Group);
                Thread.Sleep(8);
            }
            return "G" + actual.Group;
        }
    }
}
