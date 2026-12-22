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

    [StructLayout(LayoutKind.Sequential)]
    internal struct NativePoint
    {
        public int X;
        public int Y;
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

    public static Rect GetWorkAreaDipForWindow(Window window)
    {
        var (sx, sy) = GetDpiScale(window);
        double cx = (window.Left + Math.Max(1.0, window.Width) * 0.5) * sx;
        double cy = (window.Top + Math.Max(1.0, window.Height) * 0.5) * sy;

        var screen = Forms.Screen.FromPoint(new System.Drawing.Point((int)Math.Round(cx), (int)Math.Round(cy)));
        var wa = screen.WorkingArea;
        return new Rect(wa.Left / sx, wa.Top / sy, wa.Width / sx, wa.Height / sy);
    }

    public static Point GetCursorPositionDip(Window window)
    {
        var (sx, sy) = GetDpiScale(window);
        if (GetCursorPos(out var pt))
        {
            return new Point(pt.X / sx, pt.Y / sy);
        }
        return new Point(0, 0);
    }
}
