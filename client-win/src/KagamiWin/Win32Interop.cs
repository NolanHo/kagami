// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using Microsoft.Win32;

namespace KagamiWin;

/// <summary>
/// Windows 11 DWM integration (adaptive dark titlebar, rounded corners, Mica backdrop),
/// Raw Mouse Input (`WM_INPUT`) for FPS pointer lock, and native hardware cursor mapping.
/// </summary>
internal static class Win32Interop
{
    public const int WmInput = 0x00FF;
    private const int DwmwaUseImmersiveDarkMode = 20;
    private const int DwmwaWindowCornerPreference = 33;
    private const int DwmwaSystemBackdropType = 38;
    private const int DwmwcpRound = 2;
    private const int DwmsbtMainWindow = 2; // Mica
    private const uint RidInput = 0x10000003;
    private const uint RimTypeMouse = 0;

    public static bool IsSystemDarkTheme()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            object? val = key?.GetValue("AppsUseLightTheme");
            return val is int i && i == 0;
        }
        catch
        {
            return false;
        }
    }

    public static void ApplyWindows11Chrome(Window window, bool isDark, bool enableMica = false)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero)
        {
            return;
        }
        int dark = isDark ? 1 : 0;
        DwmSetWindowAttribute(hwnd, DwmwaUseImmersiveDarkMode, ref dark, sizeof(int));
        int corner = DwmwcpRound;
        DwmSetWindowAttribute(hwnd, DwmwaWindowCornerPreference, ref corner, sizeof(int));
        if (enableMica)
        {
            int mica = DwmsbtMainWindow;
            DwmSetWindowAttribute(hwnd, DwmwaSystemBackdropType, ref mica, sizeof(int));
        }
    }

    public static void RegisterRawMouse(IntPtr hwnd)
    {
        var rid = new RawInputDevice
        {
            UsagePage = 0x01, // Generic Desktop Controls
            Usage = 0x02,     // Mouse
            Flags = 0x00000000,
            Target = hwnd,
        };
        RegisterRawInputDevices([rid], 1, (uint)Marshal.SizeOf<RawInputDevice>());
    }

    public static bool TryReadRawMouseDelta(IntPtr lParam, out int dx, out int dy)
    {
        dx = 0;
        dy = 0;
        uint size = 0;
        uint hdrSize = (uint)Marshal.SizeOf<RawInputHeader>();
        GetRawInputData(lParam, RidInput, IntPtr.Zero, ref size, hdrSize);
        if (size == 0 || size > 256)
        {
            return false;
        }
        IntPtr buffer = Marshal.AllocHGlobal((int)size);
        try
        {
            if (GetRawInputData(lParam, RidInput, buffer, ref size, hdrSize) != size)
            {
                return false;
            }
            var header = Marshal.PtrToStructure<RawInputHeader>(buffer);
            if (header.Type != RimTypeMouse)
            {
                return false;
            }
            var mouse = Marshal.PtrToStructure<RawMouse>(IntPtr.Add(buffer, (int)hdrSize));
            if ((mouse.Flags & 0x01) == 0) // MOUSE_MOVE_RELATIVE
            {
                dx = mouse.LastX;
                dy = mouse.LastY;
                return dx != 0 || dy != 0;
            }
            return false;
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    public static void ClipPointerToWindow(Window window, bool clip)
    {
        if (!clip)
        {
            ClipCursor(IntPtr.Zero);
            return;
        }
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd != IntPtr.Zero && GetWindowRect(hwnd, out var rect))
        {
            int cx = (rect.Left + rect.Right) / 2;
            int cy = (rect.Top + rect.Bottom) / 2;
            var pin = new WinRect { Left = cx - 4, Top = cy - 4, Right = cx + 4, Bottom = cy + 4 };
            ClipCursor(ref pin);
        }
    }

    public static Cursor MapRemoteCursor(string named) => named.ToLowerInvariant() switch
    {
        "text" or "ibeam" => Cursors.IBeam,
        "pointer" or "hand" => Cursors.Hand,
        "ew-resize" or "col-resize" => Cursors.SizeWE,
        "ns-resize" or "row-resize" => Cursors.SizeNS,
        "nwse-resize" => Cursors.SizeNWSE,
        "nesw-resize" => Cursors.SizeNESW,
        "move" or "all-scroll" => Cursors.SizeAll,
        "wait" or "progress" => Cursors.Wait,
        "crosshair" => Cursors.Cross,
        "not-allowed" => Cursors.No,
        _ => Cursors.Arrow,
    };

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterRawInputDevices(RawInputDevice[] devices, uint numDevices, uint cbSize);

    [DllImport("user32.dll")]
    private static extern uint GetRawInputData(IntPtr hRawInput, uint uiCommand, IntPtr pData, ref uint pcbSize, uint cbSizeHeader);

    [DllImport("user32.dll")]
    private static extern bool ClipCursor(ref WinRect lpRect);

    [DllImport("user32.dll")]
    private static extern bool ClipCursor(IntPtr lpRect);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hwnd, out WinRect lpRect);

    [DllImport("kernel32.dll")]
    public static extern bool AttachConsole(int dwProcessId);

    [StructLayout(LayoutKind.Sequential)]
    private struct WinRect { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct RawInputDevice
    {
        public ushort UsagePage;
        public ushort Usage;
        public uint Flags;
        public IntPtr Target;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RawInputHeader
    {
        public uint Type;
        public uint Size;
        public IntPtr Device;
        public IntPtr WParam;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RawMouse
    {
        public ushort Flags;
        public uint Buttons;
        public uint RawButtons;
        public int LastX;
        public int LastY;
        public uint ExtraInformation;
    }
}
