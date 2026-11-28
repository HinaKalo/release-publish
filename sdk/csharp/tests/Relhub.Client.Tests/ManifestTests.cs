using System;
using System.Text;
using System.Text.Json;

namespace Relhub.Client.Tests;

public class ManifestTests
{
    private static readonly byte[] Key = Convert.FromBase64String(ManifestFixtures.PublicKey);

    public static Manifest SignedMain() => JsonSerializer.Deserialize<Manifest>(ManifestFixtures.Main, Json.Options)!;

    private static RelhubException Rejected(Action action)
    {
        var e = Assert.Throws<RelhubException>(action);
        Assert.Equal(ErrorCodes.InvalidArgument, e.Code);
        return e;
    }

    [Fact]
    public void ParsesTheManifestGoSigned()
    {
        var m = SignedMain();
        Assert.Equal("nightdesk", m.App);
        Assert.Equal("win-x64", m.Platform);
        Assert.Equal("stable", m.Channel);
        Assert.Equal(10601, m.VersionCode);
        Assert.Equal("1.6.1-测试", m.VersionName);
        Assert.Equal(10000, m.MinVersionCode);
        Assert.Equal(ManifestFixtures.PackageSize, m.Size);
        // Go escaped the angle brackets as < and >; the characters must come back.
        Assert.Equal("修复鼠标问题\n第二行 \"quoted\" <tag> \\ backslash", m.Notes);
        Assert.Equal("v1/apps/nightdesk/win-x64/releases/10601/download", m.DownloadPath);
    }

    [Fact]
    public void VerifiesTheSignatureOfTheServer()
    {
        SignedMain().Verify([Key]);
    }

    [Fact]
    public void VerifiesWhenAnyOfSeveralPinnedKeysMatches()
    {
        var unrelated = new byte[32];
        unrelated[0] = 9;
        SignedMain().Verify([unrelated, Key]);
        SignedMain().Verify([Key, unrelated]);
    }

    [Fact]
    public void RefusesAnUntrustedKey()
    {
        var other = Convert.FromHexString("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
        Assert.Contains("not from a trusted release key", Rejected(() => SignedMain().Verify([other])).Message);
        Assert.Contains("not from a trusted release key", Rejected(() => SignedMain().Verify([])).Message);
    }

    public static TheoryData<string> Tampered()
    {
        var data = new TheoryData<string>();
        foreach (var name in new[] { "app", "platform", "channel", "versionCode", "versionName", "file", "size", "sha256", "minVersionCode", "notes", "publishedAt" })
        {
            data.Add(name);
        }
        return data;
    }

    [Theory]
    [MemberData(nameof(Tampered))]
    public void RefusesAnyChangedSignedField(string field)
    {
        var m = SignedMain();
        var changed = field switch
        {
            "app" => m with { App = "otherapp" },
            "platform" => m with { Platform = "linux-x64" },
            "channel" => m with { Channel = "beta" },
            "versionCode" => m with { VersionCode = m.VersionCode + 1 },
            "versionName" => m with { VersionName = m.VersionName + "x" },
            "file" => m with { File = "evil.zip" },
            "size" => m with { Size = m.Size + 1 },
            "sha256" => m with { Sha256 = new string('0', 64) },
            "minVersionCode" => m with { MinVersionCode = m.MinVersionCode + 1 },
            "notes" => m with { Notes = m.Notes + " " },
            "publishedAt" => m with { PublishedAt = "2026-10-28T06:00:00Z" },
            _ => throw new InvalidOperationException(field),
        };
        Assert.Contains("not from a trusted release key", Rejected(() => changed.Verify([Key])).Message);
    }

    [Fact]
    public void TheKeyIdIsOnlyAHint()
    {
        (SignedMain() with { KeyId = "0000000000000000" }).Verify([Key]);
    }

    [Fact]
    public void RefusesAMalformedSignature()
    {
        Assert.Contains("malformed signature", Rejected(() => (SignedMain() with { Signature = "not base64!" }).Verify([Key])).Message);
        Assert.Contains("malformed signature", Rejected(() => (SignedMain() with { Signature = Convert.ToBase64String(new byte[10]) }).Verify([Key])).Message);
        Assert.Contains("malformed signature", Rejected(() => (SignedMain() with { Signature = "" }).Verify([Key])).Message);
    }

    [Fact]
    public void SigningPayloadHasTheDocumentedShape()
    {
        var m = SignedMain();
        var lines = Encoding.UTF8.GetString(m.SigningPayload()).Split('\n');
        Assert.Equal("relhub-release-v1", lines[0]);
        Assert.Equal("app=nightdesk", lines[1]);
        Assert.Equal("platform=win-x64", lines[2]);
        Assert.Equal("channel=stable", lines[3]);
        Assert.Equal("versionCode=10601", lines[4]);
        Assert.Equal("versionName=1.6.1-测试", lines[5]);
        Assert.Equal("size=300000", lines[7]);
        Assert.Equal("minVersionCode=10000", lines[9]);
        Assert.StartsWith("notesSha256=", lines[11]);
        Assert.Equal(64, lines[11].Length - "notesSha256=".Length);
        Assert.Equal("", lines[12]); // the last line ends in a newline
        Assert.Equal(13, lines.Length);
    }

    [Fact]
    public void MandatoryOnlyBelowTheMinimum()
    {
        var m = SignedMain(); // minVersionCode 10000
        Assert.True(m.IsMandatoryFor(9999));
        Assert.True(m.IsMandatoryFor(0));
        Assert.False(m.IsMandatoryFor(10000));
        Assert.False(m.IsMandatoryFor(10500));
    }

    public static TheoryData<string, string> BadFields()
    {
        // field to damage, and what the message must mention
        var data = new TheoryData<string, string>
        {
            { "app-newline", "bad app id" },
            { "app-upper", "bad app id" },
            { "app-short", "bad app id" },
            { "platform-newline", "bad platform" },
            { "platform-slash", "bad platform" },
            { "channel-empty", "no channel" },
            { "channel-newline", "bad channel" },
            { "code-zero", "versionCode" },
            { "name-empty", "versionName" },
            { "name-newline", "versionName" },
            { "name-long", "versionName" },
            { "file-dotdot", "bad file name" },
            { "file-slash", "bad file name" },
            { "file-newline", "bad file name" },
            { "size-zero", "out of range" },
            { "size-huge", "out of range" },
            { "sha-upper", "sha256" },
            { "sha-short", "sha256" },
            { "min-above-code", "minVersionCode" },
            { "min-negative", "minVersionCode" },
            { "notes-long", "notes longer" },
            { "time-bad", "RFC 3339" },
            { "time-newline", "RFC 3339" },
        };
        return data;
    }

    [Theory]
    [MemberData(nameof(BadFields))]
    public void RejectsMalformedFields(string kind, string mention)
    {
        var m = SignedMain();
        var bad = kind switch
        {
            "app-newline" => m with { App = "nightdesk\n" }, // .NET's `$` would let this through
            "app-upper" => m with { App = "NightDesk" },
            "app-short" => m with { App = "a" },
            "platform-newline" => m with { Platform = "win-x64\n" },
            "platform-slash" => m with { Platform = "win/x64" },
            "channel-empty" => m with { Channel = "" },
            "channel-newline" => m with { Channel = "stable\nversionCode=1" },
            "code-zero" => m with { VersionCode = 0, MinVersionCode = 0 },
            "name-empty" => m with { VersionName = "" },
            "name-newline" => m with { VersionName = "1.0\nfile=evil" },
            "name-long" => m with { VersionName = new string('x', 65) },
            "file-dotdot" => m with { File = "a..b.zip" },
            "file-slash" => m with { File = "../a.zip" },
            "file-newline" => m with { File = "a.zip\n" },
            "size-zero" => m with { Size = 0 },
            "size-huge" => m with { Size = (16L << 30) + 1 },
            "sha-upper" => m with { Sha256 = new string('A', 64) },
            "sha-short" => m with { Sha256 = new string('a', 63) },
            "min-above-code" => m with { MinVersionCode = m.VersionCode + 1 },
            "min-negative" => m with { MinVersionCode = -1 },
            "notes-long" => m with { Notes = new string('n', 8193) },
            "time-bad" => m with { PublishedAt = "yesterday" },
            "time-newline" => m with { PublishedAt = "2026-10-27T06:00:00Z\n" },
            _ => throw new InvalidOperationException(kind),
        };
        Assert.Contains(mention, Rejected(bad.Validate).Message);
        Rejected(() => bad.Verify([Key])); // never reaches the signature check
    }

    [Fact]
    public void CountsVersionNameAndNotesInBytesLikeTheServer()
    {
        // 22 characters of 3 bytes each: 66 bytes, so over the 64-byte limit although short in characters.
        Assert.False(Identifiers.IsVersionName(new string('测', 22)));
        Assert.True(Identifiers.IsVersionName(new string('测', 21)));
        Rejected((SignedMain() with { Notes = new string('测', 2731) }).Validate); // 8193 bytes
        (SignedMain() with { Notes = new string('测', 2730) }).Validate(); // 8190 bytes
    }

    [Fact]
    public void AcceptsFractionalSecondsAndOffsetsInPublishedAt()
    {
        (SignedMain() with { PublishedAt = "2026-10-27T06:00:00.123456789Z" }).Validate();
        (SignedMain() with { PublishedAt = "2026-10-27T15:00:00+09:00" }).Validate();
    }

    [Theory]
    [InlineData("1.6.1", 10601)]
    [InlineData("0.0.1", 1)]
    [InlineData("12.34.56", 123456)]
    [InlineData("999.99.99", 9999999)]
    public void DerivesVersionCodesLikeTheServer(string name, long code)
    {
        Assert.Equal(code, Identifiers.VersionCodeFromName(name));
    }

    [Theory]
    [InlineData("1.6")]
    [InlineData("1.6.1.2")]
    [InlineData("1.100.0")]
    [InlineData("1.0.100")]
    [InlineData("0.0.0")]
    [InlineData("v1.0.0")]
    [InlineData("1.0.0\n")]
    [InlineData("١.٠.٠")] // Arabic-Indic digits: \d would match them
    public void RefusesVersionNamesThatAreNotMajorMinorPatch(string name)
    {
        Assert.Throws<FormatException>(() => Identifiers.VersionCodeFromName(name));
    }

    [Fact]
    public void ParsesPublicKeysAndRefusesGarbage()
    {
        Assert.Equal(Key, RelhubKeys.Parse(ManifestFixtures.PublicKey));
        Assert.Equal(Key, RelhubKeys.Parse("  " + ManifestFixtures.PublicKey + "\n"));
        Assert.Throws<FormatException>(() => RelhubKeys.Parse("AAAA"));
        Assert.Throws<FormatException>(() => RelhubKeys.Parse("not base64"));
        Assert.Throws<FormatException>(() => RelhubKeys.Parse(Convert.ToBase64String(new byte[33])));
        var options = new RelhubClientOptions().TrustKey(ManifestFixtures.PublicKey);
        Assert.Single(options.TrustedKeys);
    }

    [Fact]
    public void IgnoresFieldsAddedByANewerServer()
    {
        var extended = ManifestFixtures.Main.Replace("{\"app\"", "{\"future\":{\"x\":1},\"app\"", StringComparison.Ordinal);
        var m = JsonSerializer.Deserialize<Manifest>(extended, Json.Options)!;
        m.Verify([Key]);
    }

    [Fact]
    public void ReadsTheOtherAppManifestAsValid()
    {
        var m = JsonSerializer.Deserialize<Manifest>(ManifestFixtures.OtherApp, Json.Options)!;
        m.Verify([Key]);
        Assert.Equal("otherapp", m.App);
        Assert.Equal(string.Empty, m.Notes);
        Assert.Equal("v1/apps/otherapp/win-x64/releases/10601/download", m.DownloadPath);
    }
}
