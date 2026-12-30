using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using NAudio.CoreAudioApi;
using NAudio.CoreAudioApi.Interfaces;

namespace Pipit.Capture;

[SupportedOSPlatform("windows")]
internal static class WindowsProcesses
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ProcessEntry
    {
        public uint Size, Usage, Id;
        public nuint Heap;
        public uint Module, Threads, Parent;
        public int Priority;
        public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Executable;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeFileHandle CreateToolhelp32Snapshot(uint flags, uint processId);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32First(SafeFileHandle snapshot, ref ProcessEntry entry);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32Next(SafeFileHandle snapshot, ref ProcessEntry entry);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);

    internal static Dictionary<int, AppProcess> Snapshot()
    {
        var result = new Dictionary<int, AppProcess>();
        const uint snapshotProcesses = 2;
        using var snapshot = CreateToolhelp32Snapshot(snapshotProcesses, 0);
        var entry = new ProcessEntry { Size = (uint)Marshal.SizeOf<ProcessEntry>() };
        if (snapshot.IsInvalid || !Process32First(snapshot, ref entry) ||
            !ProcessIdToSessionId((uint)Environment.ProcessId, out uint session)) return result;
        do
        {
            if (!ProcessIdToSessionId(entry.Id, out uint owner) || owner != session) continue;
            int id = (int)entry.Id;
            result[id] = new(id, (int)entry.Parent, Path.GetFileNameWithoutExtension(entry.Executable));
        }
        while (Process32Next(snapshot, ref entry));
        return result;
    }

    internal static Dictionary<int, string?> ActiveSessions(InputKind input, CancellationToken token)
    {
        var result = new Dictionary<int, string?>();
        using var devices = new MMDeviceEnumerator();
        var flow = input == InputKind.Microphone ? DataFlow.Capture : DataFlow.Render;
        using var endpoints = devices.EnumerateAudioEndPoints(flow, DeviceState.Active);
        foreach (var endpoint in endpoints)
        {
            token.ThrowIfCancellationRequested();
            using var device = endpoint;
            try
            {
                var sessions = device.AudioSessionManager.Sessions;
                for (int i = 0; i < sessions.Count; i++)
                {
                    try
                    {
                        using var session = sessions[i];
                        if (session.State != AudioSessionState.AudioSessionStateActive) continue;
                        int id = (int)session.GetProcessID;
                        if (id <= 0 || id == Environment.ProcessId) continue;
                        var deviceId = device.ID;
                        if (result.TryGetValue(id, out var previous) && previous != deviceId)
                            result[id] = null;
                        else result[id] = deviceId;
                    }
                    catch (Exception ex) when (ex is CoreAudioException or COMException or InvalidOperationException)
                    {
                        // A running app can drop or replace its session while we enumerate.
                    }
                }
            }
            catch (Exception ex) when (ex is CoreAudioException or COMException or InvalidOperationException)
            {
                // The endpoint was removed or its sessions cannot be inspected.
            }
        }
        return result;
    }

    internal static string? MicrophoneFor(int processId, CancellationToken token)
    {
        var processes = Snapshot();
        return CallDetector.MicrophoneDevice(processes, ActiveSessions(InputKind.Microphone, token), processId);
    }
}
