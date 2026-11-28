using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub;

/// <summary>A release to upload. Set <see cref="Path"/>, or <see cref="Content"/> with <see cref="FileName"/>.</summary>
public sealed class PublishRequest
{
    public string App { get; set; } = "";

    public string Platform { get; set; } = "";

    /// <summary>Must be higher than every versionCode ever published on this platform. For Android it must equal the APK's versionCode.</summary>
    public long VersionCode { get; set; }

    /// <summary>Shown to people, for example "1.4.0".</summary>
    public string VersionName { get; set; } = "";

    public string? Notes { get; set; }

    /// <summary>The channel the release goes live on; null or empty means "stable".</summary>
    public string? Channel { get; set; }

    /// <summary>Uploads the release without offering it anywhere (promote it later).</summary>
    public bool NoChannel { get; set; }

    /// <summary>Greater than 0 sets the channel's minimum: older apps must update.</summary>
    public long MinVersionCode { get; set; }

    /// <summary>Makes this release the minimum: every older app must update.</summary>
    public bool Force { get; set; }

    /// <summary>The package on disk. Its SHA-256 is computed and sent along, so the server verifies the transfer.</summary>
    public string? Path { get; set; }

    /// <summary>The alternative to <see cref="Path"/> for packages that are not files. The stream is read to its end and not disposed.</summary>
    public Stream? Content { get; set; }

    /// <summary>The name of <see cref="Content"/>; the base name of <see cref="Path"/> is used for a file.</summary>
    public string? FileName { get; set; }

    /// <summary>The name the package is stored and downloaded under; default is the uploaded name.</summary>
    public string? StoredName { get; set; }

    /// <summary>The expected digest (lowercase hex). Computed from <see cref="Path"/> when empty.</summary>
    public string? Sha256 { get; set; }

    /// <summary>Reports the bytes of the package sent so far.</summary>
    public Action<long>? Progress { get; set; }

    /// <summary>Turns off the cheap checks made before the upload starts.</summary>
    public bool SkipPreflight { get; set; }
}

public sealed partial class RelhubClient
{
    /// <summary>
    /// Uploads a release (needs a token that may publish to the app). The package is streamed from disk, never held in memory.
    /// Rejections that can be known in advance (token, unknown app, versionCode not higher) are reported before the upload starts.
    /// </summary>
    /// <exception cref="RelhubException">conflict when the versionCode is not higher; unauthorized/forbidden for the token; too_large; and the other API errors.</exception>
    public async Task<PublishResult> PublishAsync(PublishRequest request, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        Stream? opened = null;
        try
        {
            Stream source;
            string name;
            var digest = request.Sha256;
            if (!string.IsNullOrEmpty(request.Path))
            {
                opened = new FileStream(request.Path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true);
                source = opened;
                name = System.IO.Path.GetFileName(request.Path);
                if (string.IsNullOrEmpty(digest))
                {
                    digest = Convert.ToHexString(await SHA256.HashDataAsync(opened, ct).ConfigureAwait(false)).ToLowerInvariant();
                    opened.Position = 0;
                }
            }
            else if (request.Content is not null)
            {
                source = request.Content;
                name = string.IsNullOrEmpty(request.FileName) ? "package.bin" : request.FileName;
            }
            else
            {
                throw new ArgumentException("PublishAsync needs Path or Content", nameof(request));
            }

            if (!request.SkipPreflight)
            {
                await PreflightAsync(request, ct).ConfigureAwait(false);
            }

            // Fields first, the package last: the server can refuse a stale versionCode before the transfer.
            using var form = new MultipartFormDataContent("relhub-" + Guid.NewGuid().ToString("N"));
            void Field(string key, string value) => form.Add(new StringContent(value, Encoding.UTF8), key);
            Field("versionCode", request.VersionCode.ToString(CultureInfo.InvariantCulture));
            Field("versionName", request.VersionName);
            if (!string.IsNullOrEmpty(request.Notes))
            {
                Field("notes", request.Notes);
            }
            if (request.NoChannel)
            {
                Field("channel", "");
            }
            else if (!string.IsNullOrEmpty(request.Channel))
            {
                Field("channel", request.Channel);
            }
            if (request.MinVersionCode > 0)
            {
                Field("minVersionCode", request.MinVersionCode.ToString(CultureInfo.InvariantCulture));
            }
            if (request.Force)
            {
                Field("force", "true");
            }
            if (!string.IsNullOrEmpty(digest))
            {
                Field("sha256", digest);
            }
            if (!string.IsNullOrEmpty(request.StoredName))
            {
                Field("fileName", request.StoredName);
            }
            var file = new StreamContent(new ProgressStream(source, request.Progress));
            file.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
            form.Add(file, "file", name);

            using var http = NewRequest(HttpMethod.Post, "v1/apps/" + Segment(request.App) + "/" + Segment(request.Platform) + "/releases");
            http.Content = form;
            http.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            // Let the server refuse (bad token, wrong app) before the package is sent.
            http.Headers.ExpectContinue = true;
            HttpResponseMessage response;
            try
            {
                response = await _http.SendAsync(http, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            }
            catch (Exception e) when (e is HttpRequestException or IOException && !ct.IsCancellationRequested)
            {
                // A server that turns an upload away midway often drops the connection before the client can read why.
                // Ask the cheap questions again: a clear answer (versionCode taken, token refused) beats "broken pipe".
                var reason = await ExplainFailureAsync(request, ct).ConfigureAwait(false);
                if (reason is not null)
                {
                    throw reason;
                }
                throw;
            }
            using var answered = response;
            if (!response.IsSuccessStatusCode)
            {
                throw await ApiErrorAsync(response, ct).ConfigureAwait(false);
            }
            var result = Decode<PublishResult>(await ReadBoundedAsync(response, 32 << 20, truncate: false, ct).ConfigureAwait(false));
            if (result.Manifest is not null)
            {
                VerifyManifest(result.Manifest);
            }
            return result;
        }
        finally
        {
            if (opened is not null)
            {
                await opened.DisposeAsync().ConfigureAwait(false);
            }
        }
    }

    /// <summary>Reports a rejected upload before the package is sent: a transfer the server turns away midway often surfaces as a reset connection instead of the reason.</summary>
    private async Task PreflightAsync(PublishRequest request, CancellationToken ct)
    {
        await GetStatsAsync(request.App, ct).ConfigureAwait(false); // needs a token that may touch the app
        try
        {
            var page = await ListReleasesAsync(request.App, request.Platform, 1, 0, true, ct).ConfigureAwait(false);
            if (page.Releases.Count > 0 && request.VersionCode <= page.Releases[0].VersionCode)
            {
                throw new RelhubException(ErrorCodes.Conflict, $"versionCode {request.VersionCode} is not higher than the published {page.Releases[0].VersionCode}");
            }
        }
        catch (RelhubException e) when (e.Code == ErrorCodes.NotFound)
        {
            await GetAppAsync(request.App, ct).ConfigureAwait(false); // throws when the app itself does not exist; otherwise this is the first release of the platform
        }
    }

    /// <summary>The API error behind a transport failure during an upload, or null when the questions give no answer (the server really is unreachable).</summary>
    private async Task<RelhubException?> ExplainFailureAsync(PublishRequest request, CancellationToken ct)
    {
        try
        {
            await PreflightAsync(request, ct).ConfigureAwait(false);
        }
        catch (RelhubException reason)
        {
            return reason;
        }
        catch (Exception e) when (e is HttpRequestException or IOException or OperationCanceledException)
        {
        }
        return null;
    }

    /// <summary>A read-only view of a stream that reports how much was read.</summary>
    private sealed class ProgressStream : Stream
    {
        private readonly Stream _inner;
        private readonly Action<long>? _progress;
        private readonly long _start;
        private long _counted;

        public ProgressStream(Stream inner, Action<long>? progress)
        {
            _inner = inner;
            _progress = progress;
            _start = inner.CanSeek ? inner.Position : 0;
        }

        public override bool CanRead => true;

        public override bool CanSeek => _inner.CanSeek;

        public override bool CanWrite => false;

        public override long Length => _inner.Length;

        public override long Position
        {
            get => _inner.Position;
            set => _inner.Position = value;
        }

        private void Report(int read)
        {
            if (read <= 0 || _progress is null)
            {
                return;
            }
            // Seekable streams report their position (a rewind makes it go back); others count.
            _counted = _inner.CanSeek ? _inner.Position - _start : _counted + read;
            _progress(_counted);
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            var read = _inner.Read(buffer, offset, count);
            Report(read);
            return read;
        }

        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            var read = await _inner.ReadAsync(buffer, cancellationToken).ConfigureAwait(false);
            Report(read);
            return read;
        }

        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
            => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

        public override long Seek(long offset, SeekOrigin origin) => _inner.Seek(offset, origin);

        public override void Flush()
        {
        }

        public override void SetLength(long value) => throw new NotSupportedException();

        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }
}
