// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using KagamiCore;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;

namespace KagamiWin;

public sealed partial class MainWindow : Window
{
    private readonly HostStore _hostStore = new();
    private readonly KagamiSession _session = new(enableAudioPlayback: true);
    private PlayerWindow? _playerWindow;
    private string _selectedCategory = "all";
    private bool _pendingFullscreen;

    private static readonly (string Id, string Label, string Glyph)[] Categories =
    [
        ("all", "全部应用", "\uE80A"),
        ("desktop", "云桌面", "\uE7F4"),
        ("apps", "应用与游戏", "\uE7FC"),
        ("diagnostic", "工具与诊断", "\uE9D9"),
    ];

    public MainWindow()
    {
        InitializeComponent();

        var appWin = Win32Interop.GetAppWindow(this);
        Win32Interop.ApplyAppIcon(appWin);
        appWin.Resize(new SizeInt32(1100, 720));

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);

        if (_session.Renderer.EnsureInitialized())
        {
            GpuAdapterBadge.Text = $"Direct3D 11 Zero-Copy · {_session.Renderer.AdapterName}";
        }

        _session.StateChanged += () => DispatcherQueue.TryEnqueue(RefreshUi);
        _session.ErrorOccurred += err => DispatcherQueue.TryEnqueue(() =>
        {
            ErrorInfoBar.Message = err;
            ErrorInfoBar.IsOpen = true;
        });
        _session.SessionStopped += _ => DispatcherQueue.TryEnqueue(() =>
        {
            if (_playerWindow is not null)
            {
                _playerWindow.CloseFromRemoteExit();
                _playerWindow = null;
            }
            RefreshUi();
        });

        RootGrid.Loaded += OnLoaded;
        Closed += OnWindowClosed;
    }

    private async void OnLoaded(object sender, RoutedEventArgs e)
    {
        FfmpegInfoBar.IsOpen = !FfmpegBootstrap.EnsureInitialized();
        BuildSidebar();
        RefreshUi();
        await ConnectSelectedHostAsync();
    }

    private async void OnWindowClosed(object sender, WindowEventArgs args)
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
        StatusDot.Fill = GetThemeBrush("WarnBrush");
        RttLabel.Text = "";
        ErrorInfoBar.IsOpen = false;
        EmptySpinner.IsActive = true;

        try
        {
            await _session.ConnectAsync(new ConnectionConfig(
                profile.Host,
                profile.Port,
                ExpectedFingerprint: string.IsNullOrWhiteSpace(profile.Fingerprint) ? null : profile.Fingerprint,
                AllowInsecure: true,
                ClientName: $"kagami-winui3 ({Environment.MachineName})"));
        }
        catch (Exception ex)
        {
            StatusLabel.Text = "连接失败";
            StatusDot.Fill = GetThemeBrush("DangerBrush");
            ErrorInfoBar.Message = $"无法连接到 {profile.Host}:{profile.Port} — {ex.Message}";
            ErrorInfoBar.IsOpen = true;
            EmptySpinner.IsActive = false;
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
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(10, 7, 6, 7),
                Background = selected ? GetThemeBrush("SelectionGlassBrush") : new SolidColorBrush(Colors.Transparent),
            };

            var row = new Grid();
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var info = new StackPanel { Spacing = 1 };
            info.Children.Add(new TextBlock
            {
                Text = host.Name,
                FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
                FontSize = 13,
                FontWeight = selected ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Medium,
                Foreground = GetThemeBrush("InkPrimaryBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            info.Children.Add(new TextBlock
            {
                Text = $"{host.Host}:{host.Port}",
                FontFamily = (FontFamily)Application.Current.Resources["MonoFont"],
                FontSize = 11,
                Foreground = GetThemeBrush("InkMutedBrush"),
            });
            Grid.SetColumn(info, 0);
            row.Children.Add(info);

            var btns = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
            var editBtn = new Button
            {
                Content = new FontIcon { Glyph = "\uE70F", FontSize = 11 },
                Padding = new Thickness(6, 4, 6, 4),
                Background = new SolidColorBrush(Colors.Transparent),
                BorderThickness = new Thickness(0),
            };
            editBtn.Click += async (_, _) => await ShowHostDialogAsync(host);
            btns.Children.Add(editBtn);

            if (_hostStore.Hosts.Count > 1)
            {
                var delBtn = new Button
                {
                    Content = new FontIcon { Glyph = "\uE711", FontSize = 11 },
                    Padding = new Thickness(6, 4, 6, 4),
                    Background = new SolidColorBrush(Colors.Transparent),
                    BorderThickness = new Thickness(0),
                };
                delBtn.Click += async (_, _) =>
                {
                    _hostStore.Delete(host.Id);
                    BuildSidebar();
                    await ConnectSelectedHostAsync();
                };
                btns.Children.Add(delBtn);
            }
            Grid.SetColumn(btns, 1);
            row.Children.Add(btns);

            card.Child = row;
            card.Tapped += async (_, _) =>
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
        foreach (var (id, label, glyph) in Categories)
        {
            bool active = _selectedCategory == id;
            var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
            content.Children.Add(new FontIcon
            {
                Glyph = glyph,
                FontSize = 13.5,
                Foreground = active ? GetThemeBrush("BrandAccentBrush") : GetThemeBrush("InkSecondaryBrush"),
            });
            content.Children.Add(new TextBlock
            {
                Text = label,
                FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
                FontSize = 13,
                FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
                Foreground = active ? GetThemeBrush("BrandAccentBrush") : GetThemeBrush("InkPrimaryBrush"),
            });

            var btn = new Button
            {
                Content = content,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(10, 7, 10, 7),
                CornerRadius = new CornerRadius(8),
                BorderThickness = new Thickness(0),
                Background = active ? GetThemeBrush("SelectionGlassBrush") : new SolidColorBrush(Colors.Transparent),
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
        bool isDark = RootGrid.ActualTheme == ElementTheme.Dark;
        ThemeToggleIcon.Glyph = isDark ? "\uE706" : "\uE708";

        if (_session.IsConnected)
        {
            StatusDot.Fill = GetThemeBrush("LiveBrush");
            StatusLabel.Text = string.IsNullOrEmpty(_session.HostName) ? "已连接" : _session.HostName;
            RttLabel.Text = _session.Telemetry.RttMs > 0 ? $"{_session.Telemetry.RttMs:F1} ms" : "";
            EncoderLabel.Text = string.IsNullOrEmpty(_session.EncoderName)
                ? "QUIC v1 · D3D11 Zero-Copy"
                : $"{_session.EncoderName} · QUIC v1";
            if (!string.IsNullOrEmpty(_session.PeerFingerprint))
            {
                string fp = _session.PeerFingerprint;
                FingerprintButton.Content = $"SHA256 {fp[..Math.Min(17, fp.Length)]}…";
            }
        }
        else
        {
            StatusDot.Fill = GetThemeBrush("InkMutedBrush");
            if (StatusLabel.Text != "连接失败")
            {
                StatusLabel.Text = "未连接";
            }
            RttLabel.Text = "";
        }

        var running = _session.RunningSessionOnHost;
        if (running is not null)
        {
            ActiveSessionBanner.Visibility = Visibility.Visible;
            ActiveSessionTitle.Text = $"运行中 · {running.WindowTitle}";
            ActiveSessionMeta.Text =
                $"{running.Width}×{running.Height} · {running.Fps} fps · {running.Codec.ToUpperInvariant()} · {running.EncoderName}" +
                (running.AudioEnabled ? " · Opus" : "");
        }
        else
        {
            ActiveSessionBanner.Visibility = Visibility.Collapsed;
        }

        if (_session.IsStreaming && _playerWindow is null)
        {
            OpenPlayerWindow(_pendingFullscreen);
            _pendingFullscreen = false;
        }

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
            EmptySpinner.IsActive = !_session.IsConnected && StatusLabel.Text == "正在连接...";
            EmptyTitle.Text = _session.IsConnected ? "远程主机暂无可投影应用" : "未连接到远程主机";
            EmptySubtitle.Text = _session.IsConnected
                ? "请检查 host-rs 应用目录或点击右上角刷新"
                : $"目标地址: {_hostStore.SelectedHost.Host}:{_hostStore.SelectedHost.Port}";
            return;
        }

        EmptyStateCard.Visibility = Visibility.Collapsed;
        var desktops = filtered.Where(IsDesktopApp).ToList();
        var nonDesktops = filtered.Where(a => !IsDesktopApp(a)).ToList();

        // Render Cloud Desktop Hero Grid (2 columns)
        DesktopGrid.Children.Clear();
        DesktopGrid.ColumnDefinitions.Clear();
        DesktopGrid.RowDefinitions.Clear();
        if (desktops.Count > 0)
        {
            DesktopSection.Visibility = Visibility.Visible;
            int cols = desktops.Count == 1 ? 1 : 2;
            for (int c = 0; c < cols; c++)
            {
                DesktopGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            }
            int rows = (desktops.Count + cols - 1) / cols;
            for (int r = 0; r < rows; r++)
            {
                DesktopGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            }
            for (int i = 0; i < desktops.Count; i++)
            {
                var card = BuildDesktopCard(desktops[i], running?.AppId == desktops[i].Id);
                Grid.SetRow(card, i / cols);
                Grid.SetColumn(card, i % cols);
                DesktopGrid.Children.Add(card);
            }
        }
        else
        {
            DesktopSection.Visibility = Visibility.Collapsed;
        }

        // Render Cloud Apps & Games Rows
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
            Background = GetThemeBrush("CardGlassBrush"),
            BorderBrush = isRunning ? GetThemeBrush("LiveBrush") : GetThemeBrush("CardStrokeBrush"),
            BorderThickness = new Thickness(1),
        };

        var root = new StackPanel { Spacing = 12 };
        var header = new Grid { ColumnSpacing = 12 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var iconWell = new Border
        {
            Width = 38,
            Height = 38,
            CornerRadius = new CornerRadius(9),
            Background = GetThemeBrush("IconWellBrush"),
            Child = new FontIcon { Glyph = "\uE7F4", FontSize = 17, Foreground = GetThemeBrush("BrandAccentBrush") },
        };
        Grid.SetColumn(iconWell, 0);
        header.Children.Add(iconWell);

        var titleStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2 };
        titleStack.Children.Add(new TextBlock
        {
            Text = app.Name,
            FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
            FontSize = 14.5,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = GetThemeBrush("InkPrimaryBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        titleStack.Children.Add(new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(app.Description) ? "低延迟 D3D11 零拷贝云桌面投影" : app.Description,
            FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
            FontSize = 12,
            Foreground = GetThemeBrush("InkSecondaryBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(titleStack, 1);
        header.Children.Add(titleStack);

        var resChip = new Border
        {
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8, 3, 8, 3),
            VerticalAlignment = VerticalAlignment.Top,
            Background = GetThemeBrush("ChipGlassBrush"),
            Child = new TextBlock
            {
                Text = $"{app.DefaultWidth}×{app.DefaultHeight}",
                FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
                FontSize = 11,
                Foreground = GetThemeBrush("InkSecondaryBrush"),
            },
        };
        Grid.SetColumn(resChip, 2);
        header.Children.Add(resChip);
        root.Children.Add(header);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Spacing = 8 };
        var winBtn = new Button { Content = isRunning ? "进入窗口" : "窗口打开" };
        winBtn.Click += async (_, _) => await LaunchSelectedAsync(app, fullscreen: false);

        var fsBtn = new Button
        {
            Content = "全屏连接",
            Style = (Style)Application.Current.Resources["AccentButtonStyle"],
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
            BorderBrush = GetThemeBrush("DividerSubtleBrush"),
            BorderThickness = showDivider ? new Thickness(0, 0, 0, 1) : new Thickness(0),
        };

        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var iconWell = new Border
        {
            Width = 36,
            Height = 36,
            CornerRadius = new CornerRadius(9),
            Background = GetThemeBrush("IconWellBrush"),
            Child = new FontIcon
            {
                Glyph = CategoryGlyph(app.Category),
                FontSize = 15.5,
                Foreground = GetThemeBrush("BrandAccentBrush"),
            },
        };
        Grid.SetColumn(iconWell, 0);
        grid.Children.Add(iconWell);

        var textStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2 };
        var titleLine = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        titleLine.Children.Add(new TextBlock
        {
            Text = app.Name,
            FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
            FontSize = 14,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = GetThemeBrush("InkPrimaryBrush"),
        });
        if (isRunning)
        {
            titleLine.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(5),
                Padding = new Thickness(6, 1, 6, 1),
                Background = GetThemeBrush("LiveSoftBrush"),
                Child = new TextBlock
                {
                    Text = "运行中",
                    FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
                    FontSize = 10.5,
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                    Foreground = GetThemeBrush("LiveBrush"),
                },
            });
        }
        textStack.Children.Add(titleLine);

        if (!string.IsNullOrWhiteSpace(app.Description))
        {
            textStack.Children.Add(new TextBlock
            {
                Text = app.Description,
                FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
                FontSize = 12,
                Foreground = GetThemeBrush("InkSecondaryBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
        }
        Grid.SetColumn(textStack, 1);
        grid.Children.Add(textStack);

        var resText = new TextBlock
        {
            Text = $"{app.DefaultWidth}×{app.DefaultHeight}",
            FontFamily = (FontFamily)Application.Current.Resources["UiFont"],
            FontSize = 12,
            Foreground = GetThemeBrush("InkMutedBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(8, 0, 8, 0),
        };
        Grid.SetColumn(resText, 2);
        grid.Children.Add(resText);

        var launchBtn = new Button
        {
            Content = isRunning ? "进入窗口" : "启动",
            MinWidth = 76,
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (isRunning)
        {
            launchBtn.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        }
        launchBtn.Click += async (_, _) => await LaunchSelectedAsync(app, fullscreen: false);
        Grid.SetColumn(launchBtn, 3);
        grid.Children.Add(launchBtn);

        row.Child = grid;
        return row;
    }

    private async Task ShowHostDialogAsync(HostProfile? existing)
    {
        var nameBox = new TextBox { Header = "名称", Text = existing?.Name ?? "Linux Host" };
        var hostBox = new TextBox
        {
            Header = "主机地址 / IP",
            Text = existing?.Host ?? "192.168.5.11",
            FontFamily = (FontFamily)Application.Current.Resources["MonoFont"],
        };
        var portBox = new TextBox
        {
            Header = "端口",
            Text = (existing?.Port ?? 48910).ToString(),
            FontFamily = (FontFamily)Application.Current.Resources["MonoFont"],
        };
        var fpBox = new TextBox
        {
            Header = "TLS SHA-256 指纹（可选，留空启用 TOFU）",
            Text = existing?.Fingerprint ?? "",
            FontFamily = (FontFamily)Application.Current.Resources["MonoFont"],
        };

        var panel = new StackPanel { Spacing = 12, MinWidth = 360 };
        panel.Children.Add(nameBox);
        panel.Children.Add(hostBox);
        panel.Children.Add(portBox);
        panel.Children.Add(fpBox);

        var dlg = new ContentDialog
        {
            Title = existing is null ? "添加远程主机" : "编辑远程主机",
            Content = panel,
            PrimaryButtonText = "保存并连接",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = RootGrid.XamlRoot,
        };

        if (await dlg.ShowAsync() == ContentDialogResult.Primary)
        {
            string host = hostBox.Text.Trim();
            if (string.IsNullOrWhiteSpace(host) || !ushort.TryParse(portBox.Text.Trim(), out ushort port) || port == 0)
            {
                return;
            }
            var profile = new HostProfile
            {
                Id = existing?.Id ?? Guid.NewGuid().ToString("N"),
                Name = string.IsNullOrWhiteSpace(nameBox.Text) ? host : nameBox.Text.Trim(),
                Host = host,
                Port = port,
                Fingerprint = fpBox.Text.Trim(),
            };
            _hostStore.Upsert(profile);
            BuildSidebar();
            await ConnectSelectedHostAsync();
        }
    }

    private async Task LaunchSelectedAsync(AppEntry app, bool fullscreen)
    {
        if (!_session.IsConnected)
        {
            return;
        }
        ErrorInfoBar.IsOpen = false;
        _pendingFullscreen = fullscreen;

        string codec = (CodecCombo.SelectedItem as ComboBoxItem)?.Tag?.ToString() ?? "hevc";
        uint fps = uint.TryParse((FpsCombo.SelectedItem as ComboBoxItem)?.Tag?.ToString(), out var f) ? f : 60;
        bool audio = AudioCheck.IsChecked == true;
        var (w, h) = ResolveTargetResolution(app);
        float scale = Win32Interop.GetDpiScale(Win32Interop.GetHwnd(this));

        OpenPlayerWindow(fullscreen, app.Name);
        try
        {
            await _session.LaunchAppAsync(app, w, h, fps, codec, audio, scale);
        }
        catch (Exception ex)
        {
            ErrorInfoBar.Message = $"启动失败: {ex.Message}";
            ErrorInfoBar.IsOpen = true;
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
        _playerWindow.Activate();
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

    private Brush GetThemeBrush(string key) =>
        RootGrid.Resources.TryGetValue(key, out object v) && v is Brush b
            ? b
            : (Application.Current.Resources.TryGetValue(key, out object av) && av is Brush ab
                ? ab
                : new SolidColorBrush(Colors.Gray));

    private static bool IsDesktopApp(AppEntry app) =>
        app.Category.Contains("desktop", StringComparison.OrdinalIgnoreCase)
        || app.Id.Contains("desktop", StringComparison.OrdinalIgnoreCase)
        || app.Id.Equals("kde", StringComparison.OrdinalIgnoreCase);

    private static bool IsDiagnosticApp(AppEntry app) =>
        app.Category.Contains("diagnostic", StringComparison.OrdinalIgnoreCase)
        || app.Category.Contains("test", StringComparison.OrdinalIgnoreCase)
        || app.Id.Equals("test", StringComparison.OrdinalIgnoreCase);

    private static string CategoryGlyph(string category)
    {
        if (category.Contains("game", StringComparison.OrdinalIgnoreCase)) return "\uE7FC";
        if (category.Contains("launcher", StringComparison.OrdinalIgnoreCase)) return "\uE71D";
        if (category.Contains("diagnostic", StringComparison.OrdinalIgnoreCase)) return "\uE9D9";
        if (category.Contains("browser", StringComparison.OrdinalIgnoreCase)) return "\uE774";
        return "\uE737";
    }

    private async void OnAddHostClick(object sender, RoutedEventArgs e) => await ShowHostDialogAsync(null);

    private async void OnRefreshClick(object sender, RoutedEventArgs e)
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

    private void OnToggleThemeClick(object sender, RoutedEventArgs e)
    {
        RootGrid.RequestedTheme = RootGrid.ActualTheme == ElementTheme.Dark
            ? ElementTheme.Light
            : ElementTheme.Dark;
        BuildSidebar();
        RefreshUi();
    }

    private void OnCopyFingerprintClick(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrEmpty(_session.PeerFingerprint))
        {
            var pkg = new DataPackage();
            pkg.SetText(_session.PeerFingerprint);
            Clipboard.SetContent(pkg);
            FingerprintButton.Content = "已复制 SHA-256 指纹";
        }
    }

    private async void OnAttachRunningClick(object sender, RoutedEventArgs e)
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

    private async void OnStopRunningClick(object sender, RoutedEventArgs e)
    {
        await _session.StopRemoteSessionAsync();
    }
}
