using System;
using System.Collections.Generic;
using System.Net.Http;

namespace Relhub;

/// <summary>Names what to update: an app on a platform and a channel (default "stable").</summary>
/// <param name="App">The app id, for example "nightdesk".</param>
/// <param name="Platform">The platform, for example "android" or "win-x64".</param>
/// <param name="Channel">The channel; null or empty means "stable".</param>
public readonly record struct Target(string App, string Platform, string? Channel = null)
{
    /// <summary>The channel with the default applied.</summary>
    public string EffectiveChannel => string.IsNullOrEmpty(Channel) ? "stable" : Channel;
}

/// <summary>Settings of a <see cref="RelhubClient"/>.</summary>
public sealed class RelhubClientOptions
{
    /// <summary>The bearer token for calls that change things (publish, promote, yank, manage). Leave it out in apps that only update.</summary>
    public string? Token { get; set; }

    /// <summary>
    /// The pinned signing keys (raw 32-byte Ed25519 public keys). When there are any, every manifest the client
    /// hands out has been verified against them. Without keys only the manifest's shape and the package checksum
    /// are checked, which protects against corruption but not against a server that is not yours. Several keys
    /// are allowed, for the time of a key rotation.
    /// </summary>
    public IList<byte[]> TrustedKeys { get; } = new List<byte[]>();

    /// <summary>
    /// Replaces the HTTP client (proxy, TLS roots, handler). The client does not dispose it. Do not give it a short
    /// <see cref="HttpClient.Timeout"/>: downloads and long polls outlive any fixed value; use the cancellation tokens.
    /// </summary>
    public HttpClient? HttpClient { get; set; }

    /// <summary>The User-Agent header; "AppName/1.2.3" is helpful in the server's log.</summary>
    public string UserAgent { get; set; } = "relhub-csharp/1";

    /// <summary>How long <see cref="RelhubClient.WatchLoopAsync"/> first waits after a network error; it doubles up to <see cref="RetryPauseMax"/>.</summary>
    public TimeSpan RetryPauseMin { get; set; } = TimeSpan.FromSeconds(1);

    public TimeSpan RetryPauseMax { get; set; } = TimeSpan.FromMinutes(1);

    /// <summary>Adds a pinned key given as base64 (the line <c>relhub keys</c> prints).</summary>
    public RelhubClientOptions TrustKey(string base64PublicKey)
    {
        TrustedKeys.Add(RelhubKeys.Parse(base64PublicKey));
        return this;
    }
}

/// <summary>Tunes <see cref="RelhubClient.DownloadAsync"/>. The defaults are fine.</summary>
public sealed class DownloadOptions
{
    /// <summary>Called after every chunk with the bytes on disk and the total; a resumed download starts above zero. It runs on the downloading thread, so marshal to the UI yourself (or pass <c>new Progress&lt;T&gt;</c>'s Report).</summary>
    public Action<long, long>? Progress { get; set; }

    /// <summary>How many times a download interrupted by a network error or a 5xx answer continues from where it stopped. 0 means the default (3), a negative number means none.</summary>
    public int Retries { get; set; }

    /// <summary>The pause before the first retry, doubling after that. Default 1 second.</summary>
    public TimeSpan RetryWait { get; set; } = TimeSpan.FromSeconds(1);
}
