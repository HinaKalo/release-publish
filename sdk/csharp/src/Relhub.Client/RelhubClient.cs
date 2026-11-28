using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub;

/// <summary>
/// Talks to one release-publish server: check for updates, wait for a new release, download packages with
/// resume and verification, and (with a token) publish and manage releases. It is safe for concurrent use;
/// create one per server and share it. Dispose it when done (only an HTTP client it created itself is disposed).
/// </summary>
public sealed partial class RelhubClient : IDisposable
{
    private readonly string _baseUrl;
    private readonly HttpClient _http;
    private readonly bool _ownsHttp;
    private readonly string? _token;
    private readonly byte[][] _keys;
    private readonly string _userAgent;
    private readonly TimeSpan _pauseMin;
    private readonly TimeSpan _pauseMax;
    private long _rpcId;

    /// <summary>Creates a client for the server at <paramref name="baseUrl"/>, including any path prefix the reverse proxy adds (https://host/release).</summary>
    /// <exception cref="ArgumentException">The URL is not an absolute http(s) URL.</exception>
    public RelhubClient(string baseUrl, RelhubClientOptions? options = null)
    {
        if (!Uri.TryCreate(baseUrl, UriKind.Absolute, out var uri) || (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps))
        {
            throw new ArgumentException($"\"{baseUrl}\" is not an http(s) URL", nameof(baseUrl));
        }
        options ??= new RelhubClientOptions();
        _baseUrl = uri.ToString().TrimEnd('/');
        _token = string.IsNullOrEmpty(options.Token) ? null : options.Token;
        _keys = new List<byte[]>(options.TrustedKeys).ToArray();
        _userAgent = options.UserAgent;
        _pauseMin = options.RetryPauseMin;
        _pauseMax = options.RetryPauseMax;
        if (options.HttpClient is { } supplied)
        {
            _http = supplied;
        }
        else
        {
            // No overall timeout: a download or a long poll takes as long as it takes. Cancellation tokens bound the calls.
            _http = new HttpClient { Timeout = Timeout.InfiniteTimeSpan };
            _ownsHttp = true;
        }
    }

    /// <summary>The server URL the client was created with, without a trailing slash.</summary>
    public string BaseUrl => _baseUrl;

    public void Dispose()
    {
        if (_ownsHttp)
        {
            _http.Dispose();
        }
    }

    // --- plumbing ---

    private HttpRequestMessage NewRequest(HttpMethod method, string path, IEnumerable<KeyValuePair<string, string>>? query = null)
    {
        var url = new StringBuilder(_baseUrl).Append('/').Append(path.TrimStart('/'));
        var separator = '?';
        if (query is not null)
        {
            foreach (var (key, value) in query)
            {
                url.Append(separator).Append(Uri.EscapeDataString(key)).Append('=').Append(Uri.EscapeDataString(value));
                separator = '&';
            }
        }
        var request = new HttpRequestMessage(method, url.ToString());
        request.Headers.TryAddWithoutValidation("User-Agent", _userAgent);
        if (_token is not null)
        {
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _token);
        }
        return request;
    }

    private static string Segment(string value) => Uri.EscapeDataString(value);

    private static string Inv(long value) => value.ToString(CultureInfo.InvariantCulture);

    /// <summary>Turns a non-2xx answer into a <see cref="RelhubException"/>.</summary>
    private static async Task<RelhubException> ApiErrorAsync(HttpResponseMessage response, CancellationToken ct)
    {
        string body;
        try
        {
            body = await ReadBoundedAsync(response, 64 << 10, truncate: true, ct).ConfigureAwait(false);
        }
        catch (Exception e) when (e is IOException or HttpRequestException)
        {
            body = "";
        }
        var status = (int)response.StatusCode;
        try
        {
            using var doc = JsonDocument.Parse(body);
            if (doc.RootElement.ValueKind == JsonValueKind.Object &&
                doc.RootElement.TryGetProperty("error", out var error) && error.ValueKind == JsonValueKind.Object &&
                error.TryGetProperty("code", out var code) && code.ValueKind == JsonValueKind.String && code.GetString() is { Length: > 0 } codeText)
            {
                var message = error.TryGetProperty("message", out var m) && m.ValueKind == JsonValueKind.String ? m.GetString() ?? "" : "";
                return new RelhubException(codeText, message, status);
            }
        }
        catch (JsonException)
        {
        }
        var text = body.Trim();
        if (text.Length > 200)
        {
            text = text[..200];
        }
        var reason = $"{status} {response.ReasonPhrase}".Trim();
        return new RelhubException(ErrorCodes.FromStatus(response.StatusCode), text.Length == 0 ? reason : reason + ": " + text, status);
    }

    private static async Task<string> ReadBoundedAsync(HttpResponseMessage response, int limit, bool truncate, CancellationToken ct)
    {
        await using var stream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var buffer = new MemoryStream();
        var chunk = new byte[16 << 10];
        int read;
        while ((read = await stream.ReadAsync(chunk, ct).ConfigureAwait(false)) > 0)
        {
            if (buffer.Length + read > limit)
            {
                if (!truncate)
                {
                    throw new RelhubException(ErrorCodes.Internal, "the answer is larger than " + limit + " bytes");
                }
                buffer.Write(chunk, 0, (int)(limit - buffer.Length));
                break;
            }
            buffer.Write(chunk, 0, read);
        }
        return Encoding.UTF8.GetString(buffer.GetBuffer(), 0, (int)buffer.Length);
    }

    private static T Decode<T>(string body)
    {
        try
        {
            return JsonSerializer.Deserialize<T>(body, Json.Options) ?? throw new JsonException("null");
        }
        catch (JsonException e)
        {
            throw new RelhubException(ErrorCodes.Internal, "unreadable answer: " + e.Message);
        }
    }

    private async Task<T> GetJsonAsync<T>(string path, IEnumerable<KeyValuePair<string, string>>? query, CancellationToken ct)
        => await SendJsonAsync<T>(HttpMethod.Get, path, query, null, ct).ConfigureAwait(false);

    /// <summary>Sends <paramref name="body"/> as JSON (if any) and decodes a JSON answer into <typeparamref name="T"/>.</summary>
    private async Task<T> SendJsonAsync<T>(HttpMethod method, string path, IEnumerable<KeyValuePair<string, string>>? query, object? body, CancellationToken ct)
    {
        using var request = NewRequest(method, path, query);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        if (body is not null)
        {
            request.Content = new StringContent(JsonSerializer.Serialize(body, body.GetType(), Json.Options), Encoding.UTF8, "application/json");
        }
        using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await ApiErrorAsync(response, ct).ConfigureAwait(false);
        }
        return Decode<T>(await ReadBoundedAsync(response, 32 << 20, truncate: false, ct).ConfigureAwait(false));
    }

    /// <summary>Like <see cref="SendJsonAsync{T}"/> for calls whose answer has no body that matters.</summary>
    private async Task SendAsync(HttpMethod method, string path, object? body, CancellationToken ct)
    {
        using var request = NewRequest(method, path);
        if (body is not null)
        {
            request.Content = new StringContent(JsonSerializer.Serialize(body, body.GetType(), Json.Options), Encoding.UTF8, "application/json");
        }
        using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await ApiErrorAsync(response, ct).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Whether an error is worth another try: the network failed, or the server said it is busy. It looks at the error
    /// only; callers check their cancellation token inside the catch block, so a cancellation that arrives between two
    /// checks cannot slip through as a network error.
    /// </summary>
    private static bool IsRetryable(Exception e) => e switch
    {
        HttpStatusException h => (int)h.Status >= 500 || h.Status == HttpStatusCode.TooManyRequests,
        RelhubException r => r.Code == ErrorCodes.Unavailable,
        HttpRequestException or IOException or SocketException => true,
        OperationCanceledException => true, // the caller's token (re-checked by the caller) or a timeout of its own HttpClient
        _ => false,
    };

    /// <summary>Checks a manifest's shape and, when keys are pinned, its signature.</summary>
    private void VerifyManifest(Manifest? manifest)
    {
        if (manifest is null)
        {
            throw new RelhubException(ErrorCodes.InvalidArgument, "the server sent no manifest");
        }
        manifest.Validate();
        if (_keys.Length > 0)
        {
            manifest.Verify(_keys);
        }
    }

    /// <summary>Recomputes the verdict from the signed manifest: the booleans in the answer are not signed.</summary>
    private CheckResult Settle(CheckResult result, Target target, long have)
    {
        VerifyManifest(result.Manifest);
        var m = result.Manifest!;
        if (m.App != target.App || m.Platform != target.Platform || m.Channel != target.EffectiveChannel)
        {
            throw new RelhubException(ErrorCodes.InvalidArgument, $"the server answered with the manifest of {m.App}/{m.Platform}/{m.Channel}");
        }
        var update = m.VersionCode > have;
        return result with
        {
            CurrentVersionCode = have,
            UpdateAvailable = update,
            Mandatory = update && m.IsMandatoryFor(have),
            DownloadPath = m.DownloadPath,
        };
    }

    private static List<KeyValuePair<string, string>> CheckQuery(Target target, long have) => new()
    {
        new("platform", target.Platform),
        new("channel", target.EffectiveChannel),
        new("versionCode", Inv(have)),
    };

    // --- reading ---

    /// <summary>The server's name, API version and signing keys. Those keys are only as trustworthy as the connection: pin keys with <see cref="RelhubClientOptions.TrustedKeys"/> instead of fetching them at run time.</summary>
    public Task<ServerInfo> GetInfoAsync(CancellationToken ct = default) => GetJsonAsync<ServerInfo>("v1/info", null, ct);

    /// <summary>
    /// Asks whether a release newer than <paramref name="haveVersionCode"/> is offered. The returned manifest is verified;
    /// <see cref="CheckResult.UpdateAvailable"/> and <see cref="CheckResult.Mandatory"/> are derived from it.
    /// </summary>
    /// <param name="target">What to check.</param>
    /// <param name="haveVersionCode">The versionCode of the installed build (0 if unknown).</param>
    /// <param name="ct">Cancels the call.</param>
    /// <exception cref="RelhubException">not_found when nothing is published; invalid_argument when verification fails; and the other API errors.</exception>
    public async Task<CheckResult> CheckAsync(Target target, long haveVersionCode, CancellationToken ct = default)
    {
        var result = await GetJsonAsync<CheckResult>("v1/apps/" + Segment(target.App) + "/check", CheckQuery(target, haveVersionCode), ct).ConfigureAwait(false);
        return Settle(result, target, haveVersionCode);
    }

    /// <summary>
    /// Waits up to <paramref name="wait"/> (at most 50 seconds; zero means the maximum) for a release newer than
    /// <paramref name="haveVersionCode"/>. Returns null when the time ran out; call it again.
    /// </summary>
    public async Task<CheckResult?> WatchAsync(Target target, long haveVersionCode, TimeSpan wait, CancellationToken ct = default)
    {
        var query = CheckQuery(target, haveVersionCode);
        if (wait > TimeSpan.Zero)
        {
            query.Add(new("wait", wait.TotalSeconds.ToString("0.###", CultureInfo.InvariantCulture)));
        }
        using var request = NewRequest(HttpMethod.Get, "v1/apps/" + Segment(target.App) + "/watch", query);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NoContent)
        {
            return null;
        }
        if (!response.IsSuccessStatusCode)
        {
            throw await ApiErrorAsync(response, ct).ConfigureAwait(false);
        }
        var result = Settle(Decode<CheckResult>(await ReadBoundedAsync(response, 32 << 20, truncate: false, ct).ConfigureAwait(false)), target, haveVersionCode);
        return result.UpdateAvailable ? result : null;
    }

    /// <summary>
    /// Yields every release newer than the one already seen, the moment it is published; leave the loop with <c>break</c>
    /// or by cancelling. Network failures and "busy" answers are retried with a growing pause; protocol errors (unknown app,
    /// failed verification) end the loop by throwing.
    /// </summary>
    public async IAsyncEnumerable<CheckResult> WatchLoopAsync(Target target, long haveVersionCode, [EnumeratorCancellation] CancellationToken ct = default)
    {
        var pause = _pauseMin;
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            CheckResult? result;
            try
            {
                result = await WatchAsync(target, haveVersionCode, TimeSpan.FromSeconds(45), ct).ConfigureAwait(false);
            }
            catch (Exception e) when (IsRetryable(e))
            {
                ct.ThrowIfCancellationRequested(); // cancelled while the network happened to fail: the cancellation is the news
                await Task.Delay(pause, ct).ConfigureAwait(false);
                pause = TimeSpan.FromTicks(Math.Min(pause.Ticks * 2, _pauseMax.Ticks));
                continue;
            }
            pause = _pauseMin;
            if (result is null)
            {
                continue;
            }
            haveVersionCode = result.Manifest!.VersionCode;
            yield return result;
        }
    }

    /// <summary>The verified manifest a channel currently offers. It does not count as an update check in the statistics.</summary>
    public async Task<Manifest> GetLatestAsync(Target target, CancellationToken ct = default)
    {
        var manifest = await GetJsonAsync<Manifest>("v1/apps/" + Segment(target.App) + "/" + Segment(target.Platform) + "/latest",
            new[] { new KeyValuePair<string, string>("channel", target.EffectiveChannel) }, ct).ConfigureAwait(false);
        VerifyManifest(manifest);
        if (manifest.App != target.App || manifest.Platform != target.Platform || manifest.Channel != target.EffectiveChannel)
        {
            throw new RelhubException(ErrorCodes.InvalidArgument, $"the server answered with the manifest of {manifest.App}/{manifest.Platform}/{manifest.Channel}");
        }
        return manifest;
    }

    /// <summary>The registered apps and what each platform offers per channel.</summary>
    public async Task<IReadOnlyList<App>> GetAppsAsync(CancellationToken ct = default)
        => (await GetJsonAsync<AppList>("v1/apps", null, ct).ConfigureAwait(false)).Apps;

    public Task<App> GetAppAsync(string app, CancellationToken ct = default) => GetJsonAsync<App>("v1/apps/" + Segment(app), null, ct);

    /// <summary>A platform's releases, newest first. Pass the returned <see cref="ReleasePage.Next"/> as <paramref name="before"/> for the next page.</summary>
    public Task<ReleasePage> ListReleasesAsync(string app, string platform, int limit = 0, long before = 0, bool includeYanked = false, CancellationToken ct = default)
    {
        var query = new List<KeyValuePair<string, string>>();
        if (limit > 0)
        {
            query.Add(new("limit", limit.ToString(CultureInfo.InvariantCulture)));
        }
        if (before > 0)
        {
            query.Add(new("before", Inv(before)));
        }
        if (includeYanked)
        {
            query.Add(new("includeYanked", "1"));
        }
        return GetJsonAsync<ReleasePage>("v1/apps/" + Segment(app) + "/" + Segment(platform) + "/releases", query, ct);
    }

    // --- JSON-RPC ---

    /// <summary>
    /// Calls a JSON-RPC method (<c>rpc.discover</c> lists them) and decodes the result. Failures throw <see cref="RelhubException"/>
    /// with the same codes as REST. This returns what the server said: it neither verifies manifests nor recomputes the
    /// verdict of an update check, so use <see cref="CheckAsync"/> and friends for the update flow.
    /// </summary>
    public async Task<TResult?> CallAsync<TResult>(string method, object? parameters = null, CancellationToken ct = default)
    {
        var request = new Dictionary<string, object?>
        {
            ["jsonrpc"] = "2.0",
            ["id"] = Interlocked.Increment(ref _rpcId),
            ["method"] = method,
        };
        if (parameters is not null)
        {
            request["params"] = parameters;
        }
        var reply = await SendJsonAsync<JsonElement>(HttpMethod.Post, "v1/rpc", null, request, ct).ConfigureAwait(false);
        if (reply.ValueKind == JsonValueKind.Object && reply.TryGetProperty("error", out var error) && error.ValueKind == JsonValueKind.Object)
        {
            string? code = null;
            if (error.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Object &&
                data.TryGetProperty("code", out var dataCode) && dataCode.ValueKind == JsonValueKind.String)
            {
                code = dataCode.GetString();
            }
            if (string.IsNullOrEmpty(code))
            {
                var numeric = error.TryGetProperty("code", out var n) && n.TryGetInt32(out var value) ? value : 0;
                code = numeric is -32602 or -32600 or -32601 or -32700 ? ErrorCodes.InvalidArgument : ErrorCodes.Internal;
            }
            var text = error.TryGetProperty("message", out var message) && message.ValueKind == JsonValueKind.String ? message.GetString() ?? "" : "";
            throw new RelhubException(code!, text);
        }
        if (reply.ValueKind != JsonValueKind.Object || !reply.TryGetProperty("result", out var result) || result.ValueKind == JsonValueKind.Null)
        {
            return default;
        }
        try
        {
            return result.Deserialize<TResult>(Json.Options);
        }
        catch (JsonException e)
        {
            throw new RelhubException(ErrorCodes.Internal, "unreadable answer: " + e.Message);
        }
    }
}
