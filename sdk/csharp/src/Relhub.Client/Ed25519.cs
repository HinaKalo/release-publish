using System;
using System.Numerics;
using System.Security.Cryptography;

namespace Relhub;

/// <summary>
/// Ed25519 signature verification (RFC 8032, section 5.1.7). The .NET base class library has no Ed25519,
/// and this SDK takes no dependencies, so the verifier is implemented here on <see cref="BigInteger"/>.
/// It only verifies: signing happens on the server. Public data only, so it is not constant time.
/// It behaves like Go's crypto/ed25519 that signs the manifests: S must be below the group order, and the
/// recomputed R has to match the signature's R byte for byte. Public keys that are not canonical
/// encodings are refused, which is stricter than Go and irrelevant for keys the server generated.
/// </summary>
internal static class Ed25519
{
    public const int PublicKeySize = 32;
    public const int SignatureSize = 64;

    // Field and group constants. The initialisation order below matters: each depends on the ones above.
    private static readonly BigInteger P = BigInteger.Pow(2, 255) - 19;
    private static readonly BigInteger L = BigInteger.Pow(2, 252) + BigInteger.Parse("27742317777372353535851937790883648493");
    private static readonly BigInteger D = Mod(-121665 * Inverse(121666));
    private static readonly BigInteger TwoD = Mod(2 * D);
    private static readonly BigInteger SqrtMinusOne = BigInteger.ModPow(2, (P - 1) / 4, P);
    private static readonly Point BasePoint = MakeBasePoint();

    /// <summary>A point in extended homogeneous coordinates: x = X/Z, y = Y/Z, xy = T/Z.</summary>
    private readonly record struct Point(BigInteger X, BigInteger Y, BigInteger Z, BigInteger T);

    private static BigInteger Mod(BigInteger x)
    {
        var r = x % P;
        return r.Sign < 0 ? r + P : r;
    }

    private static BigInteger Inverse(BigInteger a) => BigInteger.ModPow(Mod(a), P - 2, P);

    private static Point MakeBasePoint()
    {
        var y = Mod(4 * Inverse(5));
        var encoded = new byte[32];
        y.TryWriteBytes(encoded, out _, isUnsigned: true, isBigEndian: false); // sign bit 0: the even x
        if (!TryDecode(encoded, out var b))
        {
            throw new InvalidOperationException("the Ed25519 base point does not decode");
        }
        return b;
    }

    /// <summary>The unified addition of RFC 8032, section 5.1.4 (it also doubles).</summary>
    private static Point Add(in Point p, in Point q)
    {
        var a = Mod((p.Y - p.X) * (q.Y - q.X));
        var b = Mod((p.Y + p.X) * (q.Y + q.X));
        var c = Mod(p.T * TwoD * q.T);
        var d = Mod(p.Z * 2 * q.Z);
        var e = b - a;
        var f = d - c;
        var g = d + c;
        var h = b + a;
        return new Point(Mod(e * f), Mod(g * h), Mod(f * g), Mod(e * h));
    }

    private static Point ScalarMultiply(BigInteger k, Point p)
    {
        var result = new Point(BigInteger.Zero, BigInteger.One, BigInteger.One, BigInteger.Zero); // the identity
        var addend = p;
        for (long bits = k.GetBitLength(), i = 0; i < bits; i++)
        {
            if (!((k >> (int)i) & BigInteger.One).IsZero)
            {
                result = Add(result, addend);
            }
            addend = Add(addend, addend);
        }
        return result;
    }

    private static byte[] Encode(in Point p)
    {
        var zInverse = Inverse(p.Z);
        var x = Mod(p.X * zInverse);
        var y = Mod(p.Y * zInverse);
        var bytes = new byte[32];
        y.TryWriteBytes(bytes, out _, isUnsigned: true, isBigEndian: false);
        if (!x.IsEven)
        {
            bytes[31] |= 0x80;
        }
        return bytes;
    }

    private static bool TryDecode(ReadOnlySpan<byte> encoded, out Point point)
    {
        point = default;
        if (encoded.Length != 32)
        {
            return false;
        }
        var xIsOdd = (encoded[31] & 0x80) != 0;
        Span<byte> yBytes = stackalloc byte[32];
        encoded.CopyTo(yBytes);
        yBytes[31] &= 0x7f;
        var y = new BigInteger(yBytes, isUnsigned: true, isBigEndian: false);
        if (y >= P)
        {
            return false; // not the canonical encoding
        }

        // x^2 = (y^2 - 1) / (d y^2 + 1); the root is u v^3 (u v^7)^((p-5)/8).
        var y2 = Mod(y * y);
        var u = Mod(y2 - 1);
        var v = Mod(D * y2 + 1);
        var v3 = Mod(v * v * v);
        var v7 = Mod(v3 * v3 * v);
        var x = Mod(u * v3 * BigInteger.ModPow(Mod(u * v7), (P - 5) / 8, P));
        var vx2 = Mod(v * x * x);
        if (vx2 != u)
        {
            if (vx2 != Mod(-u))
            {
                return false; // no square root: not a point on the curve
            }
            x = Mod(x * SqrtMinusOne);
        }
        if (x.IsZero && xIsOdd)
        {
            return false;
        }
        if (x.IsEven == xIsOdd)
        {
            x = Mod(-x);
        }
        point = new Point(x, y, BigInteger.One, Mod(x * y));
        return true;
    }

    /// <summary>Verifies that <paramref name="signature"/> is a valid Ed25519 signature of <paramref name="message"/> under <paramref name="publicKey"/>.</summary>
    public static bool Verify(ReadOnlySpan<byte> publicKey, ReadOnlySpan<byte> message, ReadOnlySpan<byte> signature)
    {
        if (publicKey.Length != PublicKeySize || signature.Length != SignatureSize)
        {
            return false;
        }
        var s = new BigInteger(signature[32..], isUnsigned: true, isBigEndian: false);
        if (s >= L)
        {
            return false; // a malleable signature
        }
        if (!TryDecode(publicKey, out var a))
        {
            return false;
        }

        // k = SHA-512(R || A || M) mod L, and the signature holds when [S]B - [k]A encodes to R.
        var hashInput = new byte[64 + message.Length];
        signature[..32].CopyTo(hashInput);
        publicKey.CopyTo(hashInput.AsSpan(32));
        message.CopyTo(hashInput.AsSpan(64));
        var k = new BigInteger(SHA512.HashData(hashInput), isUnsigned: true, isBigEndian: false) % L;

        var negatedA = new Point(Mod(-a.X), a.Y, a.Z, Mod(-a.T));
        var r = Add(ScalarMultiply(s, BasePoint), ScalarMultiply(k, negatedA));
        return CryptographicOperations.FixedTimeEquals(Encode(r), signature[..32]);
    }
}
