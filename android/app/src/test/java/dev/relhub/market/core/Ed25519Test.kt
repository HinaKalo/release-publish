package dev.relhub.market.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.math.BigInteger

/**
 * The Kotlin verifier against signatures made by Go's crypto/ed25519: RFC 8032
 * vectors, real manifest payloads, and every way a signature can be made to
 * lie. Ed25519 is the only thing standing between a hostile server and an
 * installed APK, so the negatives matter more than the positives.
 */
class Ed25519Test {

    @Test
    fun `verifies every vector Go signed`() {
        val vectors = Vectors.valid
        assertTrue("the generator produced no vectors", vectors.size >= 8)
        for (v in vectors) {
            assertTrue("${v.name} should verify", Ed25519.verify(v.publicKey, v.message, v.signature))
        }
    }

    @Test
    fun `rejects a flipped bit anywhere in the signature`() {
        val v = Vectors.valid.first()
        for (i in v.signature.indices) {
            val tampered = v.signature.copyOf()
            tampered[i] = (tampered[i].toInt() xor 0x01).toByte()
            assertFalse("byte $i of the signature must not be modifiable", Ed25519.verify(v.publicKey, v.message, tampered))
        }
    }

    @Test
    fun `rejects another key, another message and wrong lengths`() {
        val v = Vectors.valid.first()
        val otherKey = Vectors.valid[1].publicKey
        assertFalse(Ed25519.verify(otherKey, v.message, v.signature))
        assertFalse(Ed25519.verify(v.publicKey, v.message + "!".toByteArray(), v.signature))
        assertFalse(Ed25519.verify(v.publicKey, v.message, v.signature.copyOfRange(0, 63)))
        assertFalse(Ed25519.verify(v.publicKey.copyOfRange(0, 31), v.message, v.signature))
        assertFalse(Ed25519.verify(ByteArray(0), ByteArray(0), ByteArray(0)))
    }

    @Test
    fun `rejects a malleable S that is not reduced`() {
        // S + L describes the same point, so a naive check accepts it; Go does not.
        val v = Vectors.valid.first()
        val l = BigInteger.TWO.pow(252).add(BigInteger("27742317777372353535851937790883648493"))
        val s = Ed25519.fromLittleEndian(v.signature.copyOfRange(32, 64))
        val malleable = v.signature.copyOfRange(0, 32) + Ed25519.toLittleEndian(s.add(l))
        assertFalse("S above the group order must be rejected", Ed25519.verify(v.publicKey, v.message, malleable))
    }

    @Test
    fun `rejects a public key that is not a point or not canonical`() {
        // y >= p: not a canonical encoding.
        val pMinusOne = Ed25519.toLittleEndian(BigInteger.TWO.pow(255).subtract(BigInteger.valueOf(19)))
        assertFalse(Ed25519.verify(pMinusOne, ByteArray(0), ByteArray(64)))
        // All 0xff: y = 2^255-1 with the sign bit set, well above p.
        assertFalse(Ed25519.verify(ByteArray(32) { 0xff.toByte() }, ByteArray(0), ByteArray(64)))
        // A random byte string that is not on the curve at all.
        assertFalse(Ed25519.verify(ByteArray(32) { (it * 7 + 3).toByte() }, ByteArray(0), ByteArray(64)))
    }

    @Test
    fun `round-trips point encoding`() {
        val encoded = Ed25519.encodePoint(Ed25519.BASE)
        val decoded = Ed25519.decodePoint(encoded)
        assertTrue(decoded != null)
        assertTrue(Ed25519.encodePoint(decoded!!).contentEquals(encoded))
        // The base point has order L, so [L]B is the identity (0, 1) and encodes as 01 00 ….
        val l = BigInteger.TWO.pow(252).add(BigInteger("27742317777372353535851937790883648493"))
        val identity = Ed25519.multiply(Ed25519.BASE, l)
        assertTrue(identity.affine().second == BigInteger.ONE)
        assertTrue(Ed25519.encodePoint(identity).contentEquals(ByteArray(32).also { it[0] = 1 }))
    }
}
