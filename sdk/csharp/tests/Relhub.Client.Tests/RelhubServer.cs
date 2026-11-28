using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace Relhub.Client.Tests;

/// <summary>
/// A real relhub server for the interop tests: the binary on a random loopback port with a throwaway data
/// directory. The binary comes from RELHUB_BIN, or is built from this repository with `zig build`.
/// </summary>
public sealed class RelhubServer : IAsyncLifetime
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "relhub-cs-server-" + Guid.NewGuid().ToString("N"));
    private readonly List<string> _log = new();
    private Process? _process;

    /// <summary>The base URL clients use; the server is started with -prefix /release, like the deployment.</summary>
    public string BaseUrl { get; private set; } = "";

    public string AdminToken { get; private set; } = "";

    /// <summary>The server's active public key, base64 (what `relhub keys` prints).</summary>
    public string PublicKey { get; private set; } = "";

    public string Dir(string name)
    {
        var path = Path.Combine(_root, name);
        Directory.CreateDirectory(path);
        return path;
    }

    public async Task InitializeAsync()
    {
        Directory.CreateDirectory(_root);
        var binary = Environment.GetEnvironmentVariable("RELHUB_BIN");
        if (string.IsNullOrEmpty(binary))
        {
            binary = await BuildAsync();
        }

        var start = new ProcessStartInfo(binary)
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
        };
        foreach (var arg in new[] { "serve", "-addr", "127.0.0.1:0", "-data", Path.Combine(_root, "data"), "-prefix", "/release" })
        {
            start.ArgumentList.Add(arg);
        }
        _process = Process.Start(start) ?? throw new InvalidOperationException("could not start " + binary);

        var port = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        void OnLine(object _, DataReceivedEventArgs e)
        {
            if (e.Data is null)
            {
                return;
            }
            lock (_log)
            {
                _log.Add(e.Data);
            }
            var m = Regex.Match(e.Data, @"msg=listening addr=127\.0\.0\.1:(\d+)");
            if (m.Success)
            {
                port.TrySetResult(int.Parse(m.Groups[1].Value));
            }
        }
        _process.OutputDataReceived += OnLine;
        _process.ErrorDataReceived += OnLine;
        _process.BeginOutputReadLine();
        _process.BeginErrorReadLine();

        var finished = await Task.WhenAny(port.Task, Task.Delay(TimeSpan.FromSeconds(20)));
        if (finished != port.Task)
        {
            throw new InvalidOperationException("relhub did not report its port:\n" + string.Join("\n", Log()));
        }
        BaseUrl = $"http://127.0.0.1:{await port.Task}/release";
        AdminToken = (await File.ReadAllTextAsync(Path.Combine(_root, "data", "admin.token"))).Trim();
        using var anonymous = new RelhubClient(BaseUrl);
        PublicKey = (await anonymous.GetInfoAsync()).Keys.Find(k => k.Active)!.PublicKey;
    }

    public Task DisposeAsync()
    {
        try
        {
            if (_process is { HasExited: false })
            {
                _process.Kill(entireProcessTree: true);
                _process.WaitForExit(10_000);
            }
            _process?.Dispose();
        }
        finally
        {
            try
            {
                Directory.Delete(_root, recursive: true);
            }
            catch (IOException)
            {
            }
        }
        return Task.CompletedTask;
    }

    public string[] Log()
    {
        lock (_log)
        {
            return _log.ToArray();
        }
    }

    private async Task<string> BuildAsync()
    {
        var repo = new DirectoryInfo(AppContext.BaseDirectory);
        while (repo is not null && !File.Exists(Path.Combine(repo.FullName, "build.zig.zon")))
        {
            repo = repo.Parent;
        }
        if (repo is null)
        {
            throw new InvalidOperationException("set RELHUB_BIN to the relhub binary (the repository with build.zig.zon was not found above " + AppContext.BaseDirectory + ")");
        }
        var build = new ProcessStartInfo("zig", "build -Doptimize=ReleaseSafe")
        {
            WorkingDirectory = repo.FullName,
            RedirectStandardError = true,
            UseShellExecute = false,
        };
        using var zig = Process.Start(build) ?? throw new InvalidOperationException("zig is not available; set RELHUB_BIN to the relhub binary");
        var errors = await zig.StandardError.ReadToEndAsync();
        await zig.WaitForExitAsync();
        if (zig.ExitCode != 0)
        {
            throw new InvalidOperationException("zig build failed:" + Environment.NewLine + errors);
        }
        var output = Path.Combine(repo.FullName, "zig-out", "bin", OperatingSystem.IsWindows() ? "relhub.exe" : "relhub");
        return output;
    }
}
