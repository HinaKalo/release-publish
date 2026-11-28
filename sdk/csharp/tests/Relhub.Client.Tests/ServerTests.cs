using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub.Client.Tests;

/// <summary>
/// The C# client against the real Go server: every manifest here was signed by Go and is verified by the
/// managed Ed25519, every upload is read by Go's multipart parser, every error body is Go's.
/// </summary>
public class ServerTests : IClassFixture<RelhubServer>
{
    private readonly RelhubServer _server;

    public ServerTests(RelhubServer server) => _server = server;

    private RelhubClient Admin() => new(_server.BaseUrl, new RelhubClientOptions { Token = _server.AdminToken }.TrustKey(_server.PublicKey));

    private RelhubClient Reader() => new(_server.BaseUrl, new RelhubClientOptions().TrustKey(_server.PublicKey));

    private static async Task<string> NewApp(RelhubClient admin)
    {
        var id = "cs" + Guid.NewGuid().ToString("N")[..10];
        await admin.CreateAppAsync(new CreateAppParams { Id = id, Name = "C# interop test" });
        return id;
    }

    /// <summary>A package file with reproducible pseudo-random content.</summary>
    private string Package(string name, int size, int seed)
    {
        var path = Path.Combine(_server.Dir("packages"), name);
        var data = new byte[size];
        new Random(seed).NextBytes(data);
        File.WriteAllBytes(path, data);
        return path;
    }

    private static Task<PublishResult> Publish(RelhubClient client, string app, long code, string path, Action<PublishRequest>? tweak = null)
    {
        var request = new PublishRequest { App = app, Platform = "win-x64", VersionCode = code, VersionName = $"1.0.{code}", Path = path };
        tweak?.Invoke(request);
        return client.PublishAsync(request);
    }

    private static async Task<T> Wait<T>(Func<T?> probe, TimeSpan limit) where T : class
    {
        var deadline = DateTime.UtcNow + limit;
        while (DateTime.UtcNow < deadline)
        {
            if (probe() is { } found)
            {
                return found;
            }
            await Task.Delay(20);
        }
        throw new TimeoutException("the condition did not become true in " + limit);
    }

    // --- the round trip an app makes ---

    [Fact]
    public async Task PublishCheckDownloadRoundTrip()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        var package = Package("round-trip.bin", 700_000, 1);
        var target = new Target(app, "win-x64");

        var published = await Publish(admin, app, 5, package, r => { r.Notes = "first"; r.StoredName = "demo-1.0.5-win-x64.bin"; });
        Assert.Equal(5, published.Release.VersionCode);
        Assert.Equal("stable", published.Manifest!.Channel);
        Assert.Equal("demo-1.0.5-win-x64.bin", published.Manifest.File);
        Assert.Equal(new FileInfo(package).Length, published.Manifest.Size);

        var update = await reader.CheckAsync(target, 0);
        Assert.True(update.UpdateAvailable);
        Assert.False(update.Mandatory);
        Assert.Equal("first", update.Manifest!.Notes);
        Assert.Equal(RelhubKeys.KeyId(RelhubKeys.Parse(_server.PublicKey)), update.Manifest.KeyId);

        using var dir = new TempDir();
        var steps = new List<long>();
        await reader.DownloadAsync(update.Manifest, dir.File("update.bin"), new DownloadOptions { Progress = (done, _) => steps.Add(done) });
        Assert.Equal(await File.ReadAllBytesAsync(package), await File.ReadAllBytesAsync(dir.File("update.bin")));
        Assert.Equal(new FileInfo(package).Length, steps[^1]);

        var current = await reader.CheckAsync(target, 5);
        Assert.False(current.UpdateAvailable);
        Assert.Equal(5, current.Manifest!.VersionCode);
        Assert.Equal(update.Manifest, await reader.GetLatestAsync(target));
    }

    [Fact]
    public async Task ManifestsSignedByGoVerifyAndForgeriesDoNot()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        await Publish(admin, app, 1, Package("sig.bin", 1000, 2));
        var manifest = await reader.GetLatestAsync(new Target(app, "win-x64"));
        var key = RelhubKeys.Parse(_server.PublicKey);

        manifest.Verify([key]);
        Assert.Throws<RelhubException>(() => (manifest with { Size = manifest.Size + 1 }).Verify([key]));
        Assert.Throws<RelhubException>(() => (manifest with { VersionCode = 2 }).Verify([key]));
        Assert.Throws<RelhubException>(() => (manifest with { Channel = "beta" }).Verify([key]));

        // A client that pinned some other key refuses what this server signs.
        var stranger = Convert.FromHexString("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
        using var misconfigured = new RelhubClient(_server.BaseUrl, new RelhubClientOptions { TrustedKeys = { stranger } });
        var e = await Assert.ThrowsAsync<RelhubException>(() => misconfigured.CheckAsync(new Target(app, "win-x64"), 0));
        Assert.Contains("not from a trusted release key", e.Message);
    }

    [Fact]
    public async Task UnicodeNotesAndNamesSurviveTheSignature()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        const string notes = "修复鼠标问题 <b>bold</b> & \"quotes\" \\ backslash\n第二行\ttab \U0001F680";
        await Publish(admin, app, 1, Package("unicode.bin", 500, 3), r => { r.Notes = notes; r.VersionName = "1.0.0-测试"; });

        var update = await reader.CheckAsync(new Target(app, "win-x64"), 0); // verified inside
        Assert.Equal(notes, update.Manifest!.Notes);
        Assert.Equal("1.0.0-测试", update.Manifest.VersionName);
    }

    [Fact]
    public async Task VersionCodesBeyondInt32Work()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        const long big = 5_000_000_000;
        await Publish(admin, app, big, Package("big.bin", 100, 4), r => r.MinVersionCode = 4_000_000_000);

        var update = await reader.CheckAsync(new Target(app, "win-x64"), 3_999_999_999);
        Assert.True(update.UpdateAvailable);
        Assert.True(update.Mandatory);
        Assert.Equal(big, update.Manifest!.VersionCode);
        Assert.False((await reader.CheckAsync(new Target(app, "win-x64"), big)).UpdateAvailable);
    }

    // --- errors as the Go server reports them ---

    [Fact]
    public async Task ReportsUnknownThingsAndBadArguments()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);

        Assert.Equal(ErrorCodes.NotFound, (await Assert.ThrowsAsync<RelhubException>(() => reader.CheckAsync(new Target("ghostapp", "win-x64"), 0))).Code);
        Assert.Equal(ErrorCodes.NotFound, (await Assert.ThrowsAsync<RelhubException>(() => reader.CheckAsync(new Target(app, "win-x64"), 0))).Code); // nothing published yet
        Assert.Equal(ErrorCodes.InvalidArgument, (await Assert.ThrowsAsync<RelhubException>(() => reader.CheckAsync(new Target(app, "Bad Platform"), 0))).Code);
        Assert.Equal(ErrorCodes.InvalidArgument, (await Assert.ThrowsAsync<RelhubException>(() => reader.CheckAsync(new Target(app, "win-x64", "Bad Channel"), 0))).Code);
        Assert.Equal(ErrorCodes.NotFound, (await Assert.ThrowsAsync<RelhubException>(() => reader.GetAppAsync("ghostapp"))).Code);
    }

    [Fact]
    public async Task StaleVersionsAreRefusedBeforeAndDuringTheUpload()
    {
        using var admin = Admin();
        var app = await NewApp(admin);
        await Publish(admin, app, 5, Package("v5.bin", 1000, 5));

        // The cheap pre-check catches it without sending anything.
        var early = await Assert.ThrowsAsync<RelhubException>(() => Publish(admin, app, 5, Package("v5b.bin", 1000, 6)));
        Assert.Equal(ErrorCodes.Conflict, early.Code);
        Assert.Contains("5", early.Message);

        // Without it the Go server refuses while the package is still on the way and drops the connection ("broken pipe"
        // on this side); the client then asks again and reports the real reason instead of the transport error.
        var big = Package("big-stale.bin", 8 << 20, 7);
        var late = await Assert.ThrowsAsync<RelhubException>(() => Publish(admin, app, 3, big, r => r.SkipPreflight = true));
        Assert.Equal(ErrorCodes.Conflict, late.Code);
        Assert.Contains("5", late.Message); // "versionCode 3 is not higher than the published 5"
    }

    [Fact]
    public async Task RefusesWriteCallsWithoutTheRightToken()
    {
        using var admin = Admin();
        var app = await NewApp(admin);
        var other = await NewApp(admin);
        var big = Package("big-auth.bin", 8 << 20, 8);

        using var anonymous = Reader();
        var noToken = await Assert.ThrowsAsync<RelhubException>(() => Publish(anonymous, app, 1, big)); // pre-check
        Assert.Equal(ErrorCodes.Unauthorized, noToken.Code);
        var noTokenLate = await Assert.ThrowsAsync<RelhubException>(() => Publish(anonymous, app, 1, big, r => r.SkipPreflight = true)); // refused by the server mid-transfer
        Assert.Equal(ErrorCodes.Unauthorized, noTokenLate.Code);

        using var bad = new RelhubClient(_server.BaseUrl, new RelhubClientOptions { Token = "rl_not_a_token" }.TrustKey(_server.PublicKey));
        Assert.Equal(ErrorCodes.Unauthorized, (await Assert.ThrowsAsync<RelhubException>(() => bad.CreateAppAsync(new CreateAppParams { Id = "nope-app", Name = "x" }))).Code);

        // A token scoped to one app.
        var scoped = await admin.CreateTokenAsync(new CreateTokenParams { Name = "ci-" + app, Apps = new List<string> { app } });
        Assert.StartsWith("rl_", scoped.Token);
        using var ci = new RelhubClient(_server.BaseUrl, new RelhubClientOptions { Token = scoped.Token }.TrustKey(_server.PublicKey));
        var result = await Publish(ci, app, 1, Package("ci.bin", 1000, 9));
        Assert.Equal(1, result.Release.VersionCode);
        Assert.Equal(ErrorCodes.Forbidden, (await Assert.ThrowsAsync<RelhubException>(() => Publish(ci, other, 1, Package("ci2.bin", 1000, 10)))).Code);
        Assert.Equal(ErrorCodes.Forbidden, (await Assert.ThrowsAsync<RelhubException>(() => ci.CreateAppAsync(new CreateAppParams { Id = "other-app", Name = "x" }))).Code);
        Assert.Equal(ErrorCodes.Forbidden, (await Assert.ThrowsAsync<RelhubException>(() => ci.ListTokensAsync())).Code);

        Assert.Contains(await admin.ListTokensAsync(), t => t.Id == scoped.Info.Id && t.Apps.Contains(app));
        await admin.RevokeTokenAsync(scoped.Info.Id);
        Assert.Equal(ErrorCodes.Unauthorized, (await Assert.ThrowsAsync<RelhubException>(() => Publish(ci, app, 2, Package("ci3.bin", 1000, 11)))).Code);
    }

    // --- waiting for releases ---

    [Fact]
    public async Task WatchWakesUpWhenAReleaseIsPublished()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        var target = new Target(app, "win-x64");
        await Publish(admin, app, 1, Package("w1.bin", 1000, 12));

        Assert.Null(await reader.WatchAsync(target, 1, TimeSpan.FromSeconds(1))); // nothing newer: 204 after the wait

        var watching = reader.WatchAsync(target, 1, TimeSpan.FromSeconds(30));
        await Task.Delay(300);
        Assert.False(watching.IsCompleted);
        var started = DateTime.UtcNow;
        await Publish(admin, app, 2, Package("w2.bin", 1000, 13));
        var result = await watching.WaitAsync(TimeSpan.FromSeconds(10));

        Assert.True(DateTime.UtcNow - started < TimeSpan.FromSeconds(5)); // woken by the publish, not by a timeout
        Assert.Equal(2, result!.Manifest!.VersionCode);
        Assert.True(result.UpdateAvailable);
    }

    [Fact]
    public async Task WatchLoopDeliversEveryReleaseInOrder()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        await Publish(admin, app, 1, Package("l1.bin", 500, 14));
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(60));
        var received = new ConcurrentQueue<long>();

        var loop = Task.Run(async () =>
        {
            await foreach (var result in reader.WatchLoopAsync(new Target(app, "win-x64"), 1, cts.Token))
            {
                received.Enqueue(result.Manifest!.VersionCode);
                if (received.Count == 2)
                {
                    break;
                }
            }
        });

        await Task.Delay(300);
        await Publish(admin, app, 2, Package("l2.bin", 500, 15));
        await Wait(() => received.Count >= 1 ? received : null, TimeSpan.FromSeconds(10));
        await Publish(admin, app, 3, Package("l3.bin", 500, 16));
        await loop.WaitAsync(TimeSpan.FromSeconds(20));

        Assert.Equal(new long[] { 2, 3 }, received.ToArray());
    }

    [Fact]
    public async Task TheDocumentedBackgroundUpdaterSeesAPublishedReleaseAndStopsPromptly()
    {
        using var admin = Admin();
        var app = await NewApp(admin);
        await Publish(admin, app, 1, Package("bu1.bin", 500, 30));
        var found = new TaskCompletionSource<CheckResult>(TaskCreationOptions.RunContinuationsAsynchronously);
        var updater = new DocumentationExamples.BackgroundUpdater(_server.BaseUrl, _server.PublicKey, new Target(app, "win-x64"), 1, "tests/1");
        updater.UpdateFound += update => found.TrySetResult(update);
        updater.Start();

        await Task.Delay(300);
        await Publish(admin, app, 2, Package("bu2.bin", 500, 31));
        var update = await found.Task.WaitAsync(TimeSpan.FromSeconds(10));
        Assert.Equal(2, update.Manifest!.VersionCode);
        using var dir = new TempDir();
        await updater.DownloadAsync(update, dir.File("u.bin"));
        Assert.Equal(await File.ReadAllBytesAsync(Package("bu2.bin", 500, 31)), await File.ReadAllBytesAsync(dir.File("u.bin")));

        // The loop is parked in a 45-second long poll; disposing must not wait for it.
        var started = DateTime.UtcNow;
        await updater.DisposeAsync();
        Assert.True(DateTime.UtcNow - started < TimeSpan.FromSeconds(5));
    }

    // --- channels, minimum versions, withdrawals ---

    [Fact]
    public async Task ChannelsPromotionRollbackAndForcedUpdates()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        var stable = new Target(app, "win-x64");
        var beta = stable with { Channel = "beta" };

        await Publish(admin, app, 1, Package("c1.bin", 500, 17));
        await Publish(admin, app, 2, Package("c2.bin", 500, 18), r => r.Channel = "beta");
        Assert.Equal(1, (await reader.CheckAsync(stable, 0)).Manifest!.VersionCode); // stable did not move
        Assert.Equal(2, (await reader.CheckAsync(beta, 0)).Manifest!.VersionCode);

        var promoted = await admin.PromoteAsync(new PromoteParams { App = app, Platform = "win-x64", Channel = "stable", VersionCode = 2 });
        Assert.Equal("stable", promoted.Channel);
        Assert.Equal(2, (await reader.CheckAsync(stable, 1)).Manifest!.VersionCode);

        // Roll back to the older release.
        await admin.PromoteAsync(new PromoteParams { App = app, Platform = "win-x64", Channel = "stable", VersionCode = 1 });
        var afterRollback = await reader.CheckAsync(stable, 2);
        Assert.Equal(1, afterRollback.Manifest!.VersionCode);
        Assert.False(afterRollback.UpdateAvailable); // a client already on 2 is not "updated" backwards

        // A forced update: older clients are mandatory, current ones are not.
        await admin.PromoteAsync(new PromoteParams { App = app, Platform = "win-x64", Channel = "stable", VersionCode = 2 });
        var minimum = await admin.SetMinAsync(new SetMinParams { App = app, Platform = "win-x64", Channel = "stable", MinVersionCode = 2 });
        Assert.Equal(2, minimum.MinVersionCode);
        Assert.True((await reader.CheckAsync(stable, 1)).Mandatory);
        Assert.False((await reader.CheckAsync(stable, 2)).Mandatory);
        await admin.SetMinAsync(new SetMinParams { App = app, Platform = "win-x64", Channel = "stable", MinVersionCode = 0 });
        Assert.False((await reader.CheckAsync(stable, 1)).Mandatory);

        // Publishing with Force makes the new release the minimum.
        await Publish(admin, app, 3, Package("c3.bin", 500, 19), r => r.Force = true);
        var forced = await reader.CheckAsync(stable, 2);
        Assert.True(forced.Mandatory);
        Assert.Equal(3, forced.Manifest!.MinVersionCode);

        var listed = (await reader.GetAppsAsync()).Single(a => a.Id == app);
        var channels = listed.Platforms.Single(p => p.Platform == "win-x64").Channels;
        Assert.Equal(3, channels["stable"].VersionCode);
        Assert.Equal(2, channels["beta"].VersionCode);
    }

    [Fact]
    public async Task UploadOnlyReleasesAreOfferedNowhereUntilPromoted()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        var target = new Target(app, "win-x64");
        await Publish(admin, app, 1, Package("n1.bin", 500, 20));

        var hidden = await Publish(admin, app, 2, Package("n2.bin", 500, 21), r => r.NoChannel = true);
        Assert.Null(hidden.Manifest);
        Assert.Equal(1, (await reader.CheckAsync(target, 0)).Manifest!.VersionCode);

        await admin.PromoteAsync(new PromoteParams { App = app, Platform = "win-x64", Channel = "stable", VersionCode = 2 });
        Assert.Equal(2, (await reader.CheckAsync(target, 0)).Manifest!.VersionCode);
    }

    [Fact]
    public async Task WithdrawingAReleaseBlocksItsDownload()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        var target = new Target(app, "win-x64");
        await Publish(admin, app, 1, Package("y1.bin", 500, 22));
        await Publish(admin, app, 2, Package("y2.bin", 500, 23));
        var heldByAnOldClient = (await reader.CheckAsync(target, 0)).Manifest!; // validly signed manifest of release 2
        var old = await admin.ListReleasesAsync(app, "win-x64", includeYanked: true);
        Assert.Equal(new long[] { 2, 1 }, old.Releases.Select(r => r.VersionCode).ToArray());

        // Release 2 is on offer: it cannot be withdrawn.
        var offered = await Assert.ThrowsAsync<RelhubException>(() => admin.YankAsync(new YankParams { App = app, Platform = "win-x64", VersionCode = 2 }));
        Assert.Equal(ErrorCodes.Conflict, offered.Code);

        await admin.PromoteAsync(new PromoteParams { App = app, Platform = "win-x64", Channel = "stable", VersionCode = 1 });
        var yanked = await admin.YankAsync(new YankParams { App = app, Platform = "win-x64", VersionCode = 2, Reason = "bad build" });
        Assert.True(yanked.Yanked);
        Assert.Equal("bad build", yanked.YankReason);

        Assert.Equal(new long[] { 1 }, (await reader.ListReleasesAsync(app, "win-x64")).Releases.Select(r => r.VersionCode).ToArray());
        Assert.Equal(new long[] { 2, 1 }, (await reader.ListReleasesAsync(app, "win-x64", includeYanked: true)).Releases.Select(r => r.VersionCode).ToArray());

        // The withdrawn package cannot be downloaded any more, even with a manifest that verifies, and cannot be put back on a channel.
        using var dir = new TempDir();
        var gone = await Assert.ThrowsAsync<RelhubException>(() => reader.DownloadAsync(heldByAnOldClient, dir.File("x.bin")));
        Assert.Equal(ErrorCodes.NotFound, gone.Code);
        Assert.Empty(Directory.GetFiles(dir.Path));
        Assert.Equal(ErrorCodes.Conflict, (await Assert.ThrowsAsync<RelhubException>(() => admin.PromoteAsync(new PromoteParams { App = app, Platform = "win-x64", Channel = "stable", VersionCode = 2 }))).Code);

        await admin.UnyankAsync(new YankParams { App = app, Platform = "win-x64", VersionCode = 2 });
        Assert.Equal(2, (await reader.ListReleasesAsync(app, "win-x64")).Releases.Count);
    }

    // --- downloads ---

    [Fact]
    public async Task ResumesARealDownloadAndDiscardsACorruptOne()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        var package = Package("resume.bin", 3 << 20, 24);
        await Publish(admin, app, 1, package);
        var manifest = (await reader.CheckAsync(new Target(app, "win-x64"), 0)).Manifest!;
        var bytes = await File.ReadAllBytesAsync(package);
        using var dir = new TempDir();

        // An earlier attempt got the first megabyte.
        await File.WriteAllBytesAsync(dir.File("resume.bin.part"), bytes.AsSpan(0, 1 << 20).ToArray());
        long first = -1;
        await reader.DownloadAsync(manifest, dir.File("resume.bin"), new DownloadOptions { Progress = (done, _) => { if (first < 0) first = done; } });
        Assert.True(first > 1 << 20); // it continued after the first megabyte
        Assert.Equal(bytes, await File.ReadAllBytesAsync(dir.File("resume.bin")));
        Assert.False(File.Exists(dir.File("resume.bin.part")));

        // Garbage in the leftover file is caught by the final check and never installed.
        File.Delete(dir.File("resume.bin"));
        await File.WriteAllBytesAsync(dir.File("resume.bin.part"), new byte[1 << 20]);
        await Assert.ThrowsAsync<ChecksumException>(() => reader.DownloadAsync(manifest, dir.File("resume.bin")));
        Assert.Empty(Directory.GetFiles(dir.Path));
    }

    [Fact]
    public async Task CountsChecksAndDownloadsInTheStatistics()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        var target = new Target(app, "win-x64");
        await Publish(admin, app, 3, Package("s.bin", 2000, 25));
        using var dir = new TempDir();

        await reader.CheckAsync(target, 0);
        await reader.CheckAsync(target, 0);
        var update = await reader.CheckAsync(target, 1);
        await reader.DownloadAsync(update.Manifest!, dir.File("s.bin"));

        var stats = (await admin.GetStatsAsync(app)).Apps[app]["win-x64"];
        Assert.Equal(2, stats.Checks["stable/0"]);
        Assert.Equal(1, stats.Checks["stable/1"]);
        Assert.Equal(1, stats.Downloads[3].Count);
    }

    // --- JSON-RPC ---

    [Fact]
    public async Task JsonRpcReturnsTheSameThingsAsRest()
    {
        using var admin = Admin();
        using var reader = Reader();
        var app = await NewApp(admin);
        await Publish(admin, app, 7, Package("rpc.bin", 2000, 26));

        var result = await reader.CallAsync<CheckResult>("update.check", new CheckParams { App = app, Platform = "win-x64", VersionCode = 0 });
        Assert.True(result!.UpdateAvailable);
        result.Manifest!.Verify([RelhubKeys.Parse(_server.PublicKey)]); // a manifest delivered over RPC verifies the same way
        Assert.Equal(7, result.Manifest.VersionCode);

        var methods = await reader.CallAsync<List<MethodInfo>>("rpc.discover");
        Assert.Contains(methods!, m => m.Name == "update.check" && m.Auth == "public");
        Assert.Contains(methods!, m => m.Name == "app.create" && m.Auth == "admin");

        var info = await reader.CallAsync<ServerInfo>("server.info");
        Assert.Equal("release-publish", info!.Name);
        Assert.Equal(_server.PublicKey, info.Keys.Single(k => k.Active).PublicKey);

        // Errors carry the same codes as REST.
        var unknown = await Assert.ThrowsAsync<RelhubException>(() => reader.CallAsync<App>("app.get", new { app = "ghostapp" }));
        Assert.Equal(ErrorCodes.NotFound, unknown.Code);
        var denied = await Assert.ThrowsAsync<RelhubException>(() => reader.CallAsync<App>("app.create", new CreateAppParams { Id = "rpc-denied", Name = "x" }));
        Assert.Equal(ErrorCodes.Unauthorized, denied.Code);
        var invalid = await Assert.ThrowsAsync<RelhubException>(() => reader.CallAsync<CheckResult>("update.check", new { app }));
        Assert.Equal(ErrorCodes.InvalidArgument, invalid.Code);
        var missing = await Assert.ThrowsAsync<RelhubException>(() => reader.CallAsync<object>("no.such.method"));
        Assert.Equal(ErrorCodes.InvalidArgument, missing.Code);

        // Admin methods work with the token.
        var created = await admin.CallAsync<App>("app.create", new CreateAppParams { Id = "rpc" + Guid.NewGuid().ToString("N")[..8], Name = "via rpc" });
        Assert.Equal("via rpc", created!.Name);
    }

    [Fact]
    public async Task UpdatesAnAppsDisplayData()
    {
        using var admin = Admin();
        var app = await NewApp(admin);
        var updated = await admin.UpdateAppAsync(new UpdateAppParams { App = app, Name = "Renamed ✓", Description = "now with a description" });
        Assert.Equal("Renamed ✓", updated.Name);
        Assert.Equal("now with a description", (await admin.GetAppAsync(app)).Description);
    }
}
