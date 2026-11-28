using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

namespace Relhub.Client.Tests;

/// <summary>Publish and JSON-RPC against a scripted transport: the wire format the Go server reads.</summary>
public class PublishAndCallTests
{
    private static RelhubClient NewClient(HttpMessageHandler handler, string? token = "rl_ci")
        => new(Responses.Base, new RelhubClientOptions { HttpClient = new HttpClient(handler), Token = token }.TrustKey(ManifestFixtures.PublicKey));

    private static string PublishedBody() =>
        "{\"release\":{\"app\":\"nightdesk\",\"platform\":\"win-x64\",\"versionCode\":10601,\"versionName\":\"1.6.1-测试\",\"file\":\"nightdesk-1.6.1-win-x64.zip\",\"size\":300000,\"sha256\":\"x\",\"publishedAt\":\"2026-10-27T06:00:00Z\"},\"manifest\":" + ManifestFixtures.Main + "}";

    private static async Task<(string Body, HttpRequestMessage Request)> Capture(HttpRequestMessage request)
    {
        var body = await request.Content!.ReadAsStringAsync();
        return (body, request);
    }

    /// <summary>Where a multipart field starts, matching the whole name (name=file is not name=fileName) with or without quotes; -1 if absent.</summary>
    private static int FieldPosition(string body, string name)
    {
        var m = System.Text.RegularExpressions.Regex.Match(body, "name=\"?" + name + "\"?(;|\r\n)");
        return m.Success ? m.Index : -1;
    }

    /// <summary>The value of a multipart text field.</summary>
    private static string FieldValue(string body, string name)
    {
        var at = FieldPosition(body, name);
        Assert.True(at >= 0, $"field {name} is missing");
        var start = body.IndexOf("\r\n\r\n", at, StringComparison.Ordinal) + 4;
        return body[start..body.IndexOf("\r\n", start, StringComparison.Ordinal)];
    }

    [Fact]
    public async Task SendsTheFieldsFirstAndThePackageLast()
    {
        using var dir = new TempDir();
        var package = Responses.Package();
        await File.WriteAllBytesAsync(dir.File("nightdesk.zip"), package);
        string body = "";
        HttpRequestMessage? seen = null;
        var handler = new FakeHandler(async (request, _) =>
        {
            (body, seen) = await Capture(request);
            return Responses.Json(PublishedBody(), HttpStatusCode.Created);
        });
        using var client = NewClient(handler);
        long lastSent = 0;

        var result = await client.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 10601, VersionName = "1.6.1-测试",
            Notes = "修复", Path = dir.File("nightdesk.zip"), Channel = "beta", MinVersionCode = 10000, Force = true, StoredName = "nd.zip",
            SkipPreflight = true, Progress = sent => lastSent = sent,
        });

        Assert.Equal(HttpMethod.Post, seen!.Method);
        Assert.Equal("/release/v1/apps/nightdesk/win-x64/releases", seen.RequestUri!.AbsolutePath);
        Assert.Equal("Bearer rl_ci", seen.Headers.Authorization!.ToString());
        Assert.True(seen.Headers.ExpectContinue); // a refusal arrives before the package is sent
        Assert.StartsWith("multipart/form-data", seen.Content!.Headers.ContentType!.MediaType);

        Assert.Equal("10601", FieldValue(body, "versionCode"));
        Assert.Equal("1.6.1-测试", FieldValue(body, "versionName"));
        Assert.Equal("修复", FieldValue(body, "notes"));
        Assert.Equal("beta", FieldValue(body, "channel"));
        Assert.Equal("10000", FieldValue(body, "minVersionCode"));
        Assert.Equal("true", FieldValue(body, "force"));
        Assert.Equal("nd.zip", FieldValue(body, "fileName"));
        Assert.Equal(Convert.ToHexString(SHA256.HashData(package)).ToLowerInvariant(), FieldValue(body, "sha256"));

        // Everything but the package comes before it, so the server can refuse a stale version cheaply.
        var file = FieldPosition(body, "file");
        Assert.True(file > 0);
        foreach (var field in new[] { "versionCode", "versionName", "notes", "channel", "minVersionCode", "force", "sha256", "fileName" })
        {
            Assert.InRange(FieldPosition(body, field), 1, file - 1); // present, and before the package
        }
        Assert.Matches("filename=\"?nightdesk.zip\"?", body);
        Assert.Equal(package.Length, lastSent);
        Assert.Equal(10601, result.Release.VersionCode);
        Assert.Equal("stable", result.Manifest!.Channel); // the answer is what the server says, verified
    }

    [Fact]
    public async Task NoChannelSendsAnEmptyChannelField()
    {
        string body = "";
        var handler = new FakeHandler(async (request, _) =>
        {
            body = await request.Content!.ReadAsStringAsync();
            return Responses.Json("{\"release\":{\"app\":\"nightdesk\",\"platform\":\"win-x64\",\"versionCode\":1,\"versionName\":\"1\",\"file\":\"p.bin\",\"size\":3,\"sha256\":\"x\",\"publishedAt\":\"t\"}}", HttpStatusCode.Created);
        });
        using var client = NewClient(handler);

        var result = await client.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 1, VersionName = "1", NoChannel = true,
            Content = new MemoryStream(new byte[] { 1, 2, 3 }), SkipPreflight = true,
        });

        Assert.Null(result.Manifest); // uploaded, offered nowhere
        Assert.Equal("", FieldValue(body, "channel")); // present and empty: upload without offering it anywhere
        Assert.Matches("filename=\"?package.bin\"?", body);
        Assert.Equal(-1, FieldPosition(body, "sha256")); // none was given for a stream
    }

    [Fact]
    public async Task PreflightRefusesAStaleVersionBeforeUploading()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("nightdesk.zip"), new byte[100]);
        var handler = new FakeHandler((request, _) => request.RequestUri!.AbsolutePath switch
        {
            "/release/v1/stats" => Responses.Json("{\"apps\":{}}"),
            "/release/v1/apps/nightdesk/win-x64/releases" when request.Method == HttpMethod.Get
                => Responses.Json("{\"releases\":[{\"app\":\"nightdesk\",\"platform\":\"win-x64\",\"versionCode\":10601,\"versionName\":\"1\",\"file\":\"f\",\"size\":1,\"sha256\":\"s\",\"publishedAt\":\"t\"}]}"),
            _ => throw new InvalidOperationException("the upload must not start: " + request.Method + " " + request.RequestUri),
        });
        using var client = NewClient(handler);

        var e = await Assert.ThrowsAsync<RelhubException>(() => client.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 10601, VersionName = "1.6.1", Path = dir.File("nightdesk.zip"),
        }));

        Assert.Equal(ErrorCodes.Conflict, e.Code);
        Assert.Contains("10601", e.Message);
        Assert.Equal(2, handler.Calls);
        Assert.Equal("?app=nightdesk", handler.Requests[0].RequestUri!.Query);
        Assert.Equal("?limit=1&includeYanked=1", handler.Requests[1].RequestUri!.Query);
    }

    [Fact]
    public async Task PreflightSurfacesAnUnauthorizedTokenFirst()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("nightdesk.zip"), new byte[100]);
        var handler = new FakeHandler((_, _) => Responses.Error(HttpStatusCode.Unauthorized, "unauthorized", "invalid token"));
        using var client = NewClient(handler, token: null);

        var e = await Assert.ThrowsAsync<RelhubException>(() => client.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 1, VersionName = "1", Path = dir.File("nightdesk.zip"),
        }));

        Assert.Equal(ErrorCodes.Unauthorized, e.Code);
        Assert.Equal(1, handler.Calls);
    }

    [Fact]
    public async Task PreflightAllowsTheFirstReleaseOfAPlatform()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("nightdesk.zip"), new byte[100]);
        var handler = new FakeHandler((request, _) => (request.Method.Method, request.RequestUri!.AbsolutePath) switch
        {
            ("GET", "/release/v1/stats") => Responses.Json("{\"apps\":{}}"),
            ("GET", "/release/v1/apps/nightdesk/linux-x64/releases") => Responses.Error(HttpStatusCode.NotFound, "not_found", "no releases"),
            ("GET", "/release/v1/apps/nightdesk") => Responses.Json("{\"id\":\"nightdesk\",\"name\":\"NightDesk\"}"),
            ("POST", _) => Responses.Json(PublishedBody(), HttpStatusCode.Created),
            _ => throw new InvalidOperationException(request.Method + " " + request.RequestUri),
        });
        using var client = NewClient(handler);

        await client.PublishAsync(new PublishRequest { App = "nightdesk", Platform = "linux-x64", VersionCode = 1, VersionName = "1", Path = dir.File("nightdesk.zip") });

        Assert.Equal(4, handler.Calls); // stats, releases (empty), the app itself, then the upload
    }

    [Fact]
    public async Task PreflightReportsAnUnknownApp()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("x.zip"), new byte[10]);
        var handler = new FakeHandler((request, _) => request.RequestUri!.AbsolutePath == "/release/v1/stats"
            ? Responses.Json("{\"apps\":{}}")
            : Responses.Error(HttpStatusCode.NotFound, "not_found", "no such app"));
        using var client = NewClient(handler);

        var e = await Assert.ThrowsAsync<RelhubException>(() => client.PublishAsync(new PublishRequest
        {
            App = "ghost", Platform = "win-x64", VersionCode = 1, VersionName = "1", Path = dir.File("x.zip"),
        }));

        Assert.Equal(ErrorCodes.NotFound, e.Code);
    }

    [Fact]
    public async Task ExplainsAnUploadThatTheServerDroppedMidway()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("nightdesk.zip"), new byte[100]);
        var posts = 0;
        var handler = new FakeHandler((request, _) =>
        {
            if (request.Method == HttpMethod.Post)
            {
                posts++;
                throw new HttpRequestException("Error while copying content to a stream.", new IOException("Broken pipe"));
            }
            // Only now, after the failed upload, does the version turn out to be taken (someone published in between).
            return request.RequestUri!.AbsolutePath == "/release/v1/stats"
                ? Responses.Json("{\"apps\":{}}")
                : Responses.Json("{\"releases\":[{\"app\":\"nightdesk\",\"platform\":\"win-x64\",\"versionCode\":9,\"versionName\":\"9\",\"file\":\"f\",\"size\":1,\"sha256\":\"s\",\"publishedAt\":\"t\"}]}");
        });
        using var client = NewClient(handler);

        var e = await Assert.ThrowsAsync<RelhubException>(() => client.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 9, VersionName = "9", Path = dir.File("nightdesk.zip"), SkipPreflight = true,
        }));

        Assert.Equal(ErrorCodes.Conflict, e.Code); // not "broken pipe"
        Assert.Equal(1, posts);
    }

    [Fact]
    public async Task KeepsTheTransportErrorWhenNothingExplainsIt()
    {
        using var dir = new TempDir();
        await File.WriteAllBytesAsync(dir.File("nightdesk.zip"), new byte[100]);
        using var client = NewClient(FakeHandler.Failing(new HttpRequestException("connection refused")));

        var e = await Assert.ThrowsAsync<HttpRequestException>(() => client.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 9, VersionName = "9", Path = dir.File("nightdesk.zip"), SkipPreflight = true,
        }));

        Assert.Contains("connection refused", e.Message);
    }

    [Fact]
    public async Task NeedsAPackage()
    {
        using var client = NewClient(FakeHandler.NeverCalled());
        await Assert.ThrowsAsync<ArgumentException>(() => client.PublishAsync(new PublishRequest { App = "nightdesk", Platform = "win-x64", VersionCode = 1, VersionName = "1" }));
        await Assert.ThrowsAnyAsync<IOException>(() => client.PublishAsync(new PublishRequest { App = "nightdesk", Platform = "win-x64", VersionCode = 1, VersionName = "1", Path = "/nonexistent/x.zip" }));
    }

    [Fact]
    public async Task RefusesAnUnverifiableManifestInThePublishAnswer()
    {
        var forged = PublishedBody().Replace("\"size\":300000,\"sha256\":\"3c65", "\"size\":300001,\"sha256\":\"3c65", StringComparison.Ordinal);
        var handler = new FakeHandler((_, _) => Responses.Json(forged, HttpStatusCode.Created));
        using var client = NewClient(handler);

        await Assert.ThrowsAsync<RelhubException>(() => client.PublishAsync(new PublishRequest
        {
            App = "nightdesk", Platform = "win-x64", VersionCode = 1, VersionName = "1", Content = new MemoryStream(new byte[3]), SkipPreflight = true,
        }));
    }

    // --- JSON-RPC ---

    [Fact]
    public async Task CallsAMethodAndDecodesTheResult()
    {
        string sent = "";
        var handler = new FakeHandler(async (request, _) =>
        {
            sent = await request.Content!.ReadAsStringAsync();
            return Responses.Json("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":" + Responses.CheckBody(ManifestFixtures.Main, true, false) + "}");
        });
        using var client = NewClient(handler);

        var result = await client.CallAsync<CheckResult>("update.check", new CheckParams { App = "nightdesk", Platform = "win-x64", VersionCode = 8 });

        Assert.Equal(10601, result!.Manifest!.VersionCode);
        Assert.Equal("/release/v1/rpc", handler.Requests[0].RequestUri!.AbsolutePath);
        using var doc = JsonDocument.Parse(sent);
        Assert.Equal("2.0", doc.RootElement.GetProperty("jsonrpc").GetString());
        Assert.Equal("update.check", doc.RootElement.GetProperty("method").GetString());
        Assert.Equal(8, doc.RootElement.GetProperty("params").GetProperty("versionCode").GetInt64());
        Assert.False(doc.RootElement.GetProperty("params").TryGetProperty("channel", out _)); // null fields are left out
    }

    [Fact]
    public async Task CallTakesTheCodeFromTheErrorData()
    {
        var handler = new FakeHandler((_, _) => Responses.Json("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32004,\"message\":\"versionCode 3 is not higher\",\"data\":{\"code\":\"conflict\"}}}"));
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CallAsync<object>("channel.promote", new { app = "x" }));
        Assert.Equal(ErrorCodes.Conflict, e.Code);
        Assert.Equal("versionCode 3 is not higher", e.ServerMessage);
    }

    [Theory]
    [InlineData(-32602, "invalid_argument")]
    [InlineData(-32601, "invalid_argument")]
    [InlineData(-32700, "invalid_argument")]
    [InlineData(-32603, "internal")]
    [InlineData(-32000, "internal")]
    public async Task CallFallsBackToTheNumericCode(int numeric, string expected)
    {
        var handler = new FakeHandler((_, _) => Responses.Json("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":" + numeric + ",\"message\":\"m\"}}"));
        using var client = NewClient(handler);
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CallAsync<object>("x"));
        Assert.Equal(expected, e.Code);
    }

    [Fact]
    public async Task CallReturnsDefaultForANullResultAndReportsHttpLevelFailures()
    {
        var handler = new FakeHandler((_, call) => call == 1
            ? Responses.Json("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}")
            : Responses.Error(HttpStatusCode.Unauthorized, "unauthorized", "invalid token"));
        using var client = NewClient(handler);

        Assert.Null(await client.CallAsync<CheckResult>("update.wait", new CheckParams { App = "nightdesk", Platform = "win-x64" }));
        var e = await Assert.ThrowsAsync<RelhubException>(() => client.CallAsync<object>("app.create"));
        Assert.Equal(ErrorCodes.Unauthorized, e.Code);
    }

    [Fact]
    public async Task CallNumbersItsRequests()
    {
        var ids = new System.Collections.Generic.List<long>();
        var handler = new FakeHandler(async (request, _) =>
        {
            using var doc = JsonDocument.Parse(await request.Content!.ReadAsStringAsync());
            ids.Add(doc.RootElement.GetProperty("id").GetInt64());
            return Responses.Json("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}");
        });
        using var client = NewClient(handler);
        await client.CallAsync<MethodInfo[]>("rpc.discover");
        await client.CallAsync<MethodInfo[]>("rpc.discover");
        Assert.Equal(new long[] { 1, 2 }, ids);
    }

    // --- management paths ---

    [Fact]
    public async Task ManagementCallsUseTheDocumentedMethodsAndPaths()
    {
        var handler = new FakeHandler((request, _) =>
        {
            var key = request.Method.Method + " " + request.RequestUri!.AbsolutePath;
            return key switch
            {
                "POST /release/v1/apps" or "PATCH /release/v1/apps/demo" => Responses.Json("{\"id\":\"demo\",\"name\":\"Demo\"}", HttpStatusCode.Created),
                "POST /release/v1/apps/demo/android/channels/stable" or "PATCH /release/v1/apps/demo/android/channels/stable" => Responses.Json(ManifestFixtures.Main),
                "POST /release/v1/apps/demo/android/releases/2/yank" or "POST /release/v1/apps/demo/android/releases/2/unyank" => Responses.Json("{\"app\":\"demo\",\"platform\":\"android\",\"versionCode\":2,\"yanked\":true}"),
                "GET /release/v1/stats" => Responses.Json("{\"apps\":{\"demo\":{\"android\":{\"downloads\":{\"2\":{\"count\":5,\"last\":\"t\"}},\"checks\":{\"stable/1\":7}}}}}"),
                "POST /release/v1/tokens" => Responses.Json("{\"token\":\"rl_x\",\"info\":{\"id\":\"i1\",\"name\":\"ci\",\"apps\":[\"demo\"],\"createdAt\":\"t\"}}", HttpStatusCode.Created),
                "GET /release/v1/tokens" => Responses.Json("{\"tokens\":[{\"id\":\"i1\",\"name\":\"ci\",\"createdAt\":\"t\"}]}"),
                "DELETE /release/v1/tokens/i1" => new HttpResponseMessage(HttpStatusCode.NoContent),
                _ => throw new InvalidOperationException(key),
            };
        });
        using var client = NewClient(handler);

        await client.CreateAppAsync(new CreateAppParams { Id = "demo", Name = "Demo" });
        await client.UpdateAppAsync(new UpdateAppParams { App = "demo", Name = "Demo 2" });
        await client.PromoteAsync(new PromoteParams { App = "demo", Platform = "android", Channel = "stable", VersionCode = 2 });
        await client.SetMinAsync(new SetMinParams { App = "demo", Platform = "android", Channel = "stable", MinVersionCode = 1 });
        Assert.True((await client.YankAsync(new YankParams { App = "demo", Platform = "android", VersionCode = 2, Reason = "bad" })).Yanked);
        await client.UnyankAsync(new YankParams { App = "demo", Platform = "android", VersionCode = 2 });
        var stats = await client.GetStatsAsync("demo");
        Assert.Equal(5, stats.Apps["demo"]["android"].Downloads[2].Count);
        Assert.Equal(7, stats.Apps["demo"]["android"].Checks["stable/1"]);
        var token = await client.CreateTokenAsync(new CreateTokenParams { Name = "ci", Apps = new() { "demo" } });
        Assert.Equal("rl_x", token.Token);
        Assert.Equal("demo", Assert.Single(token.Info.Apps));
        Assert.Equal("i1", Assert.Single(await client.ListTokensAsync()).Id);
        await client.RevokeTokenAsync("i1");

        Assert.Equal(10, handler.Calls);
        Assert.Equal("?app=demo", handler.Requests[6].RequestUri!.Query);
    }
}
