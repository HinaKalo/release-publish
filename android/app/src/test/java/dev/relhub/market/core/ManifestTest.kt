package dev.relhub.market.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The manifest is the contract: shape rules from relproto, the exact signed
 * bytes, and the verdict a client must reach on its own.
 */
class ManifestTest {

    private val keys = listOf(Vectors.publicKey)

    @Test
    fun `parses and verifies a manifest Go signed`() {
        val m = Vectors.main
        m.verify(keys)
        assertEquals("nightdesk", m.app)
        assertEquals("android", m.platform)
        assertEquals("stable", m.channel)
        assertEquals(10601L, m.versionCode)
        assertEquals("1.6.1-测试", m.versionName)
        assertEquals("修复鼠标问题\n第二行 \"quoted\" <tag> \\ backslash", m.notes)
        assertEquals(10000L, m.minVersionCode)
        assertTrue("the payload carries the notes hash, not the notes",
            String(m.signingPayload(), Charsets.UTF_8).endsWith("notesSha256=" + Crypto.sha256Hex(m.notes.toByteArray(Charsets.UTF_8)) + "\n"))
    }

    @Test
    fun `rebuilds the payload byte for byte`() {
        val m = Vectors.main
        val payload = String(m.signingPayload(), Charsets.UTF_8)
        val expected = buildString {
            append("relhub-release-v1\n")
            append("app=nightdesk\n")
            append("platform=android\n")
            append("channel=stable\n")
            append("versionCode=10601\n")
            append("versionName=1.6.1-测试\n")
            append("file=nightdesk-1.6.1.apk\n")
            append("size=300000\n")
            append("sha256=").append(m.sha256).append('\n')
            append("minVersionCode=10000\n")
            append("publishedAt=2026-10-27T06:00:00Z\n")
            append("notesSha256=").append(Crypto.sha256Hex(m.notes.toByteArray(Charsets.UTF_8))).append('\n')
        }
        assertEquals(expected, payload)
    }

    @Test
    fun `rejects a manifest with any single field changed`() {
        val base = Vectors.main
        val tampered = listOf(
            base.copy(versionCode = base.versionCode + 1),
            base.copy(versionName = "1.6.2"),
            base.copy(size = base.size + 1),
            base.copy(sha256 = "0".repeat(64)),
            base.copy(minVersionCode = 0),
            base.copy(notes = base.notes + "!"),
            base.copy(publishedAt = "2026-10-27T06:00:01Z"),
            base.copy(app = "otherapp"),
            base.copy(platform = "win-x64"),
            base.copy(channel = "beta"),
            base.copy(file = "other.apk"),
        )
        for (m in tampered) {
            val failed = runCatching { m.verify(keys) }.exceptionOrNull()
            assertTrue("a changed manifest must not verify: $m", failed is RelhubException)
        }
    }

    @Test
    fun `rejects an unsigned manifest when keys are pinned`() {
        val unsigned = Vectors.unsigned
        val failed = runCatching { unsigned.verify(keys) }.exceptionOrNull()
        assertTrue(failed is RelhubException)
        assertEquals(ErrorCodes.INVALID_ARGUMENT, (failed as RelhubException).code)
        // Without pinned keys the shape check is all that is left (the Go SDK does
        // the same); the market never relies on that path for updates.
        unsigned.verify(emptyList())
    }

    @Test
    fun `verdict comes from the signed minimum`() {
        val m = Vectors.main // minVersionCode 10000
        assertTrue(m.mandatory(9999))
        assertFalse(m.mandatory(10000))
        assertFalse(m.mandatory(10601))

        val beta = Vectors.beta // minVersionCode 10700 == versionCode
        assertTrue(beta.mandatory(10601))
        assertFalse(beta.mandatory(10700))
    }

    @Test
    fun `download path is version pinned`() {
        assertEquals("v1/apps/nightdesk/android/releases/10601/download", Vectors.main.downloadPath())
    }

    @Test
    fun `rejects malformed fields`() {
        val base = Vectors.main
        val bad = listOf(
            base.copy(app = "NightDesk"),
            base.copy(app = "n"),
            base.copy(app = "night_desk"),
            base.copy(platform = "Android"),
            base.copy(channel = "Stable"),
            base.copy(versionCode = 0),
            base.copy(versionName = ""),
            base.copy(versionName = "1.0\n0"),
            base.copy(file = "../evil.apk"),
            base.copy(file = ".hidden"),
            base.copy(size = 0),
            base.copy(size = (1L shl 40)),
            base.copy(sha256 = "AB".repeat(32)),
            base.copy(minVersionCode = base.versionCode + 1),
            base.copy(notes = "x".repeat(Manifest.MAX_NOTES_BYTES + 1)),
            base.copy(publishedAt = "2026-10-27 06:00:00"),
        )
        for (m in bad) {
            val failed = runCatching { m.validate() }.exceptionOrNull()
            assertTrue("must be rejected: ${m.app}/${m.platform}/${m.file}/${m.versionName}/${m.minVersionCode}", failed is RelhubException)
        }
    }

    @Test
    fun `versionCode from a name follows the server convention`() {
        assertEquals(10601L, ValidIds.versionCodeFromName("1.6.1"))
        assertEquals(100L, ValidIds.versionCodeFromName("0.1.0"))
        assertEquals(10000L, ValidIds.versionCodeFromName("1.0.0"))
        assertNull(ValidIds.versionCodeFromName("1.100.0"))
        assertNull(ValidIds.versionCodeFromName("1.6"))
        assertNull(ValidIds.versionCodeFromName("v1.6.1"))
        assertNull(ValidIds.versionCodeFromName("0.0.0"))
    }
}
