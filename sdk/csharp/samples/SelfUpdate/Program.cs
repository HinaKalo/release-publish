// A complete, runnable reference for the update flow of an app: ask the release server, honour a mandatory
// update, download with resume and verification, and report the verified package. What an app does with the
// package afterwards (start the installer, swap its own files) differs per platform and is left to the caller.
//
//   dotnet run --project samples/SelfUpdate -- --url https://host/release --keys <base64 public key> \
//          --app nightdesk --platform win-x64 --code 10601 --out update.zip [--channel beta] [--watch]
//
// With --watch it waits for the next release instead of answering at once.
// --url and --keys can also come from RELHUB_URL and RELHUB_KEYS.
using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;
using Relhub;

internal static class Program
{
    private static async Task<int> Main(string[] args)
    {
        var options = ParseArguments(args);
        string Option(string name) => options.TryGetValue(name, out var value) ? value : "";
        var url = Option("url") is { Length: > 0 } u ? u : Environment.GetEnvironmentVariable("RELHUB_URL") ?? "";
        var keys = Option("keys") is { Length: > 0 } k ? k : Environment.GetEnvironmentVariable("RELHUB_KEYS") ?? "";
        if (url.Length == 0 || Option("app").Length == 0 || Option("platform").Length == 0 || Option("out").Length == 0)
        {
            Console.Error.WriteLine("usage: SelfUpdate --url URL --keys BASE64[,BASE64] --app APP --platform PLATFORM --code N --out FILE [--channel C] [--watch]");
            return 2;
        }

        var clientOptions = new RelhubClientOptions { UserAgent = "selfupdate-sample/1" };
        if (keys.Length == 0)
        {
            Console.Error.WriteLine("selfupdate: warning: no --keys, so only the checksum is verified, not who signed the manifest");
        }
        foreach (var key in keys.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            clientOptions.TrustKey(key);
        }

        using var cts = new CancellationTokenSource();
        Console.CancelKeyPress += (_, e) =>
        {
            e.Cancel = true;
            cts.Cancel();
        };

        try
        {
            using var client = new RelhubClient(url, clientOptions);
            var target = new Target(Option("app"), Option("platform"), Option("channel"));
            var installed = long.Parse(Option("code").Length == 0 ? "0" : Option("code"));

            var update = options.ContainsKey("watch")
                ? await NextReleaseAsync(client, target, installed, cts.Token)
                : await client.CheckAsync(target, installed, cts.Token);
            if (!update.UpdateAvailable)
            {
                Console.WriteLine($"versionCode {installed} is current");
                return 0;
            }

            var manifest = update.Manifest!;
            Console.WriteLine($"{(update.Mandatory ? "mandatory" : "optional")} update: {manifest.VersionName} (versionCode {manifest.VersionCode}, {manifest.Size} bytes)");
            if (manifest.Notes.Length > 0)
            {
                Console.WriteLine(manifest.Notes);
            }

            var last = -1L;
            try
            {
                await client.DownloadAsync(manifest, Option("out"), new DownloadOptions
                {
                    Progress = (done, total) =>
                    {
                        var percent = done * 100 / total;
                        if (percent != last)
                        {
                            last = percent;
                            Console.Error.Write($"\rdownloading {percent,3}%");
                        }
                    },
                }, cts.Token);
            }
            finally
            {
                Console.Error.WriteLine();
            }
            Console.WriteLine($"verified {Option("out")}: {manifest.Size} bytes, sha256 {manifest.Sha256}");
            return 0;
        }
        catch (ChecksumException e)
        {
            Console.Error.WriteLine("selfupdate: the package does not match its manifest and was discarded: " + e.Message);
            return 1;
        }
        catch (OperationCanceledException)
        {
            Console.Error.WriteLine("selfupdate: cancelled (a partial download is kept; run again to resume)");
            return 1;
        }
        catch (Exception e) when (e is RelhubException or System.Net.Http.HttpRequestException or System.IO.IOException)
        {
            Console.Error.WriteLine("selfupdate: " + e.Message);
            return 1;
        }
    }

    /// <summary>Blocks until a release newer than <paramref name="have"/> is offered.</summary>
    private static async Task<CheckResult> NextReleaseAsync(RelhubClient client, Target target, long have, CancellationToken ct)
    {
        await foreach (var release in client.WatchLoopAsync(target, have, ct))
        {
            return release;
        }
        throw new InvalidOperationException("the watch ended without a release");
    }

    /// <summary>--name value pairs, and bare --flags.</summary>
    private static Dictionary<string, string> ParseArguments(string[] args)
    {
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        for (var i = 0; i < args.Length; i++)
        {
            if (!args[i].StartsWith("--", StringComparison.Ordinal))
            {
                continue;
            }
            var name = args[i][2..];
            result[name] = i + 1 < args.Length && !args[i + 1].StartsWith("--", StringComparison.Ordinal) ? args[++i] : "";
        }
        return result;
    }
}
