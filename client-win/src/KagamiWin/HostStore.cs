// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.IO;
using System.Text.Json;

namespace KagamiWin;

public sealed class HostProfile
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N");
    public string Name { get; set; } = "Linux Host";
    public string Host { get; set; } = "192.168.5.11";
    public ushort Port { get; set; } = 48910;
    public string Fingerprint { get; set; } = "";
}

public sealed class HostStore
{
    private readonly string _path;
    public List<HostProfile> Hosts { get; private set; } = [];
    public string SelectedHostId { get; set; } = "";

    public HostStore()
    {
        string dir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            "Kagami");
        Directory.CreateDirectory(dir);
        _path = Path.Combine(dir, "hosts.json");
        Load();
    }

    public HostProfile SelectedHost =>
        Hosts.FirstOrDefault(h => h.Id == SelectedHostId) ?? Hosts[0];

    public void Upsert(HostProfile profile)
    {
        int idx = Hosts.FindIndex(h => h.Id == profile.Id);
        if (idx >= 0)
        {
            Hosts[idx] = profile;
        }
        else
        {
            Hosts.Add(profile);
        }
        SelectedHostId = profile.Id;
        Save();
    }

    public void Delete(string id)
    {
        if (Hosts.Count <= 1)
        {
            return;
        }
        Hosts.RemoveAll(h => h.Id == id);
        if (!Hosts.Any(h => h.Id == SelectedHostId))
        {
            SelectedHostId = Hosts[0].Id;
        }
        Save();
    }

    private void Load()
    {
        try
        {
            if (File.Exists(_path))
            {
                var loaded = JsonSerializer.Deserialize<List<HostProfile>>(File.ReadAllText(_path));
                if (loaded is { Count: > 0 })
                {
                    Hosts = loaded;
                    SelectedHostId = Hosts[0].Id;
                    return;
                }
            }
        }
        catch { }

        Hosts = [new HostProfile { Name = "nolan-arch", Host = "192.168.5.11", Port = 48910 }];
        SelectedHostId = Hosts[0].Id;
        Save();
    }

    private void Save()
    {
        try
        {
            File.WriteAllText(_path, JsonSerializer.Serialize(Hosts, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch { }
    }
}
