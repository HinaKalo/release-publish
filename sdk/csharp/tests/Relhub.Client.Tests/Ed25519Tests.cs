using System;
using System.Numerics;

namespace Relhub.Client.Tests;

/// <summary>The managed verifier against signatures made by Go's crypto/ed25519 (see tools/genvectors).</summary>
public class Ed25519Tests
{
    public static TheoryData<string> VectorNames()
    {
        var data = new TheoryData<string>();
        foreach (var v in Ed25519Vectors.Valid)
        {
            data.Add(v.Name);
        }
        return data;
    }

    private static (byte[] Key, byte[] Message, byte[] Signature) Vector(string name)
    {
        foreach (var v in Ed25519Vectors.Valid)
        {
            if (v.Name == name)
            {
                return (Convert.FromHexString(v.PublicKey), Convert.FromHexString(v.Message), Convert.FromHexString(v.Signature));
            }
        }
        throw new InvalidOperationException(name);
    }

    [Theory]
    [MemberData(nameof(VectorNames))]
    public void AcceptsSignaturesMadeByGo(string name)
    {
        var (key, message, signature) = Vector(name);
        Assert.True(Ed25519.Verify(key, message, signature));
    }

    [Theory]
    [MemberData(nameof(VectorNames))]
    public void RejectsAnyChangedByteOfTheSignature(string name)
    {
        var (key, message, signature) = Vector(name);
        for (var i = 0; i < signature.Length; i++)
        {
            var broken = (byte[])signature.Clone();
            broken[i] ^= 0x01;
            Assert.False(Ed25519.Verify(key, message, broken), $"{name}: signature byte {i} changed");
        }
    }

    [Theory]
    [MemberData(nameof(VectorNames))]
    public void RejectsAChangedOrExtendedMessage(string name)
    {
        var (key, message, signature) = Vector(name);
        var extended = new byte[message.Length + 1];
        message.CopyTo(extended, 0);
        Assert.False(Ed25519.Verify(key, extended, signature));
        if (message.Length > 0)
        {
            var changed = (byte[])message.Clone();
            changed[^1] ^= 0x80;
            Assert.False(Ed25519.Verify(key, changed, signature));
            Assert.False(Ed25519.Verify(key, message.AsSpan(0, message.Length - 1), signature));
        }
    }

    [Fact]
    public void RejectsTheWrongKey()
    {
        var (_, message, signature) = Vector("manifest-payload");
        var (otherKey, _, _) = Vector("rfc8032-test2-one-byte");
        Assert.False(Ed25519.Verify(otherKey, message, signature));
    }

    [Fact]
    public void RejectsAMalleableSignature()
    {
        // S + L encodes the same scalar but is not canonical; Go refuses it, and so must we.
        var (key, message, signature) = Vector("manifest-payload");
        var l = BigInteger.Pow(2, 252) + BigInteger.Parse("27742317777372353535851937790883648493");
        var s = new BigInteger(signature.AsSpan(32), isUnsigned: true, isBigEndian: false);
        var malleable = (byte[])signature.Clone();
        var sPlusL = (s + l).ToByteArray(isUnsigned: true, isBigEndian: false);
        Assert.True(sPlusL.Length <= 32);
        Array.Clear(malleable, 32, 32);
        sPlusL.CopyTo(malleable, 32);
        Assert.False(Ed25519.Verify(key, message, malleable));
    }

    [Fact]
    public void RejectsWrongLengths()
    {
        var (key, message, signature) = Vector("manifest-payload");
        Assert.False(Ed25519.Verify(key.AsSpan(0, 31), message, signature));
        Assert.False(Ed25519.Verify(new byte[33], message, signature));
        Assert.False(Ed25519.Verify(key, message, signature.AsSpan(0, 63)));
        Assert.False(Ed25519.Verify(key, message, new byte[65]));
        Assert.False(Ed25519.Verify(ReadOnlySpan<byte>.Empty, message, signature));
    }

    [Fact]
    public void RejectsKeysThatAreNotPointsOrNotCanonical()
    {
        var (_, message, signature) = Vector("manifest-payload");

        // y = 2 has no x on the curve.
        var noPoint = new byte[32];
        noPoint[0] = 2;
        Assert.False(Ed25519.Verify(noPoint, message, signature));

        // y = p (2^255 - 19) is not the canonical encoding of any y.
        var notCanonical = new byte[32];
        Array.Fill(notCanonical, (byte)0xff);
        notCanonical[0] = 0xed;
        notCanonical[31] = 0x7f;
        Assert.False(Ed25519.Verify(notCanonical, message, signature));

        // The all-zero key and the all-zero signature do not verify anything.
        Assert.False(Ed25519.Verify(new byte[32], message, new byte[64]));
    }

    [Fact]
    public void KeyIdMatchesTheGoDefinition()
    {
        // keyId = first 8 bytes of SHA-256 over the raw public key, hex (relproto.KeyID).
        var key = Convert.FromBase64String(ManifestFixtures.PublicKey);
        var manifest = System.Text.Json.JsonSerializer.Deserialize<Manifest>(ManifestFixtures.Main, Json.Options)!;
        Assert.Equal(manifest.KeyId, RelhubKeys.KeyId(key));
    }
}
