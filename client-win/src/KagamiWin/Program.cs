// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Globalization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using WinRT;

namespace KagamiWin;

public static class Program
{
    [STAThread]
    public static int Main(string[] args)
    {
        // Headless CLI E2E smoke mode runs the real Direct3D 11 Zero-Copy + HLSL ST-444 GPU pipeline
        // without starting WinUI XAML (works cleanly over SSH and headless CI).
        if (args.Any(a => a.Equals("--smoke", StringComparison.OrdinalIgnoreCase)))
        {
            string host = GetArg(args, "--host", "192.168.5.11");
            ushort port = ushort.TryParse(GetArg(args, "--port", "48910"), out var p) ? p : (ushort)48910;
            string appId = GetArg(args, "--app", "test");
            string codec = GetArg(args, "--codec", "hevc");
            double seconds = double.TryParse(
                GetArg(args, "--seconds", "3.5"),
                NumberStyles.Float,
                CultureInfo.InvariantCulture,
                out var s) ? s : 3.5;

            int rc = 1;
            try
            {
                rc = SmokeRunner.RunAsync(host, port, appId, codec, seconds).GetAwaiter().GetResult();
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[kagami-win smoke] EXCEPTION: {ex}");
                rc = 99;
            }
            Console.Out.Flush();
            Console.Error.Flush();
            return rc;
        }

        // Standard Windows 11 WinUI 3 Fluent 2 desktop startup
        ComWrappersSupport.InitializeComWrappers();
        Application.Start(p =>
        {
            var context = new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread());
            SynchronizationContext.SetSynchronizationContext(context);
            new App();
        });
        return 0;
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
