using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Relhub;

// The request and response bodies of the REST API and the params/results of the JSON-RPC methods.
// Unknown fields in an answer are ignored, so a newer server does not break an older app.

/// <summary>One trusted release-signing public key, as the server lists it.</summary>
public sealed record KeyInfo
{
    [JsonPropertyName("keyId")] public string KeyId { get; init; } = "";
    [JsonPropertyName("publicKey")] public string PublicKey { get; init; } = "";
    [JsonPropertyName("active")] public bool Active { get; init; }
}

/// <summary>The answer of <c>GET /v1/info</c>.</summary>
public sealed record ServerInfo
{
    [JsonPropertyName("name")] public string Name { get; init; } = "";
    [JsonPropertyName("apiVersion")] public int ApiVersion { get; init; }
    [JsonPropertyName("keys")] public List<KeyInfo> Keys { get; init; } = new();
    [JsonPropertyName("time")] public string Time { get; init; } = "";
}

/// <summary>What a channel currently offers, without the signature.</summary>
public sealed record ChannelInfo
{
    [JsonPropertyName("versionCode")] public long VersionCode { get; init; }
    [JsonPropertyName("versionName")] public string VersionName { get; init; } = "";
    [JsonPropertyName("size")] public long Size { get; init; }
    [JsonPropertyName("sha256")] public string Sha256 { get; init; } = "";
    [JsonPropertyName("minVersionCode")] public long MinVersionCode { get; init; }
    [JsonPropertyName("publishedAt")] public string PublishedAt { get; init; } = "";
    [JsonPropertyName("notes")] public string Notes { get; init; } = "";
}

/// <summary>What a platform offers per channel.</summary>
public sealed record PlatformInfo
{
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("channels")] public Dictionary<string, ChannelInfo> Channels { get; init; } = new();
}

/// <summary>A registered application.</summary>
public sealed record App
{
    [JsonPropertyName("id")] public string Id { get; init; } = "";
    [JsonPropertyName("name")] public string Name { get; init; } = "";
    [JsonPropertyName("description")] public string Description { get; init; } = "";
    [JsonPropertyName("createdAt")] public string CreatedAt { get; init; } = "";
    [JsonPropertyName("platforms")] public List<PlatformInfo> Platforms { get; init; } = new();
}

/// <summary>One published package of one app on one platform. Its file never changes; only the yank flag can.</summary>
public sealed record Release
{
    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("versionCode")] public long VersionCode { get; init; }
    [JsonPropertyName("versionName")] public string VersionName { get; init; } = "";
    [JsonPropertyName("file")] public string File { get; init; } = "";
    [JsonPropertyName("size")] public long Size { get; init; }
    [JsonPropertyName("sha256")] public string Sha256 { get; init; } = "";
    [JsonPropertyName("notes")] public string Notes { get; init; } = "";
    [JsonPropertyName("publishedAt")] public string PublishedAt { get; init; } = "";
    [JsonPropertyName("yanked")] public bool Yanked { get; init; }
    [JsonPropertyName("yankReason")] public string YankReason { get; init; } = "";
}

/// <summary>One page of <see cref="Release"/> records, newest first.</summary>
public sealed record ReleasePage
{
    [JsonPropertyName("releases")] public List<Release> Releases { get; init; } = new();

    /// <summary>Pass as <c>before</c> for the next page; 0 means the end.</summary>
    [JsonPropertyName("next")] public long Next { get; init; }
}

/// <summary>
/// The answer to a check or to a watch that fired. <see cref="UpdateAvailable"/> and <see cref="Mandatory"/>
/// are recomputed by the client from the verified <see cref="Manifest"/>: the server's own booleans are not signed.
/// </summary>
public sealed record CheckResult
{
    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("channel")] public string Channel { get; init; } = "";
    [JsonPropertyName("currentVersionCode")] public long CurrentVersionCode { get; init; }
    [JsonPropertyName("updateAvailable")] public bool UpdateAvailable { get; init; }
    [JsonPropertyName("mandatory")] public bool Mandatory { get; init; }
    [JsonPropertyName("manifest")] public Manifest? Manifest { get; init; }
    [JsonPropertyName("downloadPath")] public string DownloadPath { get; init; } = "";
    [JsonPropertyName("downloadUrl")] public string DownloadUrl { get; init; } = "";
}

/// <summary>The answer to a publish. <see cref="Manifest"/> is null when the release was only uploaded (no channel).</summary>
public sealed record PublishResult
{
    [JsonPropertyName("release")] public Release Release { get; init; } = new();
    [JsonPropertyName("manifest")] public Manifest? Manifest { get; init; }
}

/// <summary>Parameters of the JSON-RPC methods <c>update.check</c> and, with <c>waitSeconds</c>, <c>update.wait</c>.</summary>
public sealed record CheckParams
{
    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("channel")] public string? Channel { get; init; }
    [JsonPropertyName("versionCode")] public long VersionCode { get; init; }
    [JsonPropertyName("waitSeconds")] public double? WaitSeconds { get; init; }
}

public sealed record CreateAppParams
{
    [JsonPropertyName("id")] public string Id { get; init; } = "";
    [JsonPropertyName("name")] public string Name { get; init; } = "";
    [JsonPropertyName("description")] public string? Description { get; init; }
}

/// <summary>Changes an app's display data; null fields stay as they are.</summary>
public sealed record UpdateAppParams
{
    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("name")] public string? Name { get; init; }
    [JsonPropertyName("description")] public string? Description { get; init; }
}

/// <summary>Points a channel at an existing release (also a lower one, to roll back).</summary>
public sealed record PromoteParams
{
    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("channel")] public string Channel { get; init; } = "";
    [JsonPropertyName("versionCode")] public long VersionCode { get; init; }

    /// <summary>Replaces the channel's minimum when set.</summary>
    [JsonPropertyName("minVersionCode")] public long? MinVersionCode { get; init; }

    /// <summary>Makes this release the minimum too.</summary>
    [JsonPropertyName("force")] public bool Force { get; init; }
}

public sealed record SetMinParams
{
    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("channel")] public string Channel { get; init; } = "";
    [JsonPropertyName("minVersionCode")] public long MinVersionCode { get; init; }
}

/// <summary>Withdraws (or restores) a release.</summary>
public sealed record YankParams
{
    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("versionCode")] public long VersionCode { get; init; }
    [JsonPropertyName("reason")] public string? Reason { get; init; }
}

public sealed record DownloadStat
{
    [JsonPropertyName("count")] public long Count { get; init; }
    [JsonPropertyName("last")] public string Last { get; init; } = "";
}

/// <summary>The counters of one app on one platform.</summary>
public sealed record PlatformStats
{
    /// <summary>Downloads by versionCode.</summary>
    [JsonPropertyName("downloads")] public Dictionary<long, DownloadStat> Downloads { get; init; } = new();

    /// <summary>Update checks by "channel/installedVersionCode": which versions are out there.</summary>
    [JsonPropertyName("checks")] public Dictionary<string, long> Checks { get; init; } = new();
}

/// <summary>The statistics, keyed app then platform.</summary>
public sealed record StatsResult
{
    [JsonPropertyName("apps")] public Dictionary<string, Dictionary<string, PlatformStats>> Apps { get; init; } = new();
}

/// <summary>Issues an API token. Admin tokens may do everything; otherwise the token may publish only to the listed apps.</summary>
public sealed record CreateTokenParams
{
    [JsonPropertyName("name")] public string Name { get; init; } = "";
    [JsonPropertyName("apps")] public List<string>? Apps { get; init; }
    [JsonPropertyName("admin")] public bool Admin { get; init; }
}

/// <summary>An issued token, never its secret.</summary>
public sealed record TokenInfo
{
    [JsonPropertyName("id")] public string Id { get; init; } = "";
    [JsonPropertyName("name")] public string Name { get; init; } = "";
    [JsonPropertyName("apps")] public List<string> Apps { get; init; } = new();
    [JsonPropertyName("admin")] public bool Admin { get; init; }
    [JsonPropertyName("createdAt")] public string CreatedAt { get; init; } = "";
}

/// <summary>A new token. The secret is in <see cref="Token"/>, and only here, once.</summary>
public sealed record CreateTokenResult
{
    [JsonPropertyName("token")] public string Token { get; init; } = "";
    [JsonPropertyName("info")] public TokenInfo Info { get; init; } = new();
}

/// <summary>One JSON-RPC method, as <c>rpc.discover</c> lists it.</summary>
public sealed record MethodInfo
{
    [JsonPropertyName("name")] public string Name { get; init; } = "";
    [JsonPropertyName("auth")] public string Auth { get; init; } = "";
    [JsonPropertyName("doc")] public string Doc { get; init; } = "";
    [JsonPropertyName("params")] public string Params { get; init; } = "";
}

internal sealed record AppList
{
    [JsonPropertyName("apps")] public List<App> Apps { get; init; } = new();
}

internal sealed record TokenList
{
    [JsonPropertyName("tokens")] public List<TokenInfo> Tokens { get; init; } = new();
}

internal static class Json
{
    public static readonly JsonSerializerOptions Options = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        PropertyNameCaseInsensitive = true,
    };
}
