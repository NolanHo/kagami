// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using KagamiCore;

namespace KagamiWin;

public partial class PlayerWindow : Window
{
    private readonly KagamiSession _session;
    private WriteableBitmap? _bitmap;
    private DecodedBgraFrame? _pendingFrame;
    private int _renderScheduled;
    private int _frameWidth;
    private int _frameHeight;

    private bool _isFullscreen;
    private WindowStyle _savedStyle;
    private ResizeMode _savedResize;
    private WindowState _savedState;
    private Rect _savedBounds;

    private bool _pointerLocked;
    private bool _closingFromRemote;
    private bool _dockHovered;
    private string _lastSyncedClipboard = "";

    private readonly DispatcherTimer _dockHideTimer;
    private readonly DispatcherTimer _resizeDebounceTimer;
    private readonly DispatcherTimer _hudTimer;
    private HwndSource? _hwndSource;

    public PlayerWindow(KagamiSession session, string title, bool startFullscreen)
    {
        InitializeComponent();
        _session = session;
        Title = title;
        DockTitle.Text = title;
        LoadingTitle.Text = $"正在启动 {title}...";

        _dockHideTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2.6) };
        _dockHideTimer.Tick += (_, _) =>
        {
            _dockHideTimer.Stop();
            if (!_dockHovered && !_pointerLocked)
            {
                ControlDock.Visibility = Visibility.Collapsed;
            }
        };

        _resizeDebounceTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(180) };
        _resizeDebounceTimer.Tick += async (_, _) =>
        {
            _resizeDebounceTimer.Stop();
            await SendViewportResizeAsync();
        };

        _hudTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(350) };
        _hudTimer.Tick += (_, _) => UpdateHudAndButtons();
        _hudTimer.Start();

        SourceInitialized += OnSourceInitialized;
        SizeChanged += (_, _) =>
        {
            if (IsLoaded && _session.IsStreaming)
            {
                _resizeDebounceTimer.Stop();
                _resizeDebounceTimer.Start();
            }
        };
        Activated += OnWindowActivated;
        Deactivated += (_, _) =>
        {
            if (_pointerLocked)
            {
                SetPointerLock(false);
            }
        };
        Closing += OnWindowClosing;

        _session.FrameDecoded += OnFrameDecoded;
        _session.CursorShapeChanged += OnCursorShapeChanged;
        _session.RemoteClipboardReceived += OnRemoteClipboardReceived;
        _session.StateChanged += OnSessionStateChanged;

        if (startFullscreen)
        {
            Loaded += (_, _) => SetFullscreen(true);
        }
        _dockHideTimer.Start();
    }

    public void CloseFromRemoteExit()
    {
        _closingFromRemote = true;
        Close();
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        Win32Interop.ApplyWindows11Chrome(this, isDark: true);
        var hwnd = new WindowInteropHelper(this).Handle;
        Win32Interop.RegisterRawMouse(hwnd);
        _hwndSource = HwndSource.FromHwnd(hwnd);
        _hwndSource?.AddHook(WndProc);
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == Win32Interop.WmInput && _pointerLocked)
        {
            if (Win32Interop.TryReadRawMouseDelta(lParam, out int dx, out int dy))
            {
                _session.SendInput(InputPacketEncoder.MouseMoveRelative(dx, dy));
            }
        }
        return IntPtr.Zero;
    }

    private void OnFrameDecoded(DecodedBgraFrame frame)
    {
        // Always overwrite latest pending frame so the UI thread never lags behind
        Interlocked.Exchange(ref _pendingFrame, frame);
        if (Interlocked.CompareExchange(ref _renderScheduled, 1, 0) == 0)
        {
            Dispatcher.BeginInvoke(DispatcherPriority.Render, RenderLatestFrame);
        }
    }

    private void RenderLatestFrame()
    {
        Interlocked.Exchange(ref _renderScheduled, 0);
        var frame = Interlocked.Exchange(ref _pendingFrame, null);
        if (frame is null)
        {
            return;
        }

        _frameWidth = frame.Width;
        _frameHeight = frame.Height;

        if (_bitmap is null || _bitmap.PixelWidth != frame.Width || _bitmap.PixelHeight != frame.Height)
        {
            _bitmap = new WriteableBitmap(frame.Width, frame.Height, 96, 96, PixelFormats.Pbgra32, null);
            VideoImage.Source = _bitmap;
        }

        _bitmap.Lock();
        try
        {
            int stride = frame.Width * 4;
            Marshal.Copy(frame.BgraBytes, 0, _bitmap.BackBuffer, Math.Min(frame.BgraBytes.Length, _bitmap.BackBufferStride * frame.Height));
            _bitmap.AddDirtyRect(new Int32Rect(0, 0, frame.Width, frame.Height));
        }
        finally
        {
            _bitmap.Unlock();
        }

        if (StartupVeil.Visibility == Visibility.Visible)
        {
            StartupVeil.Visibility = Visibility.Collapsed;
        }
    }

    private void OnCursorShapeChanged(CursorShapeMessage cur)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (_pointerLocked)
            {
                return;
            }
            ViewportGrid.Cursor = cur.Visible
                ? Win32Interop.MapRemoteCursor(cur.Named)
                : Cursors.None;
        });
    }

    private void OnRemoteClipboardReceived(string text)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (text == _lastSyncedClipboard)
            {
                return;
            }
            try
            {
                _lastSyncedClipboard = text;
                Clipboard.SetText(text);
            }
            catch { }
        });
    }

    private void OnSessionStateChanged()
    {
        Dispatcher.BeginInvoke(() =>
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
            LoadingMeta.Text = $"已收 {t.VideoFramesReceived} 帧 · 已解码 {t.VideoFramesDecoded} 帧" +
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
            HudLatencyText.Text = $"RTT {t.RttMs:F1} ms · 编码 {t.HostEncodeMs:F1} ms · 解码 {t.ClientDecodeMs:F1} ms";
            string st444State = !_session.LosslessRefinementEnabled
                ? "ST-444 关"
                : (t.St444Active ? $"ST-444 ({t.St444TilesApplied} 块)" : "ST-444 待机");
            HudStreamText.Text = $"{t.BitrateMbps:F1} Mbps · {t.Resolution} · {st444State}";
        }
    }

    // MARK: - Pointer & Keyboard Input Forwarding

    private bool TryMapPointToNormalized(Point pt, out float nx, out float ny)
    {
        nx = 0;
        ny = 0;
        double gw = ViewportGrid.ActualWidth;
        double gh = ViewportGrid.ActualHeight;
        if (gw <= 1 || gh <= 1)
        {
            return false;
        }

        double vw = VideoImage.ActualWidth;
        double vh = VideoImage.ActualHeight;
        if (vw <= 1 || vh <= 1)
        {
            nx = (float)Math.Clamp(pt.X / gw, 0, 1);
            ny = (float)Math.Clamp(pt.Y / gh, 0, 1);
            return true;
        }

        double ox = (gw - vw) * 0.5;
        double oy = (gh - vh) * 0.5;
        nx = (float)Math.Clamp((pt.X - ox) / vw, 0, 1);
        ny = (float)Math.Clamp((pt.Y - oy) / vh, 0, 1);
        return true;
    }

    private void OnViewportMouseMove(object sender, MouseEventArgs e)
    {
        var pos = e.GetPosition(ViewportGrid);
        if (!_pointerLocked && pos.Y <= 18)
        {
            ShowDockTemporarily();
        }
        if (_pointerLocked)
        {
            return;
        }
        if (TryMapPointToNormalized(pos, out float nx, out float ny))
        {
            _session.SendInput(InputPacketEncoder.MouseMove(nx, ny));
        }
    }

    private void OnViewportMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (IsInsideControlDock(e.OriginalSource as DependencyObject))
        {
            return;
        }
        byte btn = MapMouseButton(e.ChangedButton);
        if (btn == 0)
        {
            return;
        }
        if (_pointerLocked)
        {
            _session.SendInput(InputPacketEncoder.MouseButton(btn, true, -1f, -1f));
        }
        else if (TryMapPointToNormalized(e.GetPosition(ViewportGrid), out float nx, out float ny))
        {
            _session.SendInput(InputPacketEncoder.MouseButton(btn, true, nx, ny));
        }
    }

    private void OnViewportMouseUp(object sender, MouseButtonEventArgs e)
    {
        if (IsInsideControlDock(e.OriginalSource as DependencyObject))
        {
            return;
        }
        byte btn = MapMouseButton(e.ChangedButton);
        if (btn == 0)
        {
            return;
        }
        if (_pointerLocked)
        {
            _session.SendInput(InputPacketEncoder.MouseButton(btn, false, -1f, -1f));
        }
        else if (TryMapPointToNormalized(e.GetPosition(ViewportGrid), out float nx, out float ny))
        {
            _session.SendInput(InputPacketEncoder.MouseButton(btn, false, nx, ny));
        }
    }

    private void OnViewportMouseWheel(object sender, MouseWheelEventArgs e)
    {
        float dy = e.Delta / 120.0f;
        _session.SendInput(InputPacketEncoder.MouseScroll(0f, dy));
    }

    private async void OnPreviewKeyDown(object sender, KeyEventArgs e)
    {
        Key key = e.Key == Key.System ? e.SystemKey : e.Key;
        var mods = Keyboard.Modifiers;

        if (key == Key.F11)
        {
            SetFullscreen(!_isFullscreen);
            e.Handled = true;
            return;
        }

        if ((mods & (ModifierKeys.Control | ModifierKeys.Alt)) == (ModifierKeys.Control | ModifierKeys.Alt))
        {
            switch (key)
            {
                case Key.I:
                    ToggleHud();
                    e.Handled = true;
                    return;
                case Key.G:
                    SetPointerLock(!_pointerLocked);
                    e.Handled = true;
                    return;
                case Key.L:
                    await _session.ToggleLosslessRefinementAsync();
                    UpdateHudAndButtons();
                    e.Handled = true;
                    return;
                case Key.F:
                    SetFullscreen(!_isFullscreen);
                    e.Handled = true;
                    return;
            }
        }

        if (!e.IsRepeat)
        {
            int vk = KeyInterop.VirtualKeyFromKey(key);
            if (KeycodeMap.Win32VkToEvdev(vk) is ushort evdev)
            {
                _session.SendInput(InputPacketEncoder.KeyEvent(evdev, pressed: true));
            }
        }
        e.Handled = true;
    }

    private void OnPreviewKeyUp(object sender, KeyEventArgs e)
    {
        Key key = e.Key == Key.System ? e.SystemKey : e.Key;
        int vk = KeyInterop.VirtualKeyFromKey(key);
        if (KeycodeMap.Win32VkToEvdev(vk) is ushort evdev)
        {
            _session.SendInput(InputPacketEncoder.KeyEvent(evdev, pressed: false));
        }
        e.Handled = true;
    }

    private static byte MapMouseButton(MouseButton btn) => btn switch
    {
        MouseButton.Left => 1,
        MouseButton.Right => 2,
        MouseButton.Middle => 3,
        _ => 0,
    };

    private bool IsInsideControlDock(DependencyObject? source)
    {
        while (source is not null)
        {
            if (ReferenceEquals(source, ControlDock))
            {
                return true;
            }
            source = VisualTreeHelper.GetParent(source);
        }
        return false;
    }

    // MARK: - Window & Control Dock Actions

    public void SetFullscreen(bool enable)
    {
        if (_isFullscreen == enable)
        {
            return;
        }
        _isFullscreen = enable;
        if (enable)
        {
            _savedStyle = WindowStyle;
            _savedResize = ResizeMode;
            _savedState = WindowState;
            _savedBounds = new Rect(Left, Top, Width, Height);

            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            WindowState = WindowState.Normal;
            WindowState = WindowState.Maximized;
        }
        else
        {
            WindowState = _savedState == WindowState.Maximized ? WindowState.Maximized : WindowState.Normal;
            WindowStyle = _savedStyle;
            ResizeMode = _savedResize;
            if (_savedBounds.Width > 100 && _savedBounds.Height > 100)
            {
                Left = _savedBounds.Left;
                Top = _savedBounds.Top;
                Width = _savedBounds.Width;
                Height = _savedBounds.Height;
            }
        }
        UpdateHudAndButtons();
    }

    private void SetPointerLock(bool lockOn)
    {
        if (_pointerLocked == lockOn)
        {
            return;
        }
        _pointerLocked = lockOn;
        Win32Interop.ClipPointerToWindow(this, lockOn);
        ViewportGrid.Cursor = lockOn ? Cursors.None : Cursors.Arrow;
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
        double w = ViewportGrid.ActualWidth;
        double h = ViewportGrid.ActualHeight;
        if (w < 320 || h < 240)
        {
            return;
        }
        var dpi = VisualTreeHelper.GetDpi(this);
        ushort physW = (ushort)Math.Clamp(((int)(w * dpi.DpiScaleX)) & ~1, 640, 3840);
        ushort physH = (ushort)Math.Clamp(((int)(h * dpi.DpiScaleY)) & ~1, 480, 2160);
        if (Math.Abs(physW - _frameWidth) < 8 && Math.Abs(physH - _frameHeight) < 8)
        {
            return;
        }
        await _session.ResizeSessionAsync(physW, physH, (float)Math.Clamp(dpi.DpiScaleX, 1.0, 2.5));
    }

    private async void OnWindowActivated(object? sender, EventArgs e)
    {
        try
        {
            if (Clipboard.ContainsText())
            {
                string txt = Clipboard.GetText();
                if (!string.IsNullOrEmpty(txt) && txt != _lastSyncedClipboard)
                {
                    _lastSyncedClipboard = txt;
                    await _session.SendClipboardAsync(txt);
                }
            }
        }
        catch { }
    }

    private async void OnWindowClosing(object? sender, System.ComponentModel.CancelEventArgs e)
    {
        _hudTimer.Stop();
        _dockHideTimer.Stop();
        _resizeDebounceTimer.Stop();
        if (_pointerLocked)
        {
            SetPointerLock(false);
        }
        _hwndSource?.RemoveHook(WndProc);
        _session.FrameDecoded -= OnFrameDecoded;
        _session.CursorShapeChanged -= OnCursorShapeChanged;
        _session.RemoteClipboardReceived -= OnRemoteClipboardReceived;
        _session.StateChanged -= OnSessionStateChanged;

        if (!_closingFromRemote && _session.IsStreaming)
        {
            await _session.DetachSessionAsync();
        }
    }

    private void OnDockMouseEnter(object sender, MouseEventArgs e)
    {
        _dockHovered = true;
        _dockHideTimer.Stop();
    }

    private void OnDockMouseLeave(object sender, MouseEventArgs e)
    {
        _dockHovered = false;
        _dockHideTimer.Start();
    }

    private void OnToggleFullscreen(object sender, RoutedEventArgs e) => SetFullscreen(!_isFullscreen);

    private void OnToggleScale(object sender, RoutedEventArgs e)
    {
        bool fill = VideoImage.Stretch == Stretch.Uniform;
        VideoImage.Stretch = fill ? Stretch.UniformToFill : Stretch.Uniform;
        ScaleBtn.Content = fill ? "铺满" : "适应";
    }

    private async void OnToggleSt444(object sender, RoutedEventArgs e)
    {
        await _session.ToggleLosslessRefinementAsync();
        UpdateHudAndButtons();
    }

    private void OnToggleAudio(object sender, RoutedEventArgs e)
    {
        _session.AudioMuted = !_session.AudioMuted;
        UpdateHudAndButtons();
    }

    private void OnTogglePointerLock(object sender, RoutedEventArgs e) => SetPointerLock(!_pointerLocked);
    private void OnToggleHud(object sender, RoutedEventArgs e) => ToggleHud();
    private async void OnRefreshKeyframe(object sender, RoutedEventArgs e) => await _session.RequestKeyframeAsync("user_refresh");
    private void OnDetach(object sender, RoutedEventArgs e) => Close();
}
