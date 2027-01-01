// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Globalization;
using System.Windows;
using KagamiCore;
using Microsoft.Win32;

namespace KagamiWin;

public partial class App : Application
{
    public bool ManualThemeOverride { get; set; }

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        if (e.Args.Any(a => a.Equals("--smoke", StringComparison.OrdinalIgnoreCase)))
        {
            string host = GetArg(e.Args, "--host", "192.168.5.11");
            ushort port = ushort.TryParse(GetArg(e.Args, "--port", "48910"), out var p) ? p : (ushort)48910;
            string appId = GetArg(e.Args, "--app", "test");
            string codec = GetArg(e.Args, "--codec", "hevc");
            double seconds = double.TryParse(
                GetArg(e.Args, "--seconds", "4.0"),
                NumberStyles.Float,
                CultureInfo.InvariantCulture,
                out var s) ? s : 4.0;

            int rc = 1;
            try
            {
                rc = await SmokeRunner.RunAsync(host, port, appId, codec, seconds);
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[kagami-win smoke] EXCEPTION: {ex}");
                rc = 99;
            }
            Console.Out.Flush();
            Console.Error.Flush();
            Environment.Exit(rc);
            return;
        }

        FfmpegBootstrap.EnsureInitialized();
        ThemeManager.ApplySystemTheme(Resources);
        SystemEvents.UserPreferenceChanged += OnSystemPreferenceChanged;

        var main = new MainWindow();
        MainWindow = main;
        main.Show();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        SystemEvents.UserPreferenceChanged -= OnSystemPreferenceChanged;
        base.OnExit(e);
    }

    public void ToggleTheme()
    {
        ManualThemeOverride = true;
        ThemeManager.ApplyTheme(Resources, !ThemeManager.IsDark);
        foreach (Window win in Windows)
        {
            Win32Interop.ApplyWindows11Chrome(win, ThemeManager.IsDark);
        }
    }

    private void OnSystemPreferenceChanged(object? sender, UserPreferenceChangedEventArgs e)
    {
        if (ManualThemeOverride || e.Category != UserPreferenceCategory.General)
        {
            return;
        }
        Dispatcher.Invoke(() =>
        {
            ThemeManager.ApplySystemTheme(Resources);
            foreach (Window win in Windows)
            {
                Win32Interop.ApplyWindows11Chrome(win, ThemeManager.IsDark);
            }
        });
    }

    private static string GetArg(string[] args, string key, string fallback)
    {
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (args[i].Equals(key, StringComparison.OrdinalIgnoreCase))
            {
                return args[i + 1];
            }
        }
        return fallback;
    }
}
