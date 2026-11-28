using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;

namespace Relhub;

public sealed partial class RelhubClient
{
    /// <summary>
    /// Fetches the package of a manifest to <paramref name="destination"/>. It verifies the manifest first, resumes a
    /// leftover <c>destination + ".part"</c> from an earlier attempt, checks size and SHA-256 at the end and only then
    /// moves the file into place, so the destination is either absent/old or complete and verified. A package already
    /// at the destination that matches the manifest is left alone. The destination's directory must exist.
    /// </summary>
    /// <exception cref="ChecksumException">The package does not match the manifest; the partial file was deleted.</exception>
    /// <exception cref="RelhubException">The server refused (for example not_found for a withdrawn release).</exception>
    public async Task DownloadAsync(Manifest manifest, string destination, DownloadOptions? options = null, CancellationToken ct = default)
    {
        VerifyManifest(manifest);
        options ??= new DownloadOptions();
        var retries = options.Retries == 0 ? 3 : options.Retries;
        var wait = options.RetryWait > TimeSpan.Zero ? options.RetryWait : TimeSpan.FromSeconds(1);

        if (await FileMatchesAsync(destination, manifest, ct).ConfigureAwait(false))
        {
            options.Progress?.Invoke(manifest.Size, manifest.Size);
            return;
        }

        var part = destination + ".part";
        int attempt = 0, restarts = 0;
        while (true)
        {
            try
            {
                await FetchAsync(manifest, part, options.Progress, ct).ConfigureAwait(false);
                break;
            }
            catch (RestartDownloadException) when (restarts < 2)
            {
                restarts++;
            }
            catch (Exception e) when (attempt < retries && IsRetryable(e))
            {
                ct.ThrowIfCancellationRequested();
                attempt++;
                await Task.Delay(wait, ct).ConfigureAwait(false);
                wait += wait;
            }
        }

        if (!await FileMatchesAsync(part, manifest, ct).ConfigureAwait(false))
        {
            TryDelete(part);
            throw new ChecksumException($"the downloaded package does not match its manifest ({manifest.File}: expected {manifest.Size} bytes, SHA-256 {manifest.Sha256})");
        }
        File.Move(part, destination, overwrite: true);
    }

    private async Task FetchAsync(Manifest manifest, string part, Action<long, long>? progress, CancellationToken ct)
    {
        long offset = File.Exists(part) ? new FileInfo(part).Length : 0;
        if (offset > manifest.Size)
        {
            offset = 0;
        }
        if (offset == manifest.Size)
        {
            return; // everything is there; the caller verifies it
        }

        using var request = NewRequest(HttpMethod.Get, manifest.DownloadPath);
        if (offset > 0)
        {
            request.Headers.Range = new RangeHeaderValue(offset, null);
            request.Headers.IfRange = new RangeConditionHeaderValue(new EntityTagHeaderValue("\"" + manifest.Sha256 + "\""));
        }
        using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);

        FileMode mode;
        if (response.StatusCode == HttpStatusCode.PartialContent && offset > 0 && response.Content.Headers.ContentRange?.From == offset)
        {
            mode = FileMode.Append;
        }
        else if (response.StatusCode == HttpStatusCode.OK)
        {
            mode = FileMode.Create; // from the start: either a fresh download or the file changed under us
            offset = 0;
        }
        else if (response.StatusCode is HttpStatusCode.RequestedRangeNotSatisfiable or HttpStatusCode.PartialContent)
        {
            TryDelete(part);
            throw new RestartDownloadException();
        }
        else if ((int)response.StatusCode >= 500 || response.StatusCode == HttpStatusCode.TooManyRequests || response.IsSuccessStatusCode)
        {
            throw new HttpStatusException(response.StatusCode); // worth another try
        }
        else
        {
            throw await ApiErrorAsync(response, ct).ConfigureAwait(false);
        }

        // The server names the build it is sending; refuse another one early.
        if (response.Headers.TryGetValues("X-Content-SHA256", out var announced))
        {
            foreach (var value in announced)
            {
                if (value.Length > 0 && value != manifest.Sha256)
                {
                    throw new ChecksumException($"the server offers a different build ({value})");
                }
            }
        }

        await using var source = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        await using var target = new FileStream(part, mode, FileAccess.Write, FileShare.None, 1 << 16, useAsync: true);
        var buffer = new byte[1 << 16];
        var done = offset;
        int read;
        while ((read = await source.ReadAsync(buffer, ct).ConfigureAwait(false)) > 0)
        {
            await target.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
            done += read;
            progress?.Invoke(done, manifest.Size);
        }
        await target.FlushAsync(ct).ConfigureAwait(false);
        if (done < manifest.Size)
        {
            throw new IOException("the connection ended before the package was complete");
        }
    }

    /// <summary>Whether the file exists and its size and SHA-256 are the manifest's.</summary>
    private static async Task<bool> FileMatchesAsync(string path, Manifest manifest, CancellationToken ct)
    {
        FileStream stream;
        try
        {
            stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true);
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            return false;
        }
        await using (stream.ConfigureAwait(false))
        {
            if (stream.Length != manifest.Size)
            {
                return false;
            }
            var hash = await SHA256.HashDataAsync(stream, ct).ConfigureAwait(false);
            return Convert.ToHexString(hash).ToLowerInvariant() == manifest.Sha256;
        }
    }

    private static void TryDelete(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
        }
    }
}
