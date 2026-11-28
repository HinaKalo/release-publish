package dev.relhub.market.core

import java.math.BigInteger

/**
 * Ed25519 signature verification (RFC 8032 §5.1.7), pure Kotlin on BigInteger.
 *
 * The project's Go server signs manifests with `crypto/ed25519` and the C# SDK
 * already carries its own verifier for the same reason: Android only exposes
 * EdDSA through the platform from API 33 on, while this market runs on API 26+.
 * Like the C# one it only verifies, works on public data only, and is therefore
 * not constant time.
 *
 * The checks match Go: `S` must be smaller than the group order and the
 * recomputed `R` must equal the one in the signature byte for byte, so a
 * non-canonical encoding is rejected.
 */
object Ed25519 {

    const val PUBLIC_KEY_SIZE = 32
    const val SIGNATURE_SIZE = 64

    /** BigInteger.TWO is API 33; keep everything on API 26. */
    private val TWO = BigInteger.valueOf(2)
    private val P = TWO.pow(255).subtract(BigInteger.valueOf(19))
    private val L = TWO.pow(252)
        .add(BigInteger("27742317777372353535851937790883648493"))
    private val D = BigInteger.valueOf(-121665).mod(P)
        .multiply(BigInteger.valueOf(121666).modInverse(P)).mod(P)
    private val D2 = D.multiply(TWO).mod(P)
    private val SQRT_M1 = TWO.modPow(P.subtract(BigInteger.ONE).divide(BigInteger.valueOf(4)), P)
    private val P_PLUS_3_OVER_8 = P.add(BigInteger.valueOf(3)).divide(BigInteger.valueOf(8))

    /** The standard base point B (x, y in affine coordinates). */
    internal val BASE: Point = Point(
        BigInteger("15112221349535400772501151409588531511454012693041857206046113283949847762202"),
        BigInteger("46316835694926478169428394003475163141307993866256225615783033603165251855960"),
    )

    internal val IDENTITY: Point = Point(BigInteger.ZERO, BigInteger.ONE)

    fun verify(publicKey: ByteArray, message: ByteArray, signature: ByteArray): Boolean {
        if (publicKey.size != PUBLIC_KEY_SIZE || signature.size != SIGNATURE_SIZE) return false
        val a = decodePoint(publicKey) ?: return false
        val r = signature.copyOfRange(0, 32)
        val s = fromLittleEndian(signature.copyOfRange(32, 64))
        if (s >= L) return false // Go's ed25519 rejects non-reduced scalars
        val k = fromLittleEndian(Crypto.sha512(r + publicKey + message)).mod(L)
        // R' = [S]B - [k]A must encode to exactly the R in the signature.
        val check = multiply(BASE, s).add(multiply(a, k).negate())
        return encodePoint(check).contentEquals(r)
    }

    /** A twisted-Edwards point in extended coordinates (x = X/Z, y = Y/Z, T = XY/Z). */
    internal class Point(val x: BigInteger, val y: BigInteger, val z: BigInteger, val t: BigInteger) {

        constructor(affineX: BigInteger, affineY: BigInteger) :
            this(affineX, affineY, BigInteger.ONE, affineX.multiply(affineY).mod(P))

        /** Complete addition (a = -1), so doubling is just `add(p)`; no special cases. */
        fun add(o: Point): Point {
            val bigA = y.subtract(x).multiply(o.y.subtract(o.x)).mod(P)
            val bigB = y.add(x).multiply(o.y.add(o.x)).mod(P)
            val bigC = D2.multiply(t).multiply(o.t).mod(P)
            val bigD = z.multiply(o.z).multiply(TWO).mod(P)
            val e = bigB.subtract(bigA).mod(P)
            val f = bigD.subtract(bigC).mod(P)
            val g = bigD.add(bigC).mod(P)
            val h = bigB.add(bigA).mod(P)
            val x3 = e.multiply(f).mod(P)
            val y3 = g.multiply(h).mod(P)
            val t3 = e.multiply(h).mod(P)
            val z3 = f.multiply(g).mod(P)
            if (z3.signum() == 0) return IDENTITY
            return Point(x3, y3, z3, t3)
        }

        fun negate(): Point = Point(P.subtract(x).mod(P), y, z, P.subtract(t).mod(P))

        /** x and y with Z divided out. */
        fun affine(): Pair<BigInteger, BigInteger> {
            val zInv = z.modInverse(P)
            return x.multiply(zInv).mod(P) to y.multiply(zInv).mod(P)
        }
    }

    /** Encodes a point as 32 bytes: y little-endian, high bit = sign of x. */
    internal fun encodePoint(p: Point): ByteArray {
        val (x, y) = p.affine()
        val out = toLittleEndian(y)
        if (x.testBit(0)) out[31] = (out[31].toInt() or 0x80).toByte()
        return out
    }

    /** Decodes 32 bytes into a point, or null when the encoding is not on the curve. */
    internal fun decodePoint(encoded: ByteArray): Point? {
        if (encoded.size != PUBLIC_KEY_SIZE) return null
        val copy = encoded.copyOf()
        val sign = (copy[31].toInt() and 0x80) != 0
        copy[31] = (copy[31].toInt() and 0x7f).toByte()
        val y = fromLittleEndian(copy)
        if (y >= P) return null
        val y2 = y.multiply(y).mod(P)
        val u = y2.subtract(BigInteger.ONE).mod(P)
        val v = D.multiply(y2).add(BigInteger.ONE).mod(P)
        var x = u.multiply(v.modInverse(P)).mod(P).modPow(P_PLUS_3_OVER_8, P)
        val vx2 = v.multiply(x).multiply(x).mod(P)
        if (vx2 == u.negate().mod(P)) {
            x = x.multiply(SQRT_M1).mod(P)
        } else if (vx2 != u) {
            return null
        }
        if (x == BigInteger.ZERO && sign) return null
        if (x.testBit(0) != sign) x = P.subtract(x)
        return Point(x, y)
    }

    /** Variable-time scalar multiplication; the inputs are public. */
    internal fun multiply(base: Point, scalar: BigInteger): Point {
        var result = IDENTITY
        var addend = base
        val n = scalar.mod(L)
        for (i in 0 until n.bitLength()) {
            if (n.testBit(i)) result = result.add(addend)
            addend = addend.add(addend)
        }
        return result
    }

    internal fun toLittleEndian(n: BigInteger): ByteArray {
        val out = ByteArray(32)
        var src = n.mod(P).toByteArray().reversedArray() // big-endian -> little-endian
        if (src.size > 32) src = src.copyOfRange(src.size - 32, src.size)
        System.arraycopy(src, 0, out, 0, src.size)
        return out
    }

    internal fun fromLittleEndian(bytes: ByteArray): BigInteger {
        val be = ByteArray(bytes.size)
        for (i in bytes.indices) be[i] = bytes[bytes.size - 1 - i]
        return BigInteger(1, be)
    }
}
