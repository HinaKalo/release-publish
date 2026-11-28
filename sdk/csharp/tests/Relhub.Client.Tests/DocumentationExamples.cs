using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub.Client.Tests;

/// <summary>
/// The code of docs/CSHARP.md, compiled with the library so it cannot drift away from the API. Nothing here runs:
/// the methods talk to the deployed server.
/// </summary>
internal static class DocumentationExamples
{
    // The public key of the release server, as printed by `relhub keys`. Compile it into the app.
    private const string PinnedKey = "k4thZR+OVYSGAT/9j5F39csgGqTL0t3X6GYdNCmuRI8=";

    private const string BaseUrl = "https://release.moonl.cloud";

    public static async Task QuickStart()
    {
        using var client = new RelhubClient(BaseUrl, new RelhubClientOptions().TrustKey(PinnedKey));

        const long installed = 10601; // the versionCode of the running build
        var update = await client.CheckAsync(new Target("nightdesk", "win-x64"), installed);
        if (!update.UpdateAvailable)
        {
            Console.WriteLine("already current");
            return;
        }
        Console.WriteLine($"new version {update.Manifest!.VersionName}, mandatory: {update.Mandatory}");

        // Resumes, verifies size and SHA-256, then moves the file into place.
        await client.DownloadAsync(update.Manifest, "update.zip");
    }

    public static async Task CheckWithErrorHandling(RelhubClient client, long installed)
    {
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        try
        {
            var update = await client.CheckAsync(new Target("nightdesk", "android"), installed, cts.Token);
            if (!update.UpdateAvailable)
            {
                return; // current
            }
            if (update.Mandatory)
            {
                Console.WriteLine($"version {update.Manifest!.VersionName} is required"); // block the UI until updated
            }
            else
            {
                Console.WriteLine($"version {update.Manifest!.VersionName} is available:\n{update.Manifest.Notes}");
            }
        }
        catch (RelhubException e) when (e.Code == ErrorCodes.NotFound)
        {
            // nothing published for this app/platform/channel yet
        }
        catch (Exception e) when (e is RelhubException or System.Net.Http.HttpRequestException or OperationCanceledException)
        {
            Console.WriteLine($"update check failed: {e.Message}"); // offline, server down, bad signature, ...: try again later
        }
    }

    public static async Task DownloadWithProgress(RelhubClient client, Manifest manifest)
    {
        try
        {
            await client.DownloadAsync(manifest, Path.Combine(Path.GetTempPath(), manifest.File), new DownloadOptions
            {
                Progress = (done, total) => Console.Write($"\r{done * 100 / total,3}%"),
            });
        }
        catch (ChecksumException)
        {
            Console.WriteLine("the package does not match its signed manifest; it was discarded");
        }
        catch (Exception e) when (e is System.Net.Http.HttpRequestException or IOException)
        {
            Console.WriteLine("network problem; the partial file is kept, calling again resumes it");
        }
    }

    public static async Task WatchForReleases(RelhubClient client, long installed, CancellationToken ct)
    {
        // Yields the moment a newer release is published; break (or cancel) to leave.
        await foreach (var update in client.WatchLoopAsync(new Target("nightdesk", "win-x64", "beta"), installed, ct))
        {
            Console.WriteLine($"{update.Manifest!.VersionName} was just published (mandatory: {update.Mandatory})");
        }
    }

    public static async Task PublishFromCi()
    {
        using var client = new RelhubClient(BaseUrl, new RelhubClientOptions { Token = Environment.GetEnvironmentVariable("RELHUB_TOKEN") }.TrustKey(PinnedKey));
        try
        {
            var result = await client.PublishAsync(new PublishRequest
            {
                App = "nightdesk",
                Platform = "win-x64",
                VersionCode = Identifiers.VersionCodeFromName("1.7.0"), // 10700
                VersionName = "1.7.0",
                Notes = "mouse fix",
                Path = "dist/nightdesk.zip",
                Progress = sent => Console.Write($"\r{sent} bytes sent"),
            });
            Console.WriteLine($"published {result.Release.File}, signed by {result.Manifest!.KeyId}");
        }
        catch (RelhubException e) when (e.Code == ErrorCodes.Conflict)
        {
            Console.WriteLine($"the versionCode is not higher than the published one: {e.ServerMessage}");
        }
        catch (RelhubException e) when (e.Code is ErrorCodes.Unauthorized or ErrorCodes.Forbidden)
        {
            Console.WriteLine($"this token may not publish to nightdesk: {e.ServerMessage}");
        }
    }

    public static async Task BetaThenStable(RelhubClient admin)
    {
        // Upload a test build to beta only; stable keeps offering the old one.
        await admin.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 10700, VersionName = "1.7.0-rc1", Channel = "beta", Path = "nightdesk.zip",
        });

        // Once it has proven itself, point stable at it. This moves a pointer; no file is copied.
        var manifest = await admin.PromoteAsync(new PromoteParams { App = "nightdesk", Platform = "win-x64", Channel = "stable", VersionCode = 10700 });
        Console.WriteLine(manifest.VersionName);

        // Roll back: a lower version is allowed, then withdraw the bad one.
        await admin.PromoteAsync(new PromoteParams { App = "nightdesk", Platform = "win-x64", Channel = "stable", VersionCode = 10601 });
        await admin.YankAsync(new YankParams { App = "nightdesk", Platform = "win-x64", VersionCode = 10700, Reason = "crashes on start" });
    }

    public static async Task JsonRpc(RelhubClient client)
    {
        var check = await client.CallAsync<CheckResult>("update.check", new CheckParams { App = "nightdesk", Platform = "android", VersionCode = 8 });
        var methods = await client.CallAsync<List<MethodInfo>>("rpc.discover");
        Console.WriteLine($"{check?.Manifest?.VersionName}, {methods?.Count} methods");
    }

    /// <summary>
    /// A background updater that does not depend on a UI framework: it watches the server and raises
    /// <see cref="UpdateFound"/> (on a thread-pool thread) for every newer release. Marshal to the UI thread in the handler.
    /// </summary>
    public sealed class BackgroundUpdater : IAsyncDisposable
    {
        private readonly RelhubClient _client;
        private readonly Target _target;
        private readonly long _installed;
        private readonly CancellationTokenSource _stop = new();
        private Task _loop = Task.CompletedTask;

        public BackgroundUpdater(string baseUrl, string publicKey, Target target, long installedVersionCode, string userAgent)
        {
            _client = new RelhubClient(baseUrl, new RelhubClientOptions { UserAgent = userAgent }.TrustKey(publicKey));
            _target = target;
            _installed = installedVersionCode;
        }

        public event Action<CheckResult>? UpdateFound;

        /// <summary>Raised when the loop ends because of a protocol error (unknown app, failed verification).</summary>
        public event Action<RelhubException>? Failed;

        public void Start() => _loop = Task.Run(RunAsync);

        private async Task RunAsync()
        {
            try
            {
                await foreach (var update in _client.WatchLoopAsync(_target, _installed, _stop.Token))
                {
                    UpdateFound?.Invoke(update);
                }
            }
            catch (OperationCanceledException)
            {
                // stopped
            }
            catch (RelhubException e)
            {
                Failed?.Invoke(e);
            }
        }

        public Task DownloadAsync(CheckResult update, string destination, Action<long, long>? progress = null, CancellationToken ct = default)
            => _client.DownloadAsync(update.Manifest!, destination, new DownloadOptions { Progress = progress }, ct);

        public async ValueTask DisposeAsync()
        {
            _stop.Cancel();
            await _loop.ConfigureAwait(false);
            _stop.Dispose();
            _client.Dispose();
        }
    }

    /// <summary>
    /// Swapping a running Windows program for the new one: a running exe cannot be deleted or overwritten but can be
    /// renamed. This is the common technique; it has not been run on Windows as part of this repository.
    /// </summary>
    public static void ReplaceRunningExecutable(string runningExe, string newExe)
    {
        var old = runningExe + ".old";
        if (File.Exists(old))
        {
            File.Delete(old); // left over from the previous update
        }
        File.Move(runningExe, old);
        File.Move(newExe, runningExe);
        System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(runningExe) { UseShellExecute = true });
        Environment.Exit(0);
    }
}
