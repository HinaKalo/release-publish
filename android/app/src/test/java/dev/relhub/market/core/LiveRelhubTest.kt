package dev.relhub.market.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import java.io.File

/**
 * The real thing: this test talks to a throwaway `relhub serve` started by
 * `android/test.sh` (temp data directory, kernel-chosen loopback port, one
 * published APK) and is skipped when the environment is not set up.
 *
 * It is the only place where the Kotlin verifier meets a manifest the Go server
 * actually signed with its own key, so it covers what fixtures cannot: the real
 * signing key, the real handler output and a real package download.
 */
class LiveRelhubTest {

    private val url = System.getenv("RELHUB_TEST_URL").orEmpty()
    private val key = System.getenv("RELHUB_TEST_KEY").orEmpty()
    private val appId = System.getenv("RELHUB_TEST_APP").orEmpty()
    private val versionCode = System.getenv("RELHUB_TEST_CODE").orEmpty().toLongOrNull() ?: 0L

    @Before
    fun requireServer() {
        assumeTrue("RELHUB_TEST_URL is not set; run android/test.sh", url.isNotEmpty())
        assumeTrue("RELHUB_TEST_KEY is not set; run android/test.sh", key.isNotEmpty())
        assumeTrue("RELHUB_TEST_APP is not set; run android/test.sh", appId.isNotEmpty())
    }

    private val client by lazy {
        RelhubClient(url, HttpTransport(), listOf(java.util.Base64.getDecoder().decode(key)))
    }

    @Test
    fun `info lists the key the app pins`() {
        val info = client.info()
        assertEquals(1, info.apiVersion)
        assertTrue(info.name.isNotEmpty())
        assertTrue("the pinned key must be one of the server's keys", info.keys.any { it.publicKey == key })
        assertNotNull(info.activeKey)
    }

    @Test
    fun `apps and history are readable without a token`() {
        val app = client.apps().first { it.id == appId }
        assertEquals("android", app.platforms.single().platform)
        val release = app.primaryRelease("android", Manifest.DEFAULT_CHANNEL)!!
        assertEquals(versionCode, release.versionCode)

        val history = client.releases(appId, "android")
        assertEquals(versionCode, history.releases.first().versionCode)
    }

    @Test
    fun `check returns a manifest signed by the real key`() {
        val res = client.check(appId, "android", 0)
        assertTrue(res.updateAvailable)
        assertEquals(versionCode, res.manifest!!.versionCode)
        // The bytes that were verified are the ones the server signed; a wrong
        // payload reconstruction would fail above, in verify().
        res.manifest!!.verify(listOf(java.util.Base64.getDecoder().decode(key)))

        val current = client.check(appId, "android", versionCode)
        assertTrue("installed the offered version: no update", !current.updateAvailable)
    }

    @Test
    fun `latest equals what check offers`() {
        val m = client.latest(appId, "android")
        val viaCheck = client.check(appId, "android", 0).manifest!!
        assertEquals(viaCheck.versionCode, m.versionCode)
        assertEquals(viaCheck.sha256, m.sha256)
        assertEquals(viaCheck.size, m.size)
    }

    @Test
    fun `downloads and verifies the real package`() {
        val m = client.latest(appId, "android")
        val dest = File.createTempFile("relhub-live", ".apk").also { it.delete() }
        try {
            client.download(m, dest)
            assertEquals(m.size, dest.length())
            assertEquals(m.sha256, Crypto.sha256Hex(dest))
            // A second call finds the file already correct and asks for nothing.
            client.download(m, dest)
        } finally {
            dest.delete()
        }
    }

    @Test
    fun `a wrong key does not verify the real manifest`() {
        val forged = RelhubClient(url, HttpTransport(), listOf(Vectors.valid[1].publicKey))
        val failed = runCatching { forged.check(appId, "android", 0) }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.INVALID_ARGUMENT, failed.code)
    }

    @Test
    fun `an unknown app is not found`() {
        val failed = runCatching { client.check("no-such-app", "android", 0) }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.NOT_FOUND, failed.code)
    }
}
