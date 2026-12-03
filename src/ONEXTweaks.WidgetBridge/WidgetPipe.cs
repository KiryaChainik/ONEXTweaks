// ONEXTweaks adaptation of the ClawTweaks widget protocol. AGPL-3.0.
using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace ONEXTweaks.WidgetBridge;

internal static class WidgetPipe
{
    internal const string Name = "ONEXTweaks.Widget.v1";
    internal static NamedPipeServerStream Create(string name=Name)
    {
        // UWP has both the user's SID and a restricted AppContainer token. Give packaged clients
        // transport access. VerifyApplication gates each endpoint before any data is exchanged.
        using var owner = WindowsIdentity.GetCurrent();
        string sid = owner.User!.Value;
        string sddl = $"D:P(A;;GA;;;{sid})(A;;GRGW;;;AC)";
        if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out var descriptor, out _))
            throw new Win32Exception();
        try
        {
            var security = new SecurityAttributes { Length = Marshal.SizeOf<SecurityAttributes>(), Descriptor = descriptor };
            var handle = CreateNamedPipe(@"\\.\pipe\" + name, 3 | 0x40000000 | 0x80000,
                8, 1, 65536, 65536, 0, ref security);
            if (handle.IsInvalid) throw new Win32Exception();
            return new NamedPipeServerStream(PipeDirection.InOut, true, false, handle);
        }
        finally { LocalFree(descriptor); }
    }

    internal static async Task WaitForClient(NamedPipeServerStream pipe)
    {
        while (true)
        {
            try { await pipe.WaitForConnectionAsync(); return; }
            catch (IOException error) when ((error.HResult & 0xffff) == 232 /* ERROR_NO_DATA */)
            {
                // A client opened and closed before ConnectNamedPipe could complete. The managed
                // stream is still waiting, but the kernel instance needs to be disconnected.
                if (!DisconnectNamedPipe(pipe.SafePipeHandle) && Marshal.GetLastWin32Error() != 233 /* ERROR_PIPE_NOT_CONNECTED */)
                    throw new Win32Exception();
            }
        }
    }

    internal static uint VerifyApplication(NamedPipeServerStream pipe, string applicationId)
    {
        return VerifyConnection(pipe, applicationId, null, out _);
    }

    internal static bool VerifyWidgetClient(NamedPipeServerStream pipe)
    {
        // The unpackaged calibrator is a tool built alongside the development Bridge.
        // The installed Bridge accepts the packaged widget only.
        string? calibrator = BridgeInstallationLayout.SameImage(Environment.ProcessPath, BridgeInstallationLayout.DevelopmentImage)
            ? BridgeInstallationLayout.DevelopmentCalibratorImage : null;
        VerifyConnection(pipe, WidgetPackageIdentity.MainApplication, calibrator, out bool calibrationClient);
        return calibrationClient;
    }

    private static uint VerifyConnection(NamedPipeServerStream pipe, string applicationId, string? calibrator, out bool calibrationClient)
    {
        try
        {
            var connection = pipe.SafePipeHandle;
            if (!GetNamedPipeClientProcessId(connection, out uint pid) ||
                !GetNamedPipeClientSessionId(connection, out uint session))
                throw new Win32Exception();
            using var self = Process.GetCurrentProcess();
            if (session != self.SessionId) throw new UnauthorizedAccessException("Wrong client session");
            calibrationClient = VerifyClientProcess(pid, applicationId, calibrator);
            return pid;
        }
        catch (Win32Exception error) { throw new IOException("Cannot identify the connected widget client", error); }
    }

    // Bind command dispatch to the kernel security context of the pipe's writer as well.
    // Impersonation is documented for the last message read, so do this after the first frame.
    internal static void VerifyRequestWriter(NamedPipeServerStream pipe, bool calibrationClient)
    {
        using var owner = WindowsIdentity.GetCurrent();
        using var self = Process.GetCurrentProcess();
        int expectedSession = self.SessionId;
        try
        {
            pipe.RunAsClient(() =>
            {
                using var peer = WindowsIdentity.GetCurrent(true);
                if (peer?.User == null || peer.User != owner.User ||
                    !GetTokenInformation(peer.AccessToken, 12 /* TokenSessionId */, out int session, sizeof(int), out _) ||
                    session != expectedSession)
                    throw new UnauthorizedAccessException("Unexpected widget pipe writer");
                if (calibrationClient) return;
                var id = new StringBuilder(256);
                uint length = (uint)id.Capacity;
                if (GetApplicationUserModelIdFromToken(peer.AccessToken, ref length, id) != 0 ||
                    !WidgetPackageIdentity.MatchesApplication(id.ToString(), WidgetPackageIdentity.MainApplication))
                    throw new UnauthorizedAccessException("Unexpected application in the widget pipe writer token");
            });
        }
        catch (Exception error) when (error is InvalidOperationException or Win32Exception or System.Security.SecurityException
            or DllNotFoundException or EntryPointNotFoundException)
        { throw new IOException("Cannot identify the widget pipe writer", error); }
    }

    private const uint QueryLimitedInformation = 0x1000;
    internal static bool VerifyClientProcess(uint pid, string applicationId, string? calibrator = null)
    {
        // Keep one kernel process object for the user, package and manifest application checks.
        using var process = OpenProcess(QueryLimitedInformation, false, pid);
        if (process.IsInvalid || !GetExitCodeProcess(process, out uint exitCode))
            throw new Win32Exception();
        if (exitCode != 259 /* STILL_ACTIVE */) throw new IOException("Widget client exited");
        if (!OpenProcessToken(process, 8 /* TOKEN_QUERY */, out var token)) throw new Win32Exception();
        using (token)
        using (var identity = new WindowsIdentity(token.DangerousGetHandle()))
        using (var owner = WindowsIdentity.GetCurrent())
            if (identity.User == null || identity.User != owner.User)
                throw new UnauthorizedAccessException("Wrong client user");
        if (IsApplication(process, applicationId)) return false;
        if (calibrator is not null)
        {
            var image = new StringBuilder(32768);
            uint length = (uint)image.Capacity;
            if (QueryFullProcessImageName(process, 0, image, ref length) &&
                BridgeInstallationLayout.SameImage(image.ToString(), calibrator)) return true;
        }
        throw new UnauthorizedAccessException("Unexpected widget package or manifest application");
    }

    internal static bool IsApplication(Process process, string applicationId)
    {
        using var handle = OpenProcess(QueryLimitedInformation, false, (uint)process.Id);
        return !handle.IsInvalid && IsApplication(handle, applicationId);
    }

    private static bool IsApplication(SafeProcessHandle process, string applicationId)
    {
        var family = new StringBuilder(128);
        uint length = (uint)family.Capacity;
        if (GetPackageFamilyName(process, ref length, family) != 0 ||
            !string.Equals(family.ToString(), WidgetPackageIdentity.FamilyName, StringComparison.Ordinal))
            return false;
        var id = new StringBuilder(256);
        length = (uint)id.Capacity;
        return GetApplicationUserModelId(process, ref length, id) == 0 &&
            WidgetPackageIdentity.MatchesApplication(id.ToString(), applicationId);
    }

    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern SafeProcessHandle OpenProcess(uint access, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint processId);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool GetExitCodeProcess(SafeProcessHandle process, out uint exitCode);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    private static extern int GetPackageFamilyName(SafeProcessHandle process, ref uint length, StringBuilder family);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    private static extern int GetApplicationUserModelId(SafeProcessHandle process, ref uint length, StringBuilder id);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryFullProcessImageName(SafeProcessHandle process, uint flags, StringBuilder path, ref uint length);

    // The AppModel API set exports this token variant on Windows builds that omit it from kernel32.dll.
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("api-ms-win-appmodel-runtime-l1-1-0.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    private static extern int GetApplicationUserModelIdFromToken(SafeAccessTokenHandle token, ref uint length, StringBuilder id);

    [DllImport("advapi32.dll", SetLastError=true)]
    private static extern bool GetTokenInformation(SafeAccessTokenHandle token, int informationClass, out int value, uint size, out uint required);

    [StructLayout(LayoutKind.Sequential)] private struct SecurityAttributes { internal int Length; internal IntPtr Descriptor; internal int Inherit; }
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)] [return:MarshalAs(UnmanagedType.Bool)] private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string sddl, uint revision, out IntPtr descriptor, out uint size);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] private static extern SafePipeHandle CreateNamedPipe(string name, uint access, uint mode, uint instances, uint outputSize, uint inputSize, uint timeout, ref SecurityAttributes security);
    [DllImport("kernel32.dll")] private static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("kernel32.dll", SetLastError=true)] private static extern bool DisconnectNamedPipe(SafePipeHandle pipe);
    [DllImport("kernel32.dll", SetLastError=true)] [return:MarshalAs(UnmanagedType.Bool)] private static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint processId);
    [DllImport("kernel32.dll", SetLastError=true)] [return:MarshalAs(UnmanagedType.Bool)] private static extern bool GetNamedPipeClientSessionId(SafePipeHandle pipe, out uint sessionId);
    [DllImport("advapi32.dll", SetLastError=true)] [return:MarshalAs(UnmanagedType.Bool)] private static extern bool OpenProcessToken(SafeProcessHandle process, uint access, out SafeAccessTokenHandle token);
}
