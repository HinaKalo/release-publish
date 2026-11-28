using System;
using System.Collections.Generic;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Text.Json.Serialization;

namespace Relhub;

/// <summary>Identifier rules shared by the server and every client. They use \z, not $: in .NET `$` also matches before a trailing newline.</summary>
public static class Identifiers
{
    private const RegexOptions Options = RegexOptions.CultureInvariant;

    private static readonly Regex AppId = new(@"\A[a-z][a-z0-9-]{1,31}\z", Options);
    private static readonly Regex PlatformName = new(@"\A[a-z0-9][a-z0-9_-]{0,23}\z", Options);
    private static readonly Regex ChannelName = new(@"\A[a-z][a-z0-9-]{0,15}\z", Options);
    private static readonly Regex FileName = new(@"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z", Options);
    private static readonly Regex Sha256Hex = new(@"\A[0-9a-f]{64}\z", Options);
    private static readonly Regex SemVer = new(@"\A([0-9]{1,3})\.([0-9]{1,2})\.([0-9]{1,2})\z", Options);
    private static readonly Regex Rfc3339 = new(@"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})\z", Options);

    public static bool IsAppId(string? s) => s is not null && AppId.IsMatch(s);

    public static bool IsPlatform(string? s) => s is not null && PlatformName.IsMatch(s);

    public static bool IsChannel(string? s) => s is not null && ChannelName.IsMatch(s);

    public static bool IsFileName(string? s) => s is not null && FileName.IsMatch(s) && !s.Contains("..", StringComparison.Ordinal);

    public static bool IsSha256(string? s) => s is not null && Sha256Hex.IsMatch(s);

    internal static bool IsTimestamp(string? s) =>
        s is not null && s.Length <= 64 && Rfc3339.IsMatch(s) &&
        DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.None, out _);

    /// <summary>A version name can be shown: 1 to 64 bytes of UTF-8, no control characters.</summary>
    public static bool IsVersionName(string? s)
    {
        if (string.IsNullOrEmpty(s) || Encoding.UTF8.GetByteCount(s) > 64)
        {
            return false;
        }
        foreach (var c in s)
        {
            if (char.IsControl(c))
            {
                return false;
            }
        }
        return true;
    }

    /// <summary>Derives a versionCode from "MAJOR.MINOR.PATCH" as major*10000 + minor*100 + patch (1.6.1 gives 10601).</summary>
    public static long VersionCodeFromName(string name)
    {
        var m = SemVer.Match(name);
        if (!m.Success)
        {
            throw new FormatException($"\"{name}\" is not MAJOR.MINOR.PATCH");
        }
        var code = long.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture) * 10000
            + long.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture) * 100
            + long.Parse(m.Groups[3].Value, CultureInfo.InvariantCulture);
        return code >= 1 ? code : throw new FormatException($"\"{name}\" gives versionCode 0");
    }
}

/// <summary>Public key helpers. Keys are the raw 32 bytes of an Ed25519 public key.</summary>
public static class RelhubKeys
{
    /// <summary>Decodes a base64 Ed25519 public key as printed by <c>relhub keys</c>.</summary>
    public static byte[] Parse(string base64)
    {
        try
        {
            var key = Convert.FromBase64String(base64.Trim());
            if (key.Length == Ed25519.PublicKeySize)
            {
                return key;
            }
        }
        catch (FormatException)
        {
        }
        throw new FormatException("not a base64 Ed25519 public key");
    }

    /// <summary>The short id of a key (the first 8 bytes of its SHA-256, hex), as in a manifest's keyId.</summary>
    public static string KeyId(byte[] publicKey) => Convert.ToHexString(SHA256.HashData(publicKey).AsSpan(0, 8)).ToLowerInvariant();
}

/// <summary>
/// What a client receives and verifies: one release as offered on one channel plus the channel's minimum
/// version, signed by the server. Everything but KeyId and Signature is covered by the signature (the
/// notes through their hash).
/// </summary>
public sealed record Manifest
{
    private const string SignaturePrefix = "relhub-release-v1";
    private const long MaxPackageBytes = 16L << 30;
    private const int MaxNotesBytes = 8192;

    [JsonPropertyName("app")] public string App { get; init; } = "";
    [JsonPropertyName("platform")] public string Platform { get; init; } = "";
    [JsonPropertyName("channel")] public string Channel { get; init; } = "";
    [JsonPropertyName("versionCode")] public long VersionCode { get; init; }
    [JsonPropertyName("versionName")] public string VersionName { get; init; } = "";
    [JsonPropertyName("file")] public string File { get; init; } = "";
    [JsonPropertyName("size")] public long Size { get; init; }
    [JsonPropertyName("sha256")] public string Sha256 { get; init; } = "";
    [JsonPropertyName("minVersionCode")] public long MinVersionCode { get; init; }
    [JsonPropertyName("notes")] public string Notes { get; init; } = "";
    [JsonPropertyName("publishedAt")] public string PublishedAt { get; init; } = "";
    [JsonPropertyName("keyId")] public string KeyId { get; init; } = "";
    [JsonPropertyName("signature")] public string Signature { get; init; } = "";

    /// <summary>The version-pinned download path, relative to the server's base URL.</summary>
    [JsonIgnore]
    public string DownloadPath => $"v1/apps/{App}/{Platform}/releases/{VersionCode.ToString(CultureInfo.InvariantCulture)}/download";

    /// <summary>Whether a client running <paramref name="currentVersionCode"/> has to update.</summary>
    public bool IsMandatoryFor(long currentVersionCode) => MinVersionCode > currentVersionCode;

    /// <summary>Checks the shape of the manifest (not its signature). Throws <see cref="RelhubException"/> (invalid_argument).</summary>
    public void Validate()
    {
        static RelhubException Bad(string message) => new(ErrorCodes.InvalidArgument, message);

        if (Channel.Length == 0)
        {
            throw Bad("manifest has no channel");
        }
        if (!Identifiers.IsAppId(App)) throw Bad($"bad app id \"{App}\"");
        if (!Identifiers.IsPlatform(Platform)) throw Bad($"bad platform \"{Platform}\"");
        if (!Identifiers.IsChannel(Channel)) throw Bad($"bad channel \"{Channel}\"");
        if (VersionCode < 1) throw Bad("versionCode must be positive");
        if (!Identifiers.IsVersionName(VersionName)) throw Bad("bad versionName");
        if (!Identifiers.IsFileName(File)) throw Bad($"bad file name \"{File}\"");
        if (Size < 1 || Size > MaxPackageBytes) throw Bad($"size {Size} out of range");
        if (!Identifiers.IsSha256(Sha256)) throw Bad("sha256 must be 64 lowercase hex characters");
        if (MinVersionCode < 0 || MinVersionCode > VersionCode) throw Bad("minVersionCode must be between 0 and versionCode");
        if (Encoding.UTF8.GetByteCount(Notes) > MaxNotesBytes) throw Bad($"notes longer than {MaxNotesBytes} bytes");
        if (!Identifiers.IsTimestamp(PublishedAt)) throw Bad("publishedAt is not RFC 3339");
    }

    /// <summary>The exact bytes that are signed: one key=value line each, UTF-8, every line ending in "\n".</summary>
    internal byte[] SigningPayload()
    {
        var notesHash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Notes))).ToLowerInvariant();
        var inv = CultureInfo.InvariantCulture;
        var sb = new StringBuilder();
        sb.Append(SignaturePrefix).Append('\n');
        sb.Append("app=").Append(App).Append('\n');
        sb.Append("platform=").Append(Platform).Append('\n');
        sb.Append("channel=").Append(Channel).Append('\n');
        sb.Append("versionCode=").Append(VersionCode.ToString(inv)).Append('\n');
        sb.Append("versionName=").Append(VersionName).Append('\n');
        sb.Append("file=").Append(File).Append('\n');
        sb.Append("size=").Append(Size.ToString(inv)).Append('\n');
        sb.Append("sha256=").Append(Sha256).Append('\n');
        sb.Append("minVersionCode=").Append(MinVersionCode.ToString(inv)).Append('\n');
        sb.Append("publishedAt=").Append(PublishedAt).Append('\n');
        sb.Append("notesSha256=").Append(notesHash).Append('\n');
        return Encoding.UTF8.GetBytes(sb.ToString());
    }

    /// <summary>Checks the shape and requires a valid signature from any of <paramref name="trustedKeys"/>.</summary>
    public void Verify(IEnumerable<byte[]> trustedKeys)
    {
        Validate();
        byte[] signature;
        try
        {
            signature = Convert.FromBase64String(Signature);
        }
        catch (FormatException)
        {
            throw new RelhubException(ErrorCodes.InvalidArgument, "malformed signature");
        }
        if (signature.Length != Ed25519.SignatureSize)
        {
            throw new RelhubException(ErrorCodes.InvalidArgument, "malformed signature");
        }
        var payload = SigningPayload();
        foreach (var key in trustedKeys)
        {
            if (Ed25519.Verify(key, payload, signature))
            {
                return;
            }
        }
        throw new RelhubException(ErrorCodes.InvalidArgument, "signature is not from a trusted release key");
    }
}
