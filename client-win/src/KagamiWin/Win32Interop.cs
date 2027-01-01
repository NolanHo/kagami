// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.IO;
using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using WinRT.Interop;

namespace KagamiWin;

/// <summary>
/// Windows 11 WinUI 3 interop helpers: AppWindow icon/sizing/full-screen, DPI scale,
/// `comctl32` subclass hook for `WM_INPUT` Raw Mouse FPS pointer lock, and 0 ms hardware cursor mapping.
/// </summary>
internal static class Win32Interop
{
    public const uint WmInput = 0x00FF;
    private const uint RidInput = 0x10000003;
    private const uint RimTypeMouse = 0;

    public delegate nint SubclassProc(nint hwnd, uint msg, nint wParam, nint lParam, nuint uIdSubclass, nuint dwRefData);

    public static nint GetHwnd(Window window) => WindowNative.GetWindowHandle(window);

    public static AppWindow GetAppWindow(Window window)
    {
        nint hwnd = GetHwnd(window);
        WindowId id = Microsoft.UI.Win32Interop.GetWindowIdFromWindow(hwnd);
        return AppWindow.GetFromWindowId(id);
    }

    public static void ApplyAppIcon(AppWindow appWindow)
    {
        string icoPath = Path.Combine(AppContext.BaseDirectory, "Assets", "Kagami.ico");
        if (File.Exists(icoPath))
        {
            appWindow.SetIcon(icoPath);
        }
    }

    public static float GetDpiScale(nint hwnd)
    {
        uint dpi = hwnd != nint.Zero ? GetDpiForWindow(hwnd) : 96;
        return dpi > 0 ? dpi / 96.0f : 1.0f;
    }

    public static void RegisterRawMouse(nint hwnd)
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

    public static bool TryReadRawMouseDelta(nint lParam, out int dx, out int dy)
    {
        dx = 0;
        dy = 0;
        uint size = 0;
        uint hdrSize = (uint)Marshal.SizeOf<RawInputHeader>();
        GetRawInputData(lParam, RidInput, nint.Zero, ref size, hdrSize);
        if (size == 0 || size > 256)
        {
            return false;
        }
        nint buffer = Marshal.AllocHGlobal((int)size);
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
            var mouse = Marshal.PtrToStructure<RawMouse>(nint.Add(buffer, (int)hdrSize));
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

    public static void ClipPointerToHwnd(nint hwnd, bool clip)
    {
        if (!clip)
        {
            ClipCursor(nint.Zero);
            return;
        }
        if (hwnd != nint.Zero && GetWindowRect(hwnd, out var rect))
        {
            int cx = (rect.Left + rect.Right) / 2;
            int cy = (rect.Top + rect.Bottom) / 2;
            var pin = new WinRect { Left = cx - 4, Top = cy - 4, Right = cx + 4, Bottom = cy + 4 };
            ClipCursor(ref pin);
        }
    }

    public static InputSystemCursorShape MapRemoteCursorShape(string named) => named.ToLowerInvariant() switch
    {
        "text" or "ibeam" => InputSystemCursorShape.IBeam,
        "pointer" or "hand" => InputSystemCursorShape.Hand,
        "ew-resize" or "col-resize" => InputSystemCursorShape.SizeWestEast,
        "ns-resize" or "row-resize" => InputSystemCursorShape.SizeNorthSouth,
        "nwse-resize" => InputSystemCursorShape.SizeNorthwestSoutheast,
        "nesw-resize" => InputSystemCursorShape.SizeNortheastSouthwest,
        "move" or "all-scroll" => InputSystemCursorShape.SizeAll,
        "wait" or "progress" => InputSystemCursorShape.Wait,
        "crosshair" => InputSystemCursorShape.Cross,
        "not-allowed" => InputSystemCursorShape.UniversalNo,
        _ => InputSystemCursorShape.Arrow,
    };

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterRawInputDevices(RawInputDevice[] devices, uint numDevices, uint cbSize);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint GetRawInputData(nint hRawInput, uint uiCommand, nint pData, ref uint pcbSize, uint cbSizeHeader);

    [DllImport("user32.dll")]
    private static extern bool ClipCursor(ref WinRect lpRect);

    [DllImport("user32.dll")]
    private static extern bool ClipCursor(nint lpRect);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(nint hwnd, out WinRect lpRect);

    [DllImport("comctl32.dll", SetLastError = true)]
    public static extern bool SetWindowSubclass(nint hWnd, SubclassProc pfnSubclass, nuint uIdSubclass, nuint dwRefData);

    [DllImport("comctl32.dll", SetLastError = true)]
    public static extern bool RemoveWindowSubclass(nint hWnd, SubclassProc pfnSubclass, nuint uIdSubclass);

    [DllImport("comctl32.dll")]
    public static extern nint DefSubclassProc(nint hWnd, uint uMsg, nint wParam, nint lParam);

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
        public nint Target;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RawInputHeader
    {
        public uint Type;
        public uint Size;
        public nint Device;
        public nint WParam;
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
