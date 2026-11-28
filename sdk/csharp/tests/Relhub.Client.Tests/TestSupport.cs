using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub.Client.Tests;

/// <summary>An HttpMessageHandler that answers from a delegate and records what it was asked.</summary>
internal sealed class FakeHandler : HttpMessageHandler
{
    private readonly Func<HttpRequestMessage, int, Task<HttpResponseMessage>> _respond;

    public FakeHandler(Func<HttpRequestMessage, int, HttpResponseMessage> respond)
        => _respond = (request, call) => Task.FromResult(respond(request, call));

    /// <summary>For handlers that need to read the request body.</summary>
    public FakeHandler(Func<HttpRequestMessage, int, Task<HttpResponseMessage>> respond) => _respond = respond;

    /// <summary>A handler for code paths that must not touch the network.</summary>
    public static FakeHandler NeverCalled() =>
        new((Func<HttpRequestMessage, int, HttpResponseMessage>)((request, _) => throw new InvalidOperationException("no request was expected: " + request.RequestUri)));

    /// <summary>A handler whose every request fails the way an unreachable server does.</summary>
    public static FakeHandler Failing(Exception error) =>
        new((Func<HttpRequestMessage, int, HttpResponseMessage>)((_, _) => throw error));

    public List<HttpRequestMessage> Requests { get; } = new();

    public int Calls => Requests.Count;

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        int call;
        lock (Requests)
        {
            Requests.Add(request);
            call = Requests.Count;
        }
        return _respond(request, call);
    }
}

/// <summary>A stream that delivers <c>limit</c> bytes of <c>data</c> and then fails, like a connection that drops.</summary>
internal sealed class DroppingStream : Stream
{
    private readonly byte[] _data;
    private int _position;
    private readonly int _limit;

    public DroppingStream(byte[] data, int from, int limit)
    {
        _data = data;
        _position = from;
        _limit = limit;
    }

    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => false;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

    public override int Read(byte[] buffer, int offset, int count)
    {
        if (_position >= _limit)
        {
            throw new IOException("the connection was reset");
        }
        var n = Math.Min(Math.Min(count, 10_000), _limit - _position);
        Array.Copy(_data, _position, buffer, offset, n);
        _position += n;
        return n;
    }

    public override void Flush() => throw new NotSupportedException();
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
}

internal static class Responses
{
    public const string Base = "https://releases.test/release";

    public static HttpResponseMessage Json(string body, HttpStatusCode status = HttpStatusCode.OK)
        => new(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") };

    public static HttpResponseMessage Error(HttpStatusCode status, string code, string message)
        => Json("{\"error\":{\"code\":\"" + code + "\",\"message\":\"" + message + "\"}}", status);

    /// <summary>The body of a check/watch answer around a manifest JSON. The server's own booleans are given, true or false, to be ignored.</summary>
    public static string CheckBody(string manifestJson, bool serverSaysUpdate, bool serverSaysMandatory)
        => "{\"app\":\"nightdesk\",\"platform\":\"win-x64\",\"channel\":\"stable\",\"currentVersionCode\":999999,"
           + $"\"updateAvailable\":{(serverSaysUpdate ? "true" : "false")},\"mandatory\":{(serverSaysMandatory ? "true" : "false")},"
           + "\"manifest\":" + manifestJson + ",\"downloadPath\":\"v1/apps/evil/x/releases/1/download\"}";

    /// <summary>The package both manifests describe: byte i is i mod 251.</summary>
    public static byte[] Package()
    {
        var data = new byte[ManifestFixtures.PackageSize];
        for (var i = 0; i < data.Length; i++)
        {
            data[i] = (byte)(i % 251);
        }
        return data;
    }

    /// <summary>A download endpoint with Range and If-Range support, as the real server has.</summary>
    public static HttpResponseMessage Serve(HttpRequestMessage request, byte[] package, string sha256, int dropAfter = -1)
    {
        long from = 0;
        var partial = false;
        if (request.Headers.Range is { } range && range.Ranges.Count == 1 && range.Ranges.First().From is { } start)
        {
            // If-Range must carry the strong ETag of the file, which is its SHA-256.
            var tag = request.Headers.IfRange?.EntityTag?.Tag;
            if (tag is null || tag == "\"" + sha256 + "\"")
            {
                from = start;
                partial = true;
            }
        }
        if (from >= package.Length)
        {
            return new HttpResponseMessage(HttpStatusCode.RequestedRangeNotSatisfiable);
        }
        var limit = dropAfter >= 0 ? Math.Min(package.Length, (int)from + dropAfter) : package.Length;
        Stream body = dropAfter >= 0 && limit < package.Length
            ? new DroppingStream(package, (int)from, limit)
            : new MemoryStream(package, (int)from, package.Length - (int)from, writable: false);
        var response = new HttpResponseMessage(partial ? HttpStatusCode.PartialContent : HttpStatusCode.OK) { Content = new StreamContent(body) };
        response.Headers.Add("X-Content-SHA256", sha256);
        response.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        response.Content.Headers.ContentLength = package.Length - from;
        if (partial)
        {
            response.Content.Headers.ContentRange = new ContentRangeHeaderValue(from, package.Length - 1, package.Length);
        }
        return response;
    }
}

/// <summary>A scratch directory that is removed afterwards.</summary>
internal sealed class TempDir : IDisposable
{
    public TempDir()
    {
        Path = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "relhub-cs-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(Path);
    }

    public string Path { get; }

    public string File(string name) => System.IO.Path.Combine(Path, name);

    public void Dispose()
    {
        try
        {
            Directory.Delete(Path, recursive: true);
        }
        catch (IOException)
        {
        }
    }
}
