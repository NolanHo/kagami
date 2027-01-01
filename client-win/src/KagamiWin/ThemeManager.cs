// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Windows;
using System.Windows.Media;

namespace KagamiWin;

/// <summary>
/// Adaptive "Clear Glass &amp; Cool Indigo (澄澈水镜)" Windows 11 theme tracking system Light/Dark mode.
/// Identical design tokens to `client-apple/Sources/KagamiMac/Theme.swift`.
/// </summary>
public static class ThemeManager
{
    public static bool IsDark { get; private set; }

    public static void ApplySystemTheme(ResourceDictionary resources)
    {
        ApplyTheme(resources, Win32Interop.IsSystemDarkTheme());
    }

    public static void ApplyTheme(ResourceDictionary resources, bool dark)
    {
        IsDark = dark;

        Color c(byte r, byte g, byte b, byte a = 255) => Color.FromArgb(a, r, g, b);
        SolidColorBrush b(byte r, byte g, byte bVal, byte a = 255) => new(c(r, g, bVal, a));

        if (dark)
        {
            resources["CanvasBrush"] = b(12, 19, 30);
            resources["SidebarBrush"] = b(15, 25, 40);
            resources["SurfaceBrush"] = b(19, 30, 46);
            resources["SurfaceHoverBrush"] = b(25, 39, 59);
            resources["ChipBrush"] = b(27, 42, 64);
            resources["IconWellBrush"] = b(22, 36, 56);
            resources["SelectionBrush"] = b(56, 189, 248, 42);
            resources["HairlineBrush"] = b(186, 230, 253, 34);
            resources["HairlineSubtleBrush"] = b(186, 230, 253, 18);

            resources["InkPrimaryBrush"] = b(239, 246, 252);
            resources["InkSecondaryBrush"] = b(154, 176, 201);
            resources["InkMutedBrush"] = b(99, 122, 150);

            resources["AccentBrush"] = b(56, 189, 248);
            resources["PrimaryActionBgBrush"] = b(2, 132, 199);
            resources["PrimaryActionTextBrush"] = b(255, 255, 255);
            resources["LiveBrush"] = b(45, 212, 191);
            resources["LiveSoftBrush"] = b(45, 212, 191, 34);
            resources["WarnBrush"] = b(251, 191, 36);
            resources["DangerBrush"] = b(251, 113, 133);
            resources["DangerSoftBrush"] = b(251, 113, 133, 28);
        }
        else
        {
            resources["CanvasBrush"] = b(244, 248, 251);
            resources["SidebarBrush"] = b(234, 241, 248);
            resources["SurfaceBrush"] = b(255, 255, 255);
            resources["SurfaceHoverBrush"] = b(247, 251, 254);
            resources["ChipBrush"] = b(234, 241, 247);
            resources["IconWellBrush"] = b(235, 243, 250);
            resources["SelectionBrush"] = b(2, 132, 199, 26);
            resources["HairlineBrush"] = b(214, 226, 238);
            resources["HairlineSubtleBrush"] = b(229, 238, 246);

            resources["InkPrimaryBrush"] = b(14, 26, 43);
            resources["InkSecondaryBrush"] = b(74, 94, 120);
            resources["InkMutedBrush"] = b(122, 143, 168);

            resources["AccentBrush"] = b(2, 132, 199);
            resources["PrimaryActionBgBrush"] = b(14, 28, 48);
            resources["PrimaryActionTextBrush"] = b(255, 255, 255);
            resources["LiveBrush"] = b(13, 148, 136);
            resources["LiveSoftBrush"] = b(13, 148, 136, 28);
            resources["WarnBrush"] = b(217, 119, 6);
            resources["DangerBrush"] = b(225, 29, 72);
            resources["DangerSoftBrush"] = b(225, 29, 72, 22);
        }
    }
}
