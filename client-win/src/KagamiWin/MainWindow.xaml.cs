// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using KagamiCore;

namespace KagamiWin;

public partial class MainWindow : Window
{
    private readonly HostStore _hostStore = new();
    private readonly KagamiSession _session = new(enableAudioPlayback: true);
    private PlayerWindow? _playerWindow;
    private string _selectedCategory = "all";
    private bool _pendingFullscreen;

    private static readonly (string Id, string Label)[] Categories =
    [
        ("all", "全部应用"),
        ("desktop", "云桌面"),
        ("apps", "应用与游戏"),
        ("diagnostic", "工具与诊断"),
    ];

    public MainWindow()
    {
        InitializeComponent();
        SourceInitialized += (_, _) => Win32Interop.ApplyWindows11Chrome(this, ThemeManager.IsDark);
        Loaded += OnLoaded;
        Closed += OnWindowClosed;

        _session.StateChanged += () => Dispatcher.BeginInvoke(RefreshUi);
        _session.ErrorOccurred += err => Dispatcher.BeginInvoke(() =>
        {
            ErrorText.Text = err;
            ErrorBanner.Visibility = Visibility.Visible;
        });
        _session.SessionStopped += reason => Dispatcher.BeginInvoke(() =>
        {
            if (_playerWindow is not null)
            {
                _playerWindow.CloseFromRemoteExit();
                _playerWindow = null;
            }
            RefreshUi();
        });
    }

    private async void OnLoaded(object sender, RoutedEventArgs e)
    {
        FfmpegWarningBanner.Visibility = FfmpegBootstrap.EnsureInitialized()
            ? Visibility.Collapsed
            : Visibility.Visible;
        BuildSidebar();
        RefreshUi();
        await ConnectSelectedHostAsync();
    }

    private async void OnWindowClosed(object? sender, EventArgs e)
    {
        if (_playerWindow is not null)
        {
            _playerWindow.CloseFromRemoteExit();
            _playerWindow = null;
        }
        await _session.DisposeAsync();
    }

    private async Task ConnectSelectedHostAsync()
    {
        var profile = _hostStore.SelectedHost;
        StatusLabel.Text = "正在连接...";
        StatusDot.Fill = (Brush)FindResource("WarnBrush");
        RttLabel.Text = "";
        ErrorBanner.Visibility = Visibility.Collapsed;

        try
        {
            await _session.ConnectAsync(new ConnectionConfig(
                profile.Host,
                profile.Port,
                ExpectedFingerprint: string.IsNullOrWhiteSpace(profile.Fingerprint) ? null : profile.Fingerprint,
                AllowInsecure: true,
                ClientName: $"kagami-win ({Environment.MachineName})"));
        }
        catch (Exception ex)
        {
            StatusLabel.Text = "连接失败";
            StatusDot.Fill = (Brush)FindResource("DangerBrush");
            ErrorText.Text = $"无法连接到 {profile.Host}:{profile.Port} — {ex.Message}";
            ErrorBanner.Visibility = Visibility.Visible;
        }
        RefreshUi();
    }

    private void BuildSidebar()
    {
        HostListPanel.Children.Clear();
        foreach (var host in _hostStore.Hosts)
        {
            bool selected = host.Id == _hostStore.SelectedHost.Id;
            var card = new Border
            {
                CornerRadius = new CornerRadius(9),
                Padding = new Thickness(10, 8, 8, 8),
                Margin = new Thickness(0, 0, 0, 4),
                Cursor = System.Windows.Input.Cursors.Hand,
                Background = selected ? (Brush)FindResource("SelectionBrush") : Brushes.Transparent,
            };

            var dock = new DockPanel();
            var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            DockPanel.SetDock(actions, Dock.Right);

            var editBtn = new Button
            {
                Content = "编辑",
                Style = (Style)FindResource("SubtleButton"),
                Padding = new Thickness(5, 2, 5, 2),
                FontSize = 11,
            };
            editBtn.Click += async (_, ev) =>
            {
                ev.Handled = true;
                var dlg = new HostEditorDialog(host) { Owner = this };
                if (dlg.ShowDialog() == true)
                {
                    _hostStore.Upsert(dlg.Result);
                    BuildSidebar();
                    await ConnectSelectedHostAsync();
                }
            };
            actions.Children.Add(editBtn);

            if (_hostStore.Hosts.Count > 1)
            {
                var delBtn = new Button
                {
                    Content = "×",
                    Style = (Style)FindResource("SubtleButton"),
                    Padding = new Thickness(5, 2, 5, 2),
                    FontSize = 12,
                };
                delBtn.Click += async (_, ev) =>
                {
                    ev.Handled = true;
                    _hostStore.Delete(host.Id);
                    BuildSidebar();
                    await ConnectSelectedHostAsync();
                };
                actions.Children.Add(delBtn);
            }

            var info = new StackPanel();
            info.Children.Add(new TextBlock
            {
                Text = host.Name,
                FontSize = 13,
                FontWeight = selected ? FontWeights.SemiBold : FontWeights.Medium,
                Foreground = (Brush)FindResource("InkPrimaryBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            info.Children.Add(new TextBlock
            {
                Text = $"{host.Host}:{host.Port}",
                FontFamily = (FontFamily)FindResource("MonoFont"),
                FontSize = 11,
                Foreground = (Brush)FindResource("InkMutedBrush"),
            });

            dock.Children.Add(actions);
            dock.Children.Add(info);
            card.Child = dock;

            card.MouseLeftButtonUp += async (_, _) =>
            {
                if (_hostStore.SelectedHostId != host.Id || !_session.IsConnected)
                {
                    _hostStore.SelectedHostId = host.Id;
                    BuildSidebar();
                    await ConnectSelectedHostAsync();
                }
            };

            HostListPanel.Children.Add(card);
        }

        CategoryListPanel.Children.Clear();
        foreach (var (id, label) in Categories)
        {
            bool active = _selectedCategory == id;
            var btn = new Button
            {
                Content = label,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(10, 7, 10, 7),
                Margin = new Thickness(0, 0, 0, 2),
                FontSize = 13,
                FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal,
                Foreground = active ? (Brush)FindResource("AccentBrush") : (Brush)FindResource("InkSecondaryBrush"),
                Background = active ? (Brush)FindResource("SelectionBrush") : Brushes.Transparent,
                Style = (Style)FindResource("SubtleButton"),
            };
            btn.Click += (_, _) =>
            {
                _selectedCategory = id;
                BuildSidebar();
                RefreshUi();
            };
            CategoryListPanel.Children.Add(btn);
        }
    }

    private void RefreshUi()
    {
        ThemeButton.Content = ThemeManager.IsDark ? "浅色" : "深色";

        // Status Card
        if (_session.IsConnected)
        {
            StatusDot.Fill = (Brush)FindResource("LiveBrush");
            StatusLabel.Text = string.IsNullOrEmpty(_session.HostName) ? "已连接" : _session.HostName;
            RttLabel.Text = _session.Telemetry.RttMs > 0 ? $"{_session.Telemetry.RttMs:F1} ms" : "";
            EncoderLabel.Text = string.IsNullOrEmpty(_session.EncoderName)
                ? "QUIC v1 · kagami/1"
                : $"{_session.EncoderName} · QUIC v1";
            if (!string.IsNullOrEmpty(_session.PeerFingerprint))
            {
                string fp = _session.PeerFingerprint;
                FingerprintButton.Content = $"SHA256 {fp[..Math.Min(17, fp.Length)]}…";
            }
        }
        else
        {
            StatusDot.Fill = (Brush)FindResource("InkMutedBrush");
            if (StatusLabel.Text != "连接失败")
            {
                StatusLabel.Text = "未连接";
            }
            RttLabel.Text = "";
        }

        // Active Running Session Banner
        var running = _session.RunningSessionOnHost;
        if (running is not null)
        {
            ActiveSessionBanner.Visibility = Visibility.Visible;
            ActiveSessionTitle.Text = $"运行中 · {running.WindowTitle}";
            ActiveSessionMeta.Text = $"{running.Width}×{running.Height} · {running.Fps} fps · {running.Codec.ToUpperInvariant()} · {running.EncoderName}" +
                                     (running.AudioEnabled ? " · Opus" : "");
        }
        else
        {
            ActiveSessionBanner.Visibility = Visibility.Collapsed;
        }

        // If streaming started from a launch call, open PlayerWindow automatically
        if (_session.IsStreaming && _playerWindow is null)
        {
            OpenPlayerWindow(_pendingFullscreen);
            _pendingFullscreen = false;
        }

        // Filter apps
        var allApps = _session.Apps;
        List<AppEntry> filtered = _selectedCategory switch
        {
            "desktop" => allApps.Where(IsDesktopApp).ToList(),
            "apps" => allApps.Where(a => !IsDesktopApp(a) && !IsDiagnosticApp(a)).ToList(),
            "diagnostic" => allApps.Where(IsDiagnosticApp).ToList(),
            _ => allApps,
        };

        PageTitleText.Text = Categories.First(c => c.Id == _selectedCategory).Label;
        AppCountText.Text = $"{filtered.Count} 项";

        if (!_session.IsConnected || allApps.Count == 0)
        {
            DesktopSection.Visibility = Visibility.Collapsed;
            AppsSection.Visibility = Visibility.Collapsed;
            EmptyStateCard.Visibility = Visibility.Visible;
            EmptyTitle.Text = _session.IsConnected ? "远程主机暂无可投影应用" : "未连接到远程主机";
            EmptySubtitle.Text = _session.IsConnected
                ? "请检查 host-rs 应用目录或点击右上角刷新"
                : $"目标地址: {_hostStore.SelectedHost.Host}:{_hostStore.SelectedHost.Port}";
            return;
        }

        EmptyStateCard.Visibility = Visibility.Collapsed;

        var desktops = filtered.Where(IsDesktopApp).ToList();
        var nonDesktops = filtered.Where(a => !IsDesktopApp(a)).ToList();

        // Render Remote Desktop Hero Cards
        DesktopGrid.Children.Clear();
        if (desktops.Count > 0)
        {
            DesktopSection.Visibility = Visibility.Visible;
            DesktopGrid.Columns = desktops.Count == 1 ? 1 : 2;
            foreach (var app in desktops)
            {
                DesktopGrid.Children.Add(BuildDesktopCard(app, running?.AppId == app.Id));
            }
        }
        else
        {
            DesktopSection.Visibility = Visibility.Collapsed;
        }

        // Render Apps & Games List
        AppRowsPanel.Children.Clear();
        if (nonDesktops.Count > 0)
        {
            AppsSection.Visibility = Visibility.Visible;
            AppsSectionHeading.Text = _selectedCategory == "diagnostic" ? "工具与诊断" : "云应用与游戏";
            for (int i = 0; i < nonDesktops.Count; i++)
            {
                var app = nonDesktops[i];
                AppRowsPanel.Children.Add(BuildAppRow(app, running?.AppId == app.Id, i < nonDesktops.Count - 1));
            }
        }
        else
        {
            AppsSection.Visibility = Visibility.Collapsed;
        }
    }

    private Border BuildDesktopCard(AppEntry app, bool isRunning)
    {
        var card = new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(16),
            Margin = new Thickness(0, 0, 12, 10),
            Background = (Brush)FindResource("SurfaceBrush"),
            BorderBrush = isRunning ? (Brush)FindResource("LiveBrush") : (Brush)FindResource("HairlineBrush"),
            BorderThickness = new Thickness(1),
        };

        var root = new StackPanel();
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };

        var iconWell = new Border
        {
            Width = 36,
            Height = 36,
            CornerRadius = new CornerRadius(9),
            Background = (Brush)FindResource("IconWellBrush"),
            Margin = new Thickness(0, 0, 12, 0),
            Child = new TextBlock
            {
                Text = "桌面",
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = (Brush)FindResource("AccentBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        DockPanel.SetDock(iconWell, Dock.Left);
        header.Children.Add(iconWell);

        var resChip = new Border
        {
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(7, 2, 7, 2),
            Background = (Brush)FindResource("ChipBrush"),
            VerticalAlignment = VerticalAlignment.Top,
            Child = new TextBlock
            {
                Text = $"{app.DefaultWidth}×{app.DefaultHeight}",
                FontSize = 11,
                Foreground = (Brush)FindResource("InkSecondaryBrush"),
            },
        };
        DockPanel.SetDock(resChip, Dock.Right);
        header.Children.Add(resChip);

        var titleStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        titleStack.Children.Add(new TextBlock
        {
            Text = app.Name,
            FontSize = 14.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = (Brush)FindResource("InkPrimaryBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        titleStack.Children.Add(new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(app.Description) ? "低延迟自适应桌面投影" : app.Description,
            FontSize = 12,
            Margin = new Thickness(0, 2, 0, 0),
            Foreground = (Brush)FindResource("InkSecondaryBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        header.Children.Add(titleStack);
        root.Children.Add(header);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 6, 0, 0) };
        var winBtn = new Button
        {
            Content = isRunning ? "进入窗口" : "窗口打开",
            Style = (Style)FindResource("SecondaryPillButton"),
            Margin = new Thickness(0, 0, 8, 0),
        };
        winBtn.Click += async (_, _) => await LaunchSelectedAsync(app, fullscreen: false);

        var fsBtn = new Button
        {
            Content = "全屏连接",
            Style = (Style)FindResource("PrimaryPillButton"),
        };
        fsBtn.Click += async (_, _) => await LaunchSelectedAsync(app, fullscreen: true);

        actions.Children.Add(winBtn);
        actions.Children.Add(fsBtn);
        root.Children.Add(actions);

        card.Child = root;
        return card;
    }

    private Border BuildAppRow(AppEntry app, bool isRunning, bool showDivider)
    {
        var row = new Border
        {
            Padding = new Thickness(16, 12, 16, 12),
            BorderBrush = (Brush)FindResource("HairlineSubtleBrush"),
            BorderThickness = showDivider ? new Thickness(0, 0, 0, 1) : new Thickness(0),
        };

        var dock = new DockPanel();

        var launchBtn = new Button
        {
            Content = isRunning ? "进入窗口" : "启动",
            Style = isRunning ? (Style)FindResource("PrimaryPillButton") : (Style)FindResource("SecondaryPillButton"),
            VerticalAlignment = VerticalAlignment.Center,
            MinWidth = 76,
        };
        launchBtn.Click += async (_, _) => await LaunchSelectedAsync(app, fullscreen: false);
        DockPanel.SetDock(launchBtn, Dock.Right);
        dock.Children.Add(launchBtn);

        var resText = new TextBlock
        {
            Text = $"{app.DefaultWidth}×{app.DefaultHeight}",
            FontSize = 12,
            Foreground = (Brush)FindResource("InkMutedBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(12, 0, 16, 0),
        };
        DockPanel.SetDock(resText, Dock.Right);
        dock.Children.Add(resText);

        var iconWell = new Border
        {
            Width = 34,
            Height = 34,
            CornerRadius = new CornerRadius(8),
            Background = (Brush)FindResource("IconWellBrush"),
            Margin = new Thickness(0, 0, 12, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = CategoryBadge(app.Category),
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = (Brush)FindResource("AccentBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        DockPanel.SetDock(iconWell, Dock.Left);
        dock.Children.Add(iconWell);

        var textStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var titleLine = new StackPanel { Orientation = Orientation.Horizontal };
        titleLine.Children.Add(new TextBlock
        {
            Text = app.Name,
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = (Brush)FindResource("InkPrimaryBrush"),
        });
        if (isRunning)
        {
            titleLine.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(5),
                Padding = new Thickness(6, 1, 6, 1),
                Margin = new Thickness(8, 0, 0, 0),
                Background = (Brush)FindResource("LiveSoftBrush"),
                Child = new TextBlock
                {
                    Text = "运行中",
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = (Brush)FindResource("LiveBrush"),
                },
            });
        }
        textStack.Children.Add(titleLine);

        if (!string.IsNullOrWhiteSpace(app.Description))
        {
            textStack.Children.Add(new TextBlock
            {
                Text = app.Description,
                FontSize = 12,
                Margin = new Thickness(0, 2, 0, 0),
                Foreground = (Brush)FindResource("InkSecondaryBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
        }

        dock.Children.Add(textStack);
        row.Child = dock;
        return row;
    }

    private async Task LaunchSelectedAsync(AppEntry app, bool fullscreen)
    {
        if (!_session.IsConnected)
        {
            return;
        }
        ErrorBanner.Visibility = Visibility.Collapsed;
        _pendingFullscreen = fullscreen;

        string codec = (CodecCombo.SelectedItem as ComboBoxItem)?.Tag?.ToString() ?? "hevc";
        uint fps = uint.TryParse((FpsCombo.SelectedItem as ComboBoxItem)?.Tag?.ToString(), out var f) ? f : 60;
        bool audio = AudioCheck.IsChecked == true;
        var (w, h) = ResolveTargetResolution(app);

        var dpi = VisualTreeHelper.GetDpi(this);
        float scale = (float)Math.Clamp(dpi.DpiScaleX, 1.0, 2.5);

        OpenPlayerWindow(fullscreen, app.Name);
        try
        {
            await _session.LaunchAppAsync(app, w, h, fps, codec, audio, scale);
        }
        catch (Exception ex)
        {
            ErrorText.Text = $"启动失败: {ex.Message}";
            ErrorBanner.Visibility = Visibility.Visible;
        }
    }

    private void OpenPlayerWindow(bool fullscreen, string? initialTitle = null)
    {
        if (_playerWindow is not null)
        {
            _playerWindow.Activate();
            if (fullscreen)
            {
                _playerWindow.SetFullscreen(true);
            }
            return;
        }

        _playerWindow = new PlayerWindow(_session, initialTitle ?? _session.WindowTitle, fullscreen);
        _playerWindow.Closed += (_, _) => _playerWindow = null;
        _playerWindow.Show();
    }

    private (ushort Width, ushort Height) ResolveTargetResolution(AppEntry app)
    {
        string tag = (ResCombo.SelectedItem as ComboBoxItem)?.Tag?.ToString() ?? "default";
        return tag switch
        {
            "1920x1080" => (1920, 1080),
            "2560x1440" => (2560, 1440),
            "3840x2160" => (3840, 2160),
            _ => (app.DefaultWidth, app.DefaultHeight),
        };
    }

    private static bool IsDesktopApp(AppEntry app) =>
        app.Category.Contains("desktop", StringComparison.OrdinalIgnoreCase)
        || app.Id.Contains("desktop", StringComparison.OrdinalIgnoreCase)
        || app.Id.Equals("kde", StringComparison.OrdinalIgnoreCase);

    private static bool IsDiagnosticApp(AppEntry app) =>
        app.Category.Contains("diagnostic", StringComparison.OrdinalIgnoreCase)
        || app.Category.Contains("test", StringComparison.OrdinalIgnoreCase)
        || app.Id.Equals("test", StringComparison.OrdinalIgnoreCase);

    private static string CategoryBadge(string category)
    {
        if (category.Contains("game", StringComparison.OrdinalIgnoreCase)) return "游戏";
        if (category.Contains("launcher", StringComparison.OrdinalIgnoreCase)) return "平台";
        if (category.Contains("diagnostic", StringComparison.OrdinalIgnoreCase)) return "诊断";
        if (category.Contains("browser", StringComparison.OrdinalIgnoreCase)) return "网页";
        return "应用";
    }

    private async void OnAddHost(object sender, RoutedEventArgs e)
    {
        var dlg = new HostEditorDialog { Owner = this };
        if (dlg.ShowDialog() == true)
        {
            _hostStore.Upsert(dlg.Result);
            BuildSidebar();
            await ConnectSelectedHostAsync();
        }
    }

    private async void OnRefresh(object sender, RoutedEventArgs e)
    {
        if (_session.IsConnected)
        {
            await _session.RefreshAppsAsync();
        }
        else
        {
            await ConnectSelectedHostAsync();
        }
    }

    private void OnToggleTheme(object sender, RoutedEventArgs e)
    {
        ((App)Application.Current).ToggleTheme();
        BuildSidebar();
        RefreshUi();
    }

    private void OnCopyFingerprint(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrEmpty(_session.PeerFingerprint))
        {
            Clipboard.SetText(_session.PeerFingerprint);
            FingerprintButton.Content = "已复制 SHA-256 指纹";
        }
    }

    private void OnDismissError(object sender, RoutedEventArgs e)
    {
        ErrorBanner.Visibility = Visibility.Collapsed;
    }

    private async void OnAttachRunningSession(object sender, RoutedEventArgs e)
    {
        var running = _session.RunningSessionOnHost;
        if (running is null)
        {
            return;
        }
        var app = _session.Apps.FirstOrDefault(a => a.Id == running.AppId)
            ?? new AppEntry
            {
                Id = running.AppId,
                Name = running.WindowTitle,
                DefaultWidth = running.Width,
                DefaultHeight = running.Height,
            };
        await LaunchSelectedAsync(app, fullscreen: false);
    }

    private async void OnStopRunningSession(object sender, RoutedEventArgs e)
    {
        await _session.StopRemoteSessionAsync();
    }
}
