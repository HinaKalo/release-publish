using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub.Client.Tests;

/// <summary>Download: resume, retry, verification, and what is left on disk in every outcome.</summary>
public class DownloadTests
{
    private static readonly byte[] Package = Responses.Package();

    private static Manifest Signed() => ManifestTests.SignedMain();

    private static RelhubClient NewClient(HttpMessageHandler handler, bool pin = true)
    {
        var options = new RelhubClientOptions { HttpClient = new HttpClient(handler) };
        if (pin)
        {
            options.TrustKey(ManifestFixtures.PublicKey);
        }
        return new RelhubClient(Responses.Base, options);
    }

    private static DownloadOptions Quick(Action<long, long>? progress = null, int retries = 0) =>
        new() { Progress = progress, Retries = retries, RetryWait = TimeSpan.FromMilliseconds(1) };

    [Fact]
    public async Task DownloadsAndVerifies()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);
        var steps = new List<(long Done, long Total)>();

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick((done, total) => steps.Add((done, total))));

        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
        Assert.False(File.Exists(dir.File("update.zip.part")));
        Assert.Equal("/release/v1/apps/nightdesk/win-x64/releases/10601/download", handler.Requests[0].RequestUri!.AbsolutePath);
        Assert.Null(handler.Requests[0].Headers.Range); // a fresh download asks for everything
        Assert.True(steps.Count > 1);
        Assert.Equal(((long)Package.Length, (long)Package.Length), steps[^1]);
        Assert.True(steps.Zip(steps.Skip(1), (a, b) => b.Done > a.Done).All(x => x));
    }

    [Fact]
    public async Task LeavesAMatchingFileAloneWithoutAskingTheServer()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("update.zip"), Package);
        var handler = FakeHandler.NeverCalled();
        using var client = NewClient(handler);
        var steps = new List<(long, long)>();

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick((d, t) => steps.Add((d, t))));

        Assert.Equal(0, handler.Calls);
        Assert.Equal(((long)Package.Length, (long)Package.Length), Assert.Single(steps));
    }

    [Fact]
    public async Task ReplacesAnOlderFileAtTheDestination()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("update.zip"), new byte[] { 1, 2, 3 });
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);

        await client.DownloadAsync(Signed(), dir.File("update.zip"));

        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
    }

    [Fact]
    public async Task ResumesAPartialFileWithRangeAndIfRange()
    {
        using var dir = new TempDir();
        const int have = 120_000;
        await File.WriteAllBytesAsync(dir.File("update.zip.part"), Package.AsSpan(0, have).ToArray());
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);
        long firstProgress = -1;

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick((done, _) => { if (firstProgress < 0) firstProgress = done; }));

        var request = Assert.Single(handler.Requests);
        Assert.Equal(have, request.Headers.Range!.Ranges.Single().From);
        Assert.Null(request.Headers.Range.Ranges.Single().To);
        Assert.Equal("\"" + Signed().Sha256 + "\"", request.Headers.IfRange!.EntityTag!.Tag);
        Assert.True(firstProgress > have); // the progress starts above what was already on disk
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
        Assert.False(File.Exists(dir.File("update.zip.part")));
    }

    [Fact]
    public async Task StartsOverWhenTheServerAnswers200ToARangeRequest()
    {
        // The file changed on the server (the If-Range did not match), so it sends everything.
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("update.zip.part"), Enumerable.Repeat((byte)0xAA, 50_000).ToArray()); // stale bytes
        var handler = new FakeHandler((request, _) =>
        {
            var full = Responses.Serve(new HttpRequestMessage(HttpMethod.Get, request.RequestUri), Package, Signed().Sha256);
            return full;
        });
        using var client = NewClient(handler);

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick());

        Assert.NotNull(handler.Requests[0].Headers.Range); // it did try to resume
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip"))); // and did not splice the stale bytes in
    }

    [Fact]
    public async Task StartsOverWhenTheServerCannotSatisfyTheRange()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("update.zip.part"), Package.AsSpan(0, 1000).ToArray());
        var handler = new FakeHandler((request, call) => call == 1
            ? new HttpResponseMessage(HttpStatusCode.RequestedRangeNotSatisfiable)
            : Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick());

        Assert.Equal(2, handler.Calls);
        Assert.Null(handler.Requests[1].Headers.Range); // the second request starts at zero
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
    }

    [Fact]
    public async Task IgnoresAPartialFileLargerThanThePackage()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("update.zip.part"), new byte[Package.Length + 10]);
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);

        await client.DownloadAsync(Signed(), dir.File("update.zip"));

        Assert.Null(handler.Requests[0].Headers.Range);
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
    }

    [Fact]
    public async Task ContinuesFromTheBreakAfterADroppedConnection()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((request, call) => call == 1
            ? Responses.Serve(request, Package, Signed().Sha256, dropAfter: 100_000)
            : Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick());

        Assert.Equal(2, handler.Calls);
        Assert.Equal(100_000, handler.Requests[1].Headers.Range!.Ranges.Single().From); // exactly where it broke
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
    }

    [Fact]
    public async Task GivesUpAfterTheConfiguredRetriesAndKeepsThePartialFile()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256, dropAfter: 0));
        using var client = NewClient(handler);

        await Assert.ThrowsAsync<IOException>(() => client.DownloadAsync(Signed(), dir.File("update.zip"), Quick(retries: 2)));

        Assert.Equal(3, handler.Calls); // the first try and two retries
        Assert.False(File.Exists(dir.File("update.zip")));
    }

    [Fact]
    public async Task ANegativeRetryCountMeansNoRetries()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256, dropAfter: 10));
        using var client = NewClient(handler);

        await Assert.ThrowsAsync<IOException>(() => client.DownloadAsync(Signed(), dir.File("update.zip"), Quick(retries: -1)));

        Assert.Equal(1, handler.Calls);
        Assert.Equal(10, new FileInfo(dir.File("update.zip.part")).Length); // what arrived is kept for the next attempt
    }

    [Fact]
    public async Task RetriesABusyServer()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((request, call) => call switch
        {
            1 => new HttpResponseMessage(HttpStatusCode.ServiceUnavailable),
            2 => new HttpResponseMessage(HttpStatusCode.TooManyRequests),
            _ => Responses.Serve(request, Package, Signed().Sha256),
        });
        using var client = NewClient(handler);

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick());

        Assert.Equal(3, handler.Calls);
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
    }

    [Fact]
    public async Task DoesNotRetryAWithdrawnRelease()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((_, _) => Responses.Error(HttpStatusCode.NotFound, "not_found", "release withdrawn"));
        using var client = NewClient(handler);

        var e = await Assert.ThrowsAsync<RelhubException>(() => client.DownloadAsync(Signed(), dir.File("update.zip"), Quick()));

        Assert.Equal(ErrorCodes.NotFound, e.Code);
        Assert.Equal(1, handler.Calls);
        Assert.Empty(Directory.GetFiles(dir.Path));
    }

    [Fact]
    public async Task DiscardsAPackageThatDoesNotMatchTheManifest()
    {
        using var dir = new TempDir();
        var corrupt = (byte[])Package.Clone();
        corrupt[12345] ^= 0xFF;
        var handler = new FakeHandler((request, _) => Responses.Serve(request, corrupt, Signed().Sha256));
        using var client = NewClient(handler);

        await Assert.ThrowsAsync<ChecksumException>(() => client.DownloadAsync(Signed(), dir.File("update.zip"), Quick()));

        Assert.Empty(Directory.GetFiles(dir.Path)); // neither the destination nor a .part is left
        Assert.Equal(1, handler.Calls); // a wrong package is not retried
    }

    [Fact]
    public async Task DiscardsAResumedPackageThatTurnsOutWrong()
    {
        // The first bytes on disk are garbage from an earlier attempt; the end result cannot match, and must not be installed.
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("update.zip.part"), Enumerable.Repeat((byte)7, 80_000).ToArray());
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);

        await Assert.ThrowsAsync<ChecksumException>(() => client.DownloadAsync(Signed(), dir.File("update.zip"), Quick()));

        Assert.Empty(Directory.GetFiles(dir.Path));
    }

    [Fact]
    public async Task RefusesAServerThatOffersAnotherBuild()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, new string('b', 64)));
        using var client = NewClient(handler);

        var e = await Assert.ThrowsAsync<ChecksumException>(() => client.DownloadAsync(Signed(), dir.File("update.zip"), Quick()));

        Assert.Contains("different build", e.Message);
        Assert.Empty(Directory.GetFiles(dir.Path)); // refused before any byte was written
    }

    [Fact]
    public async Task RefusesAManifestItCannotVerifyBeforeAnyRequest()
    {
        using var dir = new TempDir();
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);

        var forged = Signed() with { Size = 10, Sha256 = new string('0', 64) };
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.DownloadAsync(forged, dir.File("update.zip")));

        Assert.Contains("not from a trusted release key", e.Message);
        Assert.Equal(0, handler.Calls);
    }

    [Fact]
    public async Task CancellationStopsWithoutRetryingAndKeepsWhatArrived()
    {
        using var dir = new TempDir();
        using var cts = new CancellationTokenSource();
        var handler = new FakeHandler((request, _) => Responses.Serve(request, Package, Signed().Sha256));
        using var client = NewClient(handler);

        var e = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => client.DownloadAsync(Signed(), dir.File("update.zip"),
            Quick((done, _) => { if (done > 100_000) cts.Cancel(); }), cts.Token));

        Assert.NotNull(e);
        Assert.Equal(1, handler.Calls);
        Assert.False(File.Exists(dir.File("update.zip")));
        Assert.True(new FileInfo(dir.File("update.zip.part")).Length > 100_000);

        // The next call resumes where the cancelled one stopped.
        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick());
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
    }

    [Fact]
    public async Task ResumesAfterAPartialFileIsCompleteButNotYetVerified()
    {
        // A previous run downloaded everything but died before the final rename.
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("update.zip.part"), Package);
        var handler = FakeHandler.NeverCalled();
        using var client = NewClient(handler);

        await client.DownloadAsync(Signed(), dir.File("update.zip"), Quick());

        Assert.Equal(0, handler.Calls);
        Assert.Equal(Package, await File.ReadAllBytesAsync(dir.File("update.zip")));
    }
}
