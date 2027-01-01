// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using KagamiCore;
using Microsoft.UI.Xaml;

namespace KagamiWin;

public partial class App : Application
{
    public Window? MainWindow { get; private set; }

    public App()
    {
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        FfmpegBootstrap.EnsureInitialized();
        MainWindow = new MainWindow();
        MainWindow.Activate();
    }
}
