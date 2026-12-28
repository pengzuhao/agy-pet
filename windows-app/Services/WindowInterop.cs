using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using Forms = System.Windows.Forms;

namespace AgyPet.Windows.Services;

internal static class WindowInterop
{
    private const int GwlExStyle = -20;
    private const int WsExToolWindow = 0x00000080;
    private const int WsExNoActivate = 0x08000000;

    private const uint WdaNone = 0x00000000;
    private const uint WdaExcludeFromCapture = 0x00000011;

    // --- Global Hotkey (user32.dll) ---
    internal const int WmHotkey = 0x0312;
    internal const uint ModAlt = 0x0001;
    internal const uint ModControl = 0x0002;
    internal const uint ModShift = 0x0004;
    internal const uint ModWin = 0x0008;
    internal const uint ModNoRepeat = 0x4000;
    internal const uint VkSpace = 0x20;

    // --- Window Activation & Monitor DPI (user32.dll / shcore.dll) ---
    internal const int SwShow = 5;
    internal const int SwRestore = 9;
    internal static readonly IntPtr HwndMessage = new(-3);
    private const uint MonitorDefaultToNearest = 0x00000002;
    private const uint SwpNoSize = 0x0001;
    private const uint SwpNoZOrder = 0x0004;
    private const uint SwpNoActivate = 0x0010;

    private enum MonitorDpiType
    {
        EffectiveDpi = 0
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct NativeRect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct MonitorInfo
    {
        public int cbSize;
        public NativeRect rcMonitor;
        public NativeRect rcWork;
        public uint dwFlags;
    }

    // --- Windows Multimedia WaveIn (winmm.dll) ---
    internal const uint MmsysErrNoError = 0;
    internal const uint MmsysErrInvalHandle = 5;
    internal const uint WavErrStillPlaying = 33;
    internal const uint WavErrUnprepared = 34;
    internal const uint WaveMapper = 0xFFFFFFFF;
    internal const ushort WaveFormatPcm = 1;
    internal const uint CallbackNull = 0x00000000;
    internal const uint CallbackFunction = 0x00030000;
    internal const uint CallbackEvent = 0x00050000;
    internal const uint WhdrDone = 0x00000001;
    internal const uint WhdrPrepared = 0x00000002;

    [StructLayout(LayoutKind.Sequential)]
    internal struct NativePoint
    {
        public int X;
        public int Y;
    }

    // Matches Windows SDK mmreg.h WAVEFORMATEX (pshpack1.h -> exact size 18 bytes on x86/x64/ARM64).
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    internal struct WaveFormatEx
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    // Matches Windows SDK mmeapi.h WAVEHDR (all fields naturally aligned with zero padding:
    // 32 bytes on x86, 48 bytes on x64/ARM64; DWORD_PTR and pointers use IntPtr).
    [StructLayout(LayoutKind.Sequential)]
    internal struct WaveHdr
    {
        public IntPtr lpData;
        public uint dwBufferLength;
        public uint dwBytesRecorded;
        public IntPtr dwUser;
        public uint dwFlags;
        public uint dwLoops;
        public IntPtr lpNext;
        public IntPtr reserved;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool GetCursorPos(out NativePoint lpPoint);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool DestroyIcon(IntPtr hIcon);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromPoint(NativePoint pt, uint dwFlags);

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint dwFlags);

    [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetMonitorInfo(IntPtr hMonitor, ref MonitorInfo lpmi);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowRect(IntPtr hWnd, out NativeRect lpRect);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int x, int y, int cx, int cy, uint uFlags);

    [DllImport("shcore.dll")]
    private static extern int GetDpiForMonitor(IntPtr hmonitor, MonitorDpiType dpiType, out uint dpiX, out uint dpiY);

    [DllImport("winmm.dll")]
    internal static extern uint waveInGetNumDevs();

    [DllImport("winmm.dll")]
    internal static extern uint waveInOpen(
        out IntPtr phwi,
        uint uDeviceID,
        ref WaveFormatEx pwfx,
        IntPtr dwCallback,
        IntPtr dwInstance,
        uint fdwOpen);

    [DllImport("winmm.dll")]
    internal static extern uint waveInPrepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);

    [DllImport("winmm.dll")]
    internal static extern uint waveInAddBuffer(IntPtr hwi, IntPtr pwh, uint cbwh);

    [DllImport("winmm.dll")]
    internal static extern uint waveInStart(IntPtr hwi);

    [DllImport("winmm.dll")]
    internal static extern uint waveInStop(IntPtr hwi);

    [DllImport("winmm.dll")]
    internal static extern uint waveInReset(IntPtr hwi);

    [DllImport("winmm.dll")]
    internal static extern uint waveInUnprepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);

    [DllImport("winmm.dll")]
    internal static extern uint waveInClose(IntPtr hwi);

    internal static string DescribeWaveInError(uint mmResult) => mmResult switch
    {
        0 => "OK",
        1 => "MMSYSERR_ERROR (未指定音频错误)",
        2 => "MMSYSERR_BADDEVICEID (未找到麦克风设备)",
        4 => "MMSYSERR_ALLOCATED (麦克风正被其他应用占用)",
        5 => "MMSYSERR_INVALHANDLE (无效的音频设备句柄)",
        6 => "MMSYSERR_NODRIVER (未安装音频输入驱动)",
        7 => "MMSYSERR_NOMEM (音频缓冲区内存不足)",
        8 => "MMSYSERR_NOTSUPPORTED (当前设备不支持该功能)",
        11 => "MMSYSERR_INVALPARAM (无效的音频参数)",
        32 => "WAVERR_BADFORMAT (设备不支持 16kHz 单声道 16-bit PCM 格式)",
        33 => "WAVERR_STILLPLAYING (音频缓冲区仍在使用中)",
        34 => "WAVERR_UNPREPARED (音频缓冲区未就绪)",
        _ => $"MMRESULT={mmResult}"
    };

    public static bool TryFocusAgentWindow(string? agent, string? workspace = null)
    {
        var preferredNames = ResolvePreferredProcessNames(agent);
        var workspaceLeaf = ExtractWorkspaceLeaf(workspace);

        Process[] processes;
        try
        {
            processes = Process.GetProcesses();
        }
        catch
        {
            return false;
        }

        try
        {
            IntPtr bestHandle = IntPtr.Zero;
            int bestScore = int.MinValue;

            foreach (var proc in processes)
            {
                IntPtr hWnd;
                string procName;
                string title;
                try
                {
                    hWnd = proc.MainWindowHandle;
                    if (hWnd == IntPtr.Zero) continue;
                    procName = proc.ProcessName ?? string.Empty;
                    title = proc.MainWindowTitle ?? string.Empty;
                }
                catch
                {
                    continue;
                }

                int rankIndex = -1;
                for (int i = 0; i < preferredNames.Length; i++)
                {
                    if (string.Equals(procName, preferredNames[i], StringComparison.OrdinalIgnoreCase))
                    {
                        rankIndex = i;
                        break;
                    }
                }
                if (rankIndex < 0) continue;

                int score = (preferredNames.Length - rankIndex) * 100;
                if (!string.IsNullOrEmpty(workspaceLeaf) &&
                    title.Contains(workspaceLeaf, StringComparison.OrdinalIgnoreCase))
                {
                    score += 1000;
                }

                if (score > bestScore)
                {
                    bestScore = score;
                    bestHandle = hWnd;
                }
            }

            if (bestHandle == IntPtr.Zero)
            {
                return false;
            }

            if (IsIconic(bestHandle))
            {
                _ = ShowWindow(bestHandle, SwRestore);
            }
            else
            {
                _ = ShowWindow(bestHandle, SwShow);
            }
            _ = BringWindowToTop(bestHandle);
            _ = SetForegroundWindow(bestHandle);
            return true;
        }
        finally
        {
            foreach (var proc in processes)
            {
                try { proc.Dispose(); } catch { }
            }
        }
    }

    private static string[] ResolvePreferredProcessNames(string? agent)
    {
        var norm = (agent ?? string.Empty).Trim().ToLowerInvariant();
        if (norm.Contains("antigravity") || norm == "agy")
        {
            return new[] { "Antigravity", "Cursor", "Code", "Code - Insiders", "WindowsTerminal" };
        }
        if (norm.Contains("cursor"))
        {
            return new[] { "Cursor", "Code", "Code - Insiders", "Antigravity", "WindowsTerminal" };
        }
        if (norm.Contains("claude"))
        {
            return new[] { "Claude", "WindowsTerminal", "Code", "Code - Insiders", "Cursor", "Antigravity", "pwsh", "powershell", "cmd" };
        }
        if (norm.Contains("codex") || norm.Contains("opencode") || norm.Contains("gemini") || norm.Contains("terminal"))
        {
            return new[] { "WindowsTerminal", "Code", "Code - Insiders", "Cursor", "Antigravity", "pwsh", "powershell", "cmd" };
        }
        if (norm.Contains("windsurf"))
        {
            return new[] { "Windsurf", "Code", "Cursor", "Antigravity", "WindowsTerminal" };
        }
        if (norm.Contains("vscode") || norm.Contains("code"))
        {
            return new[] { "Code", "Code - Insiders", "Cursor", "Antigravity", "WindowsTerminal" };
        }
        return new[] { "Antigravity", "Cursor", "Code", "Code - Insiders", "Claude", "Windsurf", "WindowsTerminal" };
    }

    private static string ExtractWorkspaceLeaf(string? workspace)
    {
        if (string.IsNullOrWhiteSpace(workspace)) return string.Empty;
        var trimmed = workspace.Trim().TrimEnd('\\', '/');
        if (string.IsNullOrEmpty(trimmed)) return string.Empty;
        try
        {
            return Path.GetFileName(trimmed);
        }
        catch
        {
            return string.Empty;
        }
    }

    public static void ApplyOverlayStyle(Window window, bool noActivate)
    {
        var handle = new WindowInteropHelper(window).Handle;
        if (handle == IntPtr.Zero) return;
        int exStyle = GetWindowLong(handle, GwlExStyle);
        exStyle |= WsExToolWindow;
        if (noActivate)
        {
            exStyle |= WsExNoActivate;
        }
        _ = SetWindowLong(handle, GwlExStyle, exStyle);
    }

    public static void SetAntiScreenshare(Window window, bool enabled)
    {
        var handle = new WindowInteropHelper(window).Handle;
        if (handle == IntPtr.Zero) return;
        try
        {
            _ = SetWindowDisplayAffinity(handle, enabled ? WdaExcludeFromCapture : WdaNone);
        }
        catch
        {
            // Ignore on older Windows versions that lack WDA_EXCLUDEFROMCAPTURE.
        }
    }

    public static (double ScaleX, double ScaleY) GetDpiScale(Window window)
    {
        var source = PresentationSource.FromVisual(window);
        if (source?.CompositionTarget != null)
        {
            var m = source.CompositionTarget.TransformToDevice;
            return (m.M11 > 0 ? m.M11 : 1.0, m.M22 > 0 ? m.M22 : 1.0);
        }
        return (1.0, 1.0);
    }

    private static (double ScaleX, double ScaleY) GetDpiScaleForMonitor(IntPtr hMonitor, Window? fallbackWindow)
    {
        if (hMonitor != IntPtr.Zero)
        {
            try
            {
                if (GetDpiForMonitor(hMonitor, MonitorDpiType.EffectiveDpi, out uint dpiX, out uint dpiY) == 0 &&
                    dpiX > 0 && dpiY > 0)
                {
                    return (dpiX / 96.0, dpiY / 96.0);
                }
            }
            catch
            {
                // Safe fallback when shcore.dll or GetDpiForMonitor is unavailable.
            }
        }
        return fallbackWindow != null ? GetDpiScale(fallbackWindow) : (1.0, 1.0);
    }

    internal static bool TryGetWindowPhysicalPosition(Window window, out NativePoint pos)
    {
        var handle = new WindowInteropHelper(window).Handle;
        if (handle != IntPtr.Zero && GetWindowRect(handle, out var rect))
        {
            pos = new NativePoint { X = rect.Left, Y = rect.Top };
            return true;
        }
        pos = default;
        return false;
    }

    internal static bool TrySetWindowPhysicalPosition(Window window, int x, int y)
    {
        var handle = new WindowInteropHelper(window).Handle;
        if (handle == IntPtr.Zero) return false;
        return SetWindowPos(handle, IntPtr.Zero, x, y, 0, 0, SwpNoSize | SwpNoZOrder | SwpNoActivate);
    }

    public static Rect GetWorkAreaDipForWindow(Window window)
    {
        var handle = new WindowInteropHelper(window).Handle;
        IntPtr hMonitor = IntPtr.Zero;

        if (handle != IntPtr.Zero && GetWindowRect(handle, out var rect))
        {
            var centerPt = new NativePoint
            {
                X = rect.Left + Math.Max(1, rect.Right - rect.Left) / 2,
                Y = rect.Top + Math.Max(1, rect.Bottom - rect.Top) / 2
            };
            hMonitor = MonitorFromPoint(centerPt, MonitorDefaultToNearest);
        }

        if (hMonitor == IntPtr.Zero && handle != IntPtr.Zero)
        {
            hMonitor = MonitorFromWindow(handle, MonitorDefaultToNearest);
        }

        if (hMonitor == IntPtr.Zero)
        {
            var (fallbackSx, fallbackSy) = GetDpiScale(window);
            double cx = (window.Left + Math.Max(1.0, window.Width) * 0.5) * fallbackSx;
            double cy = (window.Top + Math.Max(1.0, window.Height) * 0.5) * fallbackSy;
            hMonitor = MonitorFromPoint(new NativePoint { X = (int)Math.Round(cx), Y = (int)Math.Round(cy) }, MonitorDefaultToNearest);
        }

        var (sx, sy) = GetDpiScaleForMonitor(hMonitor, window);
        if (hMonitor != IntPtr.Zero)
        {
            var mi = new MonitorInfo { cbSize = Marshal.SizeOf<MonitorInfo>() };
            if (GetMonitorInfo(hMonitor, ref mi))
            {
                var rc = mi.rcWork;
                return new Rect(
                    rc.Left / sx,
                    rc.Top / sy,
                    Math.Max(1.0, (rc.Right - rc.Left) / sx),
                    Math.Max(1.0, (rc.Bottom - rc.Top) / sy));
            }
        }

        var (winSx, winSy) = GetDpiScale(window);
        double fcx = (window.Left + Math.Max(1.0, window.Width) * 0.5) * winSx;
        double fcy = (window.Top + Math.Max(1.0, window.Height) * 0.5) * winSy;
        var screen = Forms.Screen.FromPoint(new System.Drawing.Point((int)Math.Round(fcx), (int)Math.Round(fcy)));
        var wa = screen.WorkingArea;
        return new Rect(wa.Left / sx, wa.Top / sy, wa.Width / sx, wa.Height / sy);
    }

    public static Point GetCursorPositionDip(Window window)
    {
        if (GetCursorPos(out var pt))
        {
            IntPtr hMonitor = MonitorFromPoint(pt, MonitorDefaultToNearest);
            var (sx, sy) = GetDpiScaleForMonitor(hMonitor, window);
            return new Point(pt.X / sx, pt.Y / sy);
        }
        return new Point(0, 0);
    }

    public static Point ClampPositionToNearestWorkAreaDip(
        double left,
        double top,
        double width,
        double height,
        Window fallbackWindow)
    {
        double centerX = left + Math.Max(1.0, width) * 0.5;
        double centerY = top + Math.Max(1.0, height) * 0.5;

        Rect bestWorkArea = GetWorkAreaDipForWindow(fallbackWindow);
        double bestDistSq = double.PositiveInfinity;

        try
        {
            foreach (var screen in Forms.Screen.AllScreens)
            {
                var rawWa = screen.WorkingArea;
                var centerPx = new NativePoint
                {
                    X = rawWa.Left + Math.Max(1, rawWa.Width) / 2,
                    Y = rawWa.Top + Math.Max(1, rawWa.Height) / 2
                };
                IntPtr hMonitor = MonitorFromPoint(centerPx, MonitorDefaultToNearest);
                var (sx, sy) = GetDpiScaleForMonitor(hMonitor, fallbackWindow);
                var waDip = new Rect(
                    rawWa.Left / sx,
                    rawWa.Top / sy,
                    Math.Max(1.0, rawWa.Width / sx),
                    Math.Max(1.0, rawWa.Height / sy));

                double dx = centerX < waDip.Left ? waDip.Left - centerX : (centerX > waDip.Right ? centerX - waDip.Right : 0.0);
                double dy = centerY < waDip.Top ? waDip.Top - centerY : (centerY > waDip.Bottom ? centerY - waDip.Bottom : 0.0);
                double distSq = dx * dx + dy * dy;
                if (distSq < bestDistSq)
                {
                    bestDistSq = distSq;
                    bestWorkArea = waDip;
                }
            }
        }
        catch
        {
            // Keep fallback work area on transient display enumeration errors.
        }

        double clampedX = Math.Clamp(left, bestWorkArea.Left, Math.Max(bestWorkArea.Left, bestWorkArea.Right - width));
        double clampedY = Math.Clamp(top, bestWorkArea.Top, Math.Max(bestWorkArea.Top, bestWorkArea.Bottom - height));
        return new Point(Math.Round(clampedX), Math.Round(clampedY));
    }
}
