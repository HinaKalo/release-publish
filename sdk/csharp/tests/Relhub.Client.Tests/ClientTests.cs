using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub.Client.Tests;

/// <summary>The client against a scripted transport: what it sends, what it believes, what it refuses.</summary>
public class ClientTests
{
    private static readonly Target Nightdesk = new("nightdesk", "win-x64");

    private static RelhubClient NewClient(HttpMessageHandler handler, bool pin = true, string? token = null, Action<RelhubClientOptions>? tweak = null)
    {
        var options = new RelhubClientOptions { HttpClient = new HttpClient(handler), Token = token, UserAgent = "tests/1" };
        if (pin)
        {
            options.TrustKey(ManifestFixtures.PublicKey);
        }
        tweak?.Invoke(options);
        return new RelhubClient(Responses.Base, options);
    }

    private static RelhubClient FastRetries(HttpMessageHandler handler) =>
        NewClient(handler, tweak: o => { o.RetryPauseMin = TimeSpan.FromMilliseconds(1); o.RetryPauseMax = TimeSpan.FromMilliseconds(4); });

    private static string Sha256Of(byte[] data) => Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();

    private static Manifest Signed() => ManifestTests.SignedMain();

    // --- construction ---

    [Theory]
    [InlineData("")]
    [InlineData("releases.test/release")]
    [InlineData("ftp://releases.test/")]
    [InlineData("/release")]
    public void RefusesAnythingButAnHttpUrl(string url)
    {
        Assert.Throws<ArgumentException>(() => new RelhubClient(url));
    }

    [Fact]
    public void TrimsTheTrailingSlashAndKeepsThePrefix()
    {
        using var client = new RelhubClient("https://releases.test/release///");
        Assert.Equal("https://releases.test/release", client.BaseUrl);
    }

    [Fact]
    public async Task DoesNotDisposeAnHttpClientItWasGiven()
    {
        var handler = new FakeHandler((_, _) => Responses.Json("{\"name\":\"release-publish\",\"apiVersion\":1,\"keys\":[],\"time\":\"\"}"));
        var http = new HttpClient(handler);
        new RelhubClient(Responses.Base, new RelhubClientOptions { HttpClient = http }).Dispose();
        using var client = new RelhubClient(Responses.Base, new RelhubClientOptions { HttpClient = http });
        Assert.Equal("release-publish", (await client.GetInfoAsync()).Name);
    }

    // --- check ---

    [Fact]
    public async Task SendsTheCheckRequestTheServerExpects()
    {
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(ManifestFixtures.Main, false, false)));
        using var client = NewClient(handler);
        await client.CheckAsync(Nightdesk, 10100);

        var request = Assert.Single(handler.Requests);
        Assert.Equal(HttpMethod.Get, request.Method);
        Assert.Equal("/release/v1/apps/nightdesk/check", request.RequestUri!.AbsolutePath);
        Assert.Equal("?platform=win-x64&channel=stable&versionCode=10100", request.RequestUri.Query);
        Assert.Equal("tests/1", request.Headers.UserAgent.ToString());
        Assert.Null(request.Headers.Authorization);
    }

    [Fact]
    public async Task SendsTheTokenOnlyWhenOneIsConfigured()
    {
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(ManifestFixtures.Main, false, false)));
        using var client = NewClient(handler, token: "rl_secret");
        await client.CheckAsync(Nightdesk, 10100);
        Assert.Equal("Bearer rl_secret", handler.Requests[0].Headers.Authorization!.ToString());
    }

    [Theory]
    [InlineData(10601, false, false)] // up to date
    [InlineData(20000, false, false)] // newer than the channel (a beta build): nothing to do
    [InlineData(10100, true, false)] // newer exists, above the minimum of 10000
    [InlineData(10000, true, false)] // exactly at the minimum is fine
    [InlineData(9999, true, true)] // below the minimum: mandatory
    [InlineData(0, true, true)] // unknown installed version
    public async Task DerivesTheVerdictFromTheSignedManifest(long have, bool update, bool mandatory)
    {
        // The server claims the opposite of the truth every time; the client must not listen.
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(ManifestFixtures.Main, !update, !mandatory)));
        using var client = NewClient(handler);
        var result = await client.CheckAsync(Nightdesk, have);
        Assert.Equal(update, result.UpdateAvailable);
        Assert.Equal(mandatory, result.Mandatory);
        Assert.Equal(have, result.CurrentVersionCode);
        Assert.Equal(10601, result.Manifest!.VersionCode);
        Assert.Equal("v1/apps/nightdesk/win-x64/releases/10601/download", result.DownloadPath); // not the server's "evil" path
    }

    [Fact]
    public async Task RefusesTheManifestOfAnotherApp()
    {
        // Validly signed, by the right key, but not what was asked for.
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(ManifestFixtures.OtherApp, true, true)));
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(Nightdesk, 0));
        Assert.Equal(ErrorCodes.InvalidArgument, e.Code);
        Assert.Contains("otherapp/win-x64/stable", e.Message);
    }

    [Fact]
    public async Task RefusesAnotherChannelThanRequested()
    {
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(ManifestFixtures.Main, true, true)));
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(Nightdesk with { Channel = "beta" }, 0));
        Assert.Equal(ErrorCodes.InvalidArgument, e.Code);
    }

    [Fact]
    public async Task RefusesATamperedManifestWhenKeysArePinned()
    {
        var forged = JsonSerializer.Serialize(Signed() with { Sha256 = new string('0', 64) });
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(forged, true, false)));
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(Nightdesk, 0));
        Assert.Contains("not from a trusted release key", e.Message);
    }

    [Fact]
    public async Task WithoutPinnedKeysOnlyTheShapeIsChecked()
    {
        var forged = JsonSerializer.Serialize(Signed() with { Sha256 = new string('0', 64) });
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(forged, true, false)));
        using var client = NewClient(handler, pin: false);
        Assert.True((await client.CheckAsync(Nightdesk, 0)).UpdateAvailable); // documented: protects against corruption only

        var malformed = JsonSerializer.Serialize(Signed() with { File = "../evil" });
        var bad = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(malformed, true, false)));
        using var strict = NewClient(bad, pin: false);
        await Assert.ThrowsAsync<RelhubException>(() => strict.CheckAsync(Nightdesk, 0));
    }

    [Fact]
    public async Task RefusesAnAnswerWithoutManifest()
    {
        var handler = new FakeHandler((_, _) => Responses.Json("{\"app\":\"nightdesk\",\"updateAvailable\":true}"));
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(Nightdesk, 0));
        Assert.Equal(ErrorCodes.InvalidArgument, e.Code);
    }

    // --- errors ---

    [Theory]
    [InlineData(HttpStatusCode.NotFound, "not_found")]
    [InlineData(HttpStatusCode.Unauthorized, "unauthorized")]
    [InlineData(HttpStatusCode.Forbidden, "forbidden")]
    [InlineData(HttpStatusCode.Conflict, "conflict")]
    [InlineData(HttpStatusCode.RequestEntityTooLarge, "too_large")]
    [InlineData(HttpStatusCode.ServiceUnavailable, "unavailable")]
    public async Task MapsTheErrorBodyOfTheServer(HttpStatusCode status, string code)
    {
        var handler = new FakeHandler((_, _) => Responses.Error(status, code, "the reason"));
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(Nightdesk, 0));
        Assert.Equal(code, e.Code);
        Assert.Equal("the reason", e.ServerMessage);
        Assert.Equal(code + ": the reason", e.Message);
        Assert.Equal((int)status, e.HttpStatus);
    }

    [Theory]
    [InlineData(HttpStatusCode.BadGateway, "unavailable")]
    [InlineData(HttpStatusCode.GatewayTimeout, "unavailable")]
    [InlineData(HttpStatusCode.NotFound, "not_found")]
    [InlineData(HttpStatusCode.InternalServerError, "internal")]
    public async Task MapsAnswersThatCameFromAProxyWithoutErrorBody(HttpStatusCode status, string code)
    {
        var handler = new FakeHandler((_, _) => new HttpResponseMessage(status) { Content = new StringContent("<html>nginx</html>") });
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(Nightdesk, 0));
        Assert.Equal(code, e.Code);
        Assert.Contains("<html>nginx</html>", e.Message);
    }

    [Fact]
    public async Task ReportsAnUnreadableAnswerAsAnInternalError()
    {
        // A captive portal answering 200 with a login page.
        var handler = new FakeHandler((_, _) => new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("<html>sign in</html>") });
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(Nightdesk, 0));
        Assert.Equal(ErrorCodes.Internal, e.Code);
        Assert.Contains("unreadable answer", e.Message);
    }

    // --- watch ---

    [Fact]
    public async Task WatchReturnsNullWhenTheTimeRanOut()
    {
        var handler = new FakeHandler((_, _) => new HttpResponseMessage(HttpStatusCode.NoContent));
        using var client = NewClient(handler);
        Assert.Null(await client.WatchAsync(Nightdesk, 10601, TimeSpan.FromSeconds(2.5)));
        Assert.Contains("wait=2.5", handler.Requests[0].RequestUri!.Query);
        Assert.Equal("/release/v1/apps/nightdesk/watch", handler.Requests[0].RequestUri!.AbsolutePath);

        Assert.Null(await client.WatchAsync(Nightdesk, 10601, TimeSpan.Zero));
        Assert.DoesNotContain("wait=", handler.Requests[1].RequestUri!.Query); // zero means the server's maximum
    }

    [Fact]
    public async Task WatchReturnsTheNewReleaseAndNotAStaleOne()
    {
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(ManifestFixtures.Main, true, false)));
        using var client = NewClient(handler);
        var result = await client.WatchAsync(Nightdesk, 10100, TimeSpan.FromSeconds(1));
        Assert.True(result!.UpdateAvailable);
        Assert.Equal(10601, result.Manifest!.VersionCode);

        // The server insists there is an update, but the signed manifest is not newer than what we have.
        Assert.Null(await client.WatchAsync(Nightdesk, 10601, TimeSpan.FromSeconds(1)));
    }

    [Fact]
    public async Task WatchLoopRetriesBusyAnswersThenYieldsAndAdvances()
    {
        var handler = new FakeHandler((request, call) => call switch
        {
            1 => Responses.Error(HttpStatusCode.ServiceUnavailable, "unavailable", "too many clients are waiting"),
            2 => throw new HttpRequestException("connection refused"),
            3 => new HttpResponseMessage(HttpStatusCode.NoContent),
            4 => Responses.Json(Responses.CheckBody(ManifestFixtures.Main, true, true)),
            _ => new HttpResponseMessage(HttpStatusCode.NoContent),
        });
        using var client = FastRetries(handler);
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));

        var seen = new List<long>();
        await foreach (var result in client.WatchLoopAsync(Nightdesk, 10100, cts.Token))
        {
            seen.Add(result.Manifest!.VersionCode);
            break;
        }
        Assert.Equal(new long[] { 10601 }, seen);
        Assert.Equal(4, handler.Calls);
        Assert.All(handler.Requests.Take(4), r => Assert.Contains("versionCode=10100", r.RequestUri!.Query));
        Assert.Contains("wait=45", handler.Requests[0].RequestUri!.Query);
    }

    [Fact]
    public async Task WatchLoopContinuesFromTheVersionItJustYielded()
    {
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        var handler = new FakeHandler((request, call) =>
        {
            if (call == 1)
            {
                return Responses.Json(Responses.CheckBody(ManifestFixtures.Main, true, false));
            }
            cts.Cancel(); // the second request is the one that must ask from 10601
            return new HttpResponseMessage(HttpStatusCode.NoContent);
        });
        using var client = FastRetries(handler);

        var yielded = 0;
        await Assert.ThrowsAnyAsync<OperationCanceledException>(async () =>
        {
            await foreach (var _ in client.WatchLoopAsync(Nightdesk, 10100, cts.Token))
            {
                yielded++;
            }
        });
        Assert.Equal(1, yielded);
        Assert.Contains("versionCode=10601", handler.Requests[1].RequestUri!.Query);
    }

    [Fact]
    public async Task WatchLoopStopsOnAProtocolError()
    {
        var handler = new FakeHandler((_, _) => Responses.Error(HttpStatusCode.NotFound, "not_found", "unknown app"));
        using var client = FastRetries(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(async () =>
        {
            await foreach (var _ in client.WatchLoopAsync(Nightdesk, 0))
            {
            }
        });
        Assert.Equal(ErrorCodes.NotFound, e.Code);
        Assert.Equal(1, handler.Calls); // not retried
    }

    [Fact]
    public async Task WatchLoopStopsOnABadSignature()
    {
        var forged = JsonSerializer.Serialize(Signed() with { Notes = "tampered" });
        var handler = new FakeHandler((_, _) => Responses.Json(Responses.CheckBody(forged, true, false)));
        using var client = FastRetries(handler);
        await Assert.ThrowsAsync<RelhubException>(async () =>
        {
            await foreach (var _ in client.WatchLoopAsync(Nightdesk, 0))
            {
            }
        });
        Assert.Equal(1, handler.Calls);
    }

    [Fact]
    public async Task WatchLoopEndsWhenCancelledDuringTheRetryPause()
    {
        var handler = FakeHandler.Failing(new HttpRequestException("offline"));
        using var client = NewClient(handler, tweak: o => { o.RetryPauseMin = TimeSpan.FromMinutes(5); o.RetryPauseMax = TimeSpan.FromMinutes(5); });
        using var cts = new CancellationTokenSource();
        var loop = Task.Run(async () =>
        {
            await foreach (var _ in client.WatchLoopAsync(Nightdesk, 0, cts.Token))
            {
            }
        });
        while (handler.Calls == 0)
        {
            await Task.Delay(5);
        }
        cts.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => loop.WaitAsync(TimeSpan.FromSeconds(10)));
    }

    [Fact]
    public async Task WatchLoopAlwaysEndsWithACancellationWhenCancelledWhileTheNetworkFails()
    {
        // Cancelling at every moment of a failing request must give a cancellation, never the network error that happened to
        // be in flight (the retry decision and the cancellation check must not be able to disagree).
        var handler = FakeHandler.Failing(new HttpRequestException("offline"));
        using var client = NewClient(handler, tweak: o => { o.RetryPauseMin = TimeSpan.FromMinutes(5); o.RetryPauseMax = TimeSpan.FromMinutes(5); });
        for (var round = 0; round < 200; round++)
        {
            using var cts = new CancellationTokenSource();
            var loop = Task.Run(async () =>
            {
                await foreach (var _ in client.WatchLoopAsync(Nightdesk, 0, cts.Token))
                {
                }
            });
            for (var spin = 0; spin < round % 7; spin++)
            {
                await Task.Yield();
            }
            cts.Cancel();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => loop.WaitAsync(TimeSpan.FromSeconds(30)));
        }
    }

    // --- latest, apps, releases ---

    [Fact]
    public async Task LatestIsVerifiedAndMustBeTheRequestedTarget()
    {
        var handler = new FakeHandler((_, _) => Responses.Json(ManifestFixtures.Main));
        using var client = NewClient(handler);
        var manifest = await client.GetLatestAsync(Nightdesk);
        Assert.Equal(10601, manifest.VersionCode);
        Assert.Equal("/release/v1/apps/nightdesk/win-x64/latest", handler.Requests[0].RequestUri!.AbsolutePath);
        Assert.Equal("?channel=stable", handler.Requests[0].RequestUri!.Query);

        var other = new FakeHandler((_, _) => Responses.Json(ManifestFixtures.OtherApp));
        using var wrong = NewClient(other);
        await Assert.ThrowsAsync<RelhubException>(() => wrong.GetLatestAsync(Nightdesk));
    }

    [Fact]
    public async Task ListsReleasesWithPaging()
    {
        var handler = new FakeHandler((_, _) => Responses.Json("{\"releases\":[{\"app\":\"nightdesk\",\"platform\":\"win-x64\",\"versionCode\":9,\"versionName\":\"0.9.0\",\"file\":\"a.zip\",\"size\":5,\"sha256\":\"x\",\"publishedAt\":\"t\",\"yanked\":true,\"yankReason\":\"bad\"}],\"next\":9}"));
        using var client = NewClient(handler);
        var page = await client.ListReleasesAsync("nightdesk", "win-x64", limit: 1, before: 10, includeYanked: true);
        Assert.Equal(9, page.Next);
        Assert.True(page.Releases[0].Yanked);
        Assert.Equal("bad", page.Releases[0].YankReason);
        Assert.Equal("?limit=1&before=10&includeYanked=1", handler.Requests[0].RequestUri!.Query);
    }

    [Fact]
    public async Task EscapesIdentifiersInThePath()
    {
        var handler = new FakeHandler((_, _) => Responses.Error(HttpStatusCode.NotFound, "not_found", "no such app"));
        using var client = NewClient(handler);
        await Assert.ThrowsAsync<RelhubException>(() => client.GetAppAsync("../../admin"));
        // One path segment under /release/v1/apps: the slashes are escaped, not interpreted.
        Assert.Equal("/release/v1/apps/..%2F..%2Fadmin", handler.Requests[0].RequestUri!.AbsolutePath);

        await Assert.ThrowsAsync<RelhubException>(() => client.CheckAsync(new Target("a b?x=1#y", "win-x64"), 0));
        Assert.Equal("/release/v1/apps/a%20b%3Fx%3D1%23y/check", handler.Requests[1].RequestUri!.AbsolutePath);
    }
}
