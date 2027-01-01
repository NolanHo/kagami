// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using KagamiCore;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.System;
using Windows.UI.Core;
using WinRT;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;
using WindowActivatedEventArgs = Microsoft.UI.Xaml.WindowActivatedEventArgs;

namespace KagamiWin;

/// <summary>
/// Thin Grid subclass exposing WinUI 3's `ProtectedCursor` for 0 ms native Windows hardware cursors.
/// </summary>
public sealed class CursorOverlayGrid : Grid
{
    public void SetHardwareCursor(InputCursor? cursor) => ProtectedCursor = cursor;
}

public sealed partial class PlayerWindow : Window
{
    private const nuint SubclassId = 48910;

    private readonly KagamiSession _session;
    private readonly AppWindow _appWindow;
    private readonly nint _hwnd;
    private readonly Win32Interop.SubclassProc _subclassProc;
    private readonly DispatcherQueueTimer _dockHideTimer;
    private readonly DispatcherQueueTimer _resizeDebounceTimer;
    private readonly DispatcherQueueTimer _hudTimer;

    private bool _swapChainAttached;
    private bool _isFullscreen;
    private bool _pointerLocked;
    private bool _closingFromRemote;
    private bool _dockHovered;
    private bool _leftDown;
    private bool _rightDown;
    private bool _middleDown;
    private string _lastSyncedClipboard = "";

    public PlayerWindow(KagamiSession session, string title, bool startFullscreen)
    {
        InitializeComponent();
        _session = session;
        Title = title;
        DockTitle.Text = title;
        LoadingTitle.Text = $"正在启动 {title}...";

        _hwnd = Win32Interop.GetHwnd(this);
        _appWindow = Win32Interop.GetAppWindow(this);
        Win32Interop.ApplyAppIcon(_appWindow);
        _appWindow.Resize(new SizeInt32(1280, 740));

        // Subclass Win32 HWND to intercept WM_INPUT Raw Mouse deltas with zero latency for FPS lock
        _subclassProc = WindowSubclassProc;
        Win32Interop.RegisterRawMouse(_hwnd);
        Win32Interop.SetWindowSubclass(_hwnd, _subclassProc, SubclassId, 0);

        _dockHideTimer = DispatcherQueue.CreateTimer();
        _dockHideTimer.Interval = TimeSpan.FromSeconds(2.6);
        _dockHideTimer.IsRepeating = false;
        _dockHideTimer.Tick += (_, _) =>
        {
            if (!_dockHovered && !_pointerLocked)
            {
                ControlDock.Visibility = Visibility.Collapsed;
            }
        };

        _resizeDebounceTimer = DispatcherQueue.CreateTimer();
        _resizeDebounceTimer.Interval = TimeSpan.FromMilliseconds(320);
        _resizeDebounceTimer.IsRepeating = false;
        _resizeDebounceTimer.Tick += async (_, _) => await SendViewportResizeAsync();

        _hudTimer = DispatcherQueue.CreateTimer();
        _hudTimer.Interval = TimeSpan.FromMilliseconds(350);
        _hudTimer.IsRepeating = true;
        _hudTimer.Tick += (_, _) => UpdateHudAndButtons();
        _hudTimer.Start();

        VideoSwapChainPanel.Loaded += OnSwapChainPanelLoaded;
        VideoSwapChainPanel.SizeChanged += OnSwapChainPanelSizeChanged;
        Activated += OnWindowActivated;
        Closed += OnWindowClosed;

        _session.FrameRendered += OnFrameRendered;
        _session.CursorShapeChanged += OnCursorShapeChanged;
        _session.RemoteClipboardReceived += OnRemoteClipboardReceived;
        _session.StateChanged += OnSessionStateChanged;

        if (startFullscreen)
        {
            SetFullscreen(true);
        }
        _dockHideTimer.Start();
    }

    public void CloseFromRemoteExit()
    {
        _closingFromRemote = true;
        Close();
    }

    private nint WindowSubclassProc(nint hwnd, uint msg, nint wParam, nint lParam, nuint uIdSubclass, nuint dwRefData)
    {
        if (msg == Win32Interop.WmInput && _pointerLocked)
        {
            if (Win32Interop.TryReadRawMouseDelta(lParam, out int dx, out int dy))
            {
                _session.SendInput(InputPacketEncoder.MouseMoveRelative(dx, dy));
            }
        }
        return Win32Interop.DefSubclassProc(hwnd, msg, wParam, lParam);
    }

    private void OnSwapChainPanelLoaded(object sender, RoutedEventArgs e)
    {
        if (_swapChainAttached)
        {
            return;
        }
        float dpi = Win32Interop.GetDpiScale(_hwnd);
        int physW = Math.Max(64, (int)Math.Round(VideoSwapChainPanel.ActualWidth * dpi));
        int physH = Math.Max(64, (int)Math.Round(VideoSwapChainPanel.ActualHeight * dpi));
        nint panelPtr = ((IWinRTObject)VideoSwapChainPanel).NativeObject.ThisPtr;
        _swapChainAttached = _session.Renderer.AttachSwapChainPanel(panelPtr, physW, physH, dpi);
        RootHost.Focus(FocusState.Programmatic);
    }

    private void OnSwapChainPanelSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!_swapChainAttached)
        {
            return;
        }
        float dpi = Win32Interop.GetDpiScale(_hwnd);
        int physW = Math.Max(64, (int)Math.Round(e.NewSize.Width * dpi));
        int physH = Math.Max(64, (int)Math.Round(e.NewSize.Height * dpi));
        _session.Renderer.ResizeSwapChain(physW, physH, dpi);

        if (_session.IsStreaming)
        {
            _resizeDebounceTimer.Stop();
            _resizeDebounceTimer.Start();
        }
    }

    private void OnFrameRendered(DecodedFrameMetrics metrics)
    {
        if (StartupVeil.Visibility == Visibility.Visible)
        {
            DispatcherQueue.TryEnqueue(() => StartupVeil.Visibility = Visibility.Collapsed);
        }
    }

    private void OnCursorShapeChanged(CursorShapeMessage cur)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_pointerLocked)
            {
                return;
            }
            if (!cur.Visible)
            {
                InputLayer.SetHardwareCursor(null);
            }
            else
            {
                var shape = Win32Interop.MapRemoteCursorShape(cur.Named);
                InputLayer.SetHardwareCursor(InputSystemCursor.Create(shape));
            }
        });
    }

    private void OnRemoteClipboardReceived(string text)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (text == _lastSyncedClipboard)
            {
                return;
            }
            try
            {
                _lastSyncedClipboard = text;
                var pkg = new DataPackage();
                pkg.SetText(text);
                Clipboard.SetContent(pkg);
            }
            catch { }
        });
    }

    private void OnSessionStateChanged()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!string.IsNullOrEmpty(_session.WindowTitle))
            {
                Title = _session.WindowTitle;
                DockTitle.Text = _session.WindowTitle;
            }
            UpdateHudAndButtons();
        });
    }

    private void UpdateHudAndButtons()
    {
        var t = _session.Telemetry;
        if (StartupVeil.Visibility == Visibility.Visible)
        {
            LoadingMeta.Text = $"已收 {t.VideoFramesReceived} 帧 · 已渲染 {t.VideoFramesDecoded} 帧" +
                               (string.IsNullOrEmpty(t.Resolution) ? "" : $" · {t.Resolution}");
        }

        St444Btn.Content = _session.LosslessRefinementEnabled ? "4:4:4 开" : "4:4:4 关";
        AudioBtn.Content = _session.AudioMuted ? "静音" : "音频";
        LockBtn.Content = _pointerLocked ? "解锁鼠" : "FPS 锁鼠";
        FullscreenBtn.Content = _isFullscreen ? "退出全屏" : "全屏";

        if (TelemetryHud.Visibility == Visibility.Visible)
        {
            HudModeText.Text = $"{t.ActiveMode} · {_session.DecoderName}";
            HudFpsText.Text = $"{t.Fps:F1} fps";
            HudLatencyText.Text = $"RTT {t.RttMs:F1} ms · 编码 {t.HostEncodeMs:F1} ms · GPU 解渲 {t.ClientDecodeMs:F2} ms";
            string st444State = !_session.LosslessRefinementEnabled
                ? "ST-444 关"
                : (t.St444Active ? $"ST-444 ({t.St444TilesApplied} 块)" : "ST-444 待机");
            HudStreamText.Text = $"{t.BitrateMbps:F1} Mbps · {t.Resolution} · {st444State}";
            HudGpuText.Text = $"Direct3D 11 HLSL · {_session.Renderer.AdapterName}";
        }
    }

    // MARK: - Pointer & Keyboard Input Forwarding

    private void OnPointerMoved(object sender, PointerRoutedEventArgs e)
    {
        var pt = e.GetCurrentPoint(InputLayer).Position;
        if (!_pointerLocked && pt.Y <= 18)
        {
            ShowDockTemporarily();
        }
        if (_pointerLocked)
        {
            return;
        }
        var (nx, ny) = _session.Renderer.MapPanelPointToNormalized(pt.X, pt.Y, InputLayer.ActualWidth, InputLayer.ActualHeight);
        _session.SendInput(InputPacketEncoder.MouseMove(nx, ny));
    }

    private void OnPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        RootHost.Focus(FocusState.Programmatic);
        var cp = e.GetCurrentPoint(InputLayer);
        var props = cp.Properties;
        var (nx, ny) = _pointerLocked
            ? (-1f, -1f)
            : _session.Renderer.MapPanelPointToNormalized(cp.Position.X, cp.Position.Y, InputLayer.ActualWidth, InputLayer.ActualHeight);

        if (props.IsLeftButtonPressed && !_leftDown)
        {
            _leftDown = true;
            _session.SendInput(InputPacketEncoder.MouseButton(1, true, nx, ny));
        }
        if (props.IsRightButtonPressed && !_rightDown)
        {
            _rightDown = true;
            _session.SendInput(InputPacketEncoder.MouseButton(2, true, nx, ny));
        }
        if (props.IsMiddleButtonPressed && !_middleDown)
        {
            _middleDown = true;
            _session.SendInput(InputPacketEncoder.MouseButton(3, true, nx, ny));
        }
    }

    private void OnPointerReleased(object sender, PointerRoutedEventArgs e)
    {
        var cp = e.GetCurrentPoint(InputLayer);
        var props = cp.Properties;
        var (nx, ny) = _pointerLocked
            ? (-1f, -1f)
            : _session.Renderer.MapPanelPointToNormalized(cp.Position.X, cp.Position.Y, InputLayer.ActualWidth, InputLayer.ActualHeight);

        if (!props.IsLeftButtonPressed && _leftDown)
        {
            _leftDown = false;
            _session.SendInput(InputPacketEncoder.MouseButton(1, false, nx, ny));
        }
        if (!props.IsRightButtonPressed && _rightDown)
        {
            _rightDown = false;
            _session.SendInput(InputPacketEncoder.MouseButton(2, false, nx, ny));
        }
        if (!props.IsMiddleButtonPressed && _middleDown)
        {
            _middleDown = false;
            _session.SendInput(InputPacketEncoder.MouseButton(3, false, nx, ny));
        }
    }

    private void OnPointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        var props = e.GetCurrentPoint(InputLayer).Properties;
        float delta = props.MouseWheelDelta / 120.0f;
        if (props.IsHorizontalMouseWheel)
        {
            _session.SendInput(InputPacketEncoder.MouseScroll(delta, 0f));
        }
        else
        {
            _session.SendInput(InputPacketEncoder.MouseScroll(0f, delta));
        }
    }

    private async void OnPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.F11)
        {
            SetFullscreen(!_isFullscreen);
            e.Handled = true;
            return;
        }

        bool ctrl = (InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control) & CoreVirtualKeyStates.Down) != 0;
        bool alt = (InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Menu) & CoreVirtualKeyStates.Down) != 0;
        if (ctrl && alt)
        {
            switch (e.Key)
            {
                case VirtualKey.I:
                    ToggleHud();
                    e.Handled = true;
                    return;
                case VirtualKey.G:
                    SetPointerLock(!_pointerLocked);
                    e.Handled = true;
                    return;
                case VirtualKey.L:
                    await _session.ToggleLosslessRefinementAsync();
                    UpdateHudAndButtons();
                    e.Handled = true;
                    return;
                case VirtualKey.F:
                    SetFullscreen(!_isFullscreen);
                    e.Handled = true;
                    return;
            }
        }

        if (!e.KeyStatus.WasKeyDown)
        {
            if (KeycodeMap.Win32VkToEvdev((int)e.Key) is ushort evdev)
            {
                _session.SendInput(InputPacketEncoder.KeyEvent(evdev, pressed: true));
            }
        }
        e.Handled = true;
    }

    private void OnPreviewKeyUp(object sender, KeyRoutedEventArgs e)
    {
        if (KeycodeMap.Win32VkToEvdev((int)e.Key) is ushort evdev)
        {
            _session.SendInput(InputPacketEncoder.KeyEvent(evdev, pressed: false));
        }
        e.Handled = true;
    }

    // MARK: - Native Full-Screen, FPS Lock, Resize & Lifecycle

    public void SetFullscreen(bool enable)
    {
        if (_isFullscreen == enable)
        {
            return;
        }
        _isFullscreen = enable;
        _appWindow.SetPresenter(enable ? AppWindowPresenterKind.FullScreen : AppWindowPresenterKind.Overlapped);
        UpdateHudAndButtons();
    }

    private void SetPointerLock(bool lockOn)
    {
        if (_pointerLocked == lockOn)
        {
            return;
        }
        _pointerLocked = lockOn;
        Win32Interop.ClipPointerToHwnd(_hwnd, lockOn);
        InputLayer.SetHardwareCursor(lockOn ? null : InputSystemCursor.Create(InputSystemCursorShape.Arrow));
        if (lockOn)
        {
            ControlDock.Visibility = Visibility.Collapsed;
        }
        else
        {
            ShowDockTemporarily();
        }
        _ = _session.SetCursorOverlayAsync(!lockOn);
        UpdateHudAndButtons();
    }

    private void ToggleHud()
    {
        TelemetryHud.Visibility = TelemetryHud.Visibility == Visibility.Visible
            ? Visibility.Collapsed
            : Visibility.Visible;
        UpdateHudAndButtons();
    }

    private void ShowDockTemporarily()
    {
        ControlDock.Visibility = Visibility.Visible;
        _dockHideTimer.Stop();
        _dockHideTimer.Start();
    }

    private async Task SendViewportResizeAsync()
    {
        double w = VideoSwapChainPanel.ActualWidth;
        double h = VideoSwapChainPanel.ActualHeight;
        if (w < 320 || h < 240)
        {
            return;
        }
        float dpi = Win32Interop.GetDpiScale(_hwnd);
        ushort physW = (ushort)Math.Clamp(((int)Math.Round(w * dpi)) & ~1, 640, 3840);
        ushort physH = (ushort)Math.Clamp(((int)Math.Round(h * dpi)) & ~1, 480, 2160);
        if (Math.Abs(physW - _session.Renderer.VideoWidth) < 8 && Math.Abs(physH - _session.Renderer.VideoHeight) < 8)
        {
            return;
        }
        await _session.ResizeSessionAsync(physW, physH, dpi);
    }

    private async void OnWindowActivated(object sender, WindowActivatedEventArgs args)
    {
        if (args.WindowActivationState == WindowActivationState.Deactivated)
        {
            if (_pointerLocked)
            {
                SetPointerLock(false);
            }
            return;
        }

        try
        {
            var view = Clipboard.GetContent();
            if (view.Contains(StandardDataFormats.Text))
            {
                string txt = await view.GetTextAsync();
                if (!string.IsNullOrEmpty(txt) && txt != _lastSyncedClipboard)
                {
                    _lastSyncedClipboard = txt;
                    await _session.SendClipboardAsync(txt);
                }
            }
        }
        catch { }
    }

    private async void OnWindowClosed(object sender, WindowEventArgs args)
    {
        _hudTimer.Stop();
        _dockHideTimer.Stop();
        _resizeDebounceTimer.Stop();
        if (_pointerLocked)
        {
            SetPointerLock(false);
        }
        Win32Interop.RemoveWindowSubclass(_hwnd, _subclassProc, SubclassId);

        _session.FrameRendered -= OnFrameRendered;
        _session.CursorShapeChanged -= OnCursorShapeChanged;
        _session.RemoteClipboardReceived -= OnRemoteClipboardReceived;
        _session.StateChanged -= OnSessionStateChanged;

        if (_swapChainAttached)
        {
            nint panelPtr = ((IWinRTObject)VideoSwapChainPanel).NativeObject.ThisPtr;
            _session.Renderer.DetachSwapChainPanel(panelPtr);
            _swapChainAttached = false;
        }

        if (!_closingFromRemote && _session.IsStreaming)
        {
            await _session.DetachSessionAsync();
        }
    }

    private void OnDockPointerEntered(object sender, PointerRoutedEventArgs e)
    {
        _dockHovered = true;
        _dockHideTimer.Stop();
    }

    private void OnDockPointerExited(object sender, PointerRoutedEventArgs e)
    {
        _dockHovered = false;
        _dockHideTimer.Start();
    }

    private void OnToggleFullscreenClick(object sender, RoutedEventArgs e) => SetFullscreen(!_isFullscreen);

    private void OnToggleScaleClick(object sender, RoutedEventArgs e)
    {
        bool fill = !_session.Renderer.FillMode;
        _session.Renderer.FillMode = fill;
        ScaleBtn.Content = fill ? "铺满" : "适应";
    }

    private async void OnToggleSt444Click(object sender, RoutedEventArgs e)
    {
        await _session.ToggleLosslessRefinementAsync();
        UpdateHudAndButtons();
    }

    private void OnToggleAudioClick(object sender, RoutedEventArgs e)
    {
        _session.AudioMuted = !_session.AudioMuted;
        UpdateHudAndButtons();
    }

    private void OnTogglePointerLockClick(object sender, RoutedEventArgs e) => SetPointerLock(!_pointerLocked);
    private void OnToggleHudClick(object sender, RoutedEventArgs e) => ToggleHud();
    private async void OnRefreshKeyframeClick(object sender, RoutedEventArgs e) => await _session.RequestKeyframeAsync("user_refresh");
    private void OnDetachClick(object sender, RoutedEventArgs e) => Close();
}
