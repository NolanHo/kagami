// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Windows;

namespace KagamiWin;

public partial class HostEditorDialog : Window
{
    public HostProfile Result { get; }

    public HostEditorDialog(HostProfile? existing = null)
    {
        InitializeComponent();
        SourceInitialized += (_, _) => Win32Interop.ApplyWindows11Chrome(this, ThemeManager.IsDark);

        if (existing is not null)
        {
            DialogHeading.Text = "编辑主机";
            Result = new HostProfile
            {
                Id = existing.Id,
                Name = existing.Name,
                Host = existing.Host,
                Port = existing.Port,
                Fingerprint = existing.Fingerprint,
            };
        }
        else
        {
            Result = new HostProfile();
        }

        NameBox.Text = Result.Name;
        HostBox.Text = Result.Host;
        PortBox.Text = Result.Port.ToString();
        FingerprintBox.Text = Result.Fingerprint;
    }

    private void OnSave(object sender, RoutedEventArgs e)
    {
        string host = HostBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(host))
        {
            MessageBox.Show(this, "请输入主机地址或 IP。", "Kagami", MessageBoxButton.OK, MessageBoxImage.Warning);
            return;
        }
        if (!ushort.TryParse(PortBox.Text.Trim(), out ushort port) || port == 0)
        {
            MessageBox.Show(this, "端口号必须为 1–65535。", "Kagami", MessageBoxButton.OK, MessageBoxImage.Warning);
            return;
        }

        Result.Name = string.IsNullOrWhiteSpace(NameBox.Text) ? host : NameBox.Text.Trim();
        Result.Host = host;
        Result.Port = port;
        Result.Fingerprint = FingerprintBox.Text.Trim();
        DialogResult = true;
    }

    private void OnCancel(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
    }
}
