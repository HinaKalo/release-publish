package dev.relhub.market.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The client against canned answers taken from the real relproto structs: URL
 * shapes, verdicts recomputed from the signed manifest, and the error model.
 */
class ClientTest {

    private val base = "http://relhub.test/release"

    private fun client(
        transport: Transport,
        keys: List<ByteArray> = listOf(Vectors.publicKey),
    ) = RelhubClient(base, transport, keys)

    @Test
    fun `lists apps and their channels`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("apps")) }
        val apps = client(transport).apps()
        assertEquals(2, apps.size)
        val nightdesk = apps.first { it.id == "nightdesk" }
        assertEquals("NightDesk", nightdesk.name)
        assertEquals(setOf("stable", "beta"), nightdesk.platform("android")!!.channels.keys)
        assertEquals(10601L, nightdesk.primaryRelease("android", "stable")!!.versionCode)
        assertEquals("$base/v1/apps", transport.calls.single().url)
        // A PC-only app is listed but offers nothing to install on Android.
        val afvi = apps.first { it.id == "afvi-teach" }
        assertTrue(afvi.platform("android") == null)
    }

    @Test
    fun `check verifies the manifest and recomputes the verdict`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("check")) }
        val res = client(transport).check("nightdesk", "android", 9000)
        assertTrue(res.updateAvailable)
        assertTrue(res.mandatory)
        assertEquals(10601L, res.manifest!!.versionCode)
        assertEquals("修复鼠标问题\n第二行 \"quoted\" <tag> \\ backslash", res.manifest!!.notes)
        val url = transport.calls.single().url
        assertTrue(url, url.startsWith("$base/v1/apps/nightdesk/check?"))
        assertTrue(url, url.contains("platform=android"))
        assertTrue(url, url.contains("channel=stable"))
        assertTrue(url, url.contains("versionCode=9000"))
    }

    @Test
    fun `update available below the forced floor is not mandatory`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("check")) }
        // minVersionCode is 10000, so a client at exactly 10000 is offered the
        // update but does not have to take it.
        val res = client(transport).check("nightdesk", "android", 10000)
        assertTrue(res.updateAvailable)
        assertFalse("10000 is not below the floor", res.mandatory)
    }

    @Test
    fun `a client that is up to date gets no update`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("check")) }
        val res = client(transport).check("nightdesk", "android", 10601)
        assertFalse(res.updateAvailable)
        assertFalse(res.mandatory)
        assertEquals(10601L, res.currentVersionCode)
    }

    @Test
    fun `a wrong pinned key fails the check`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("check")) }
        val otherKey = Vectors.valid[1].publicKey
        val failed = runCatching { client(transport, listOf(otherKey)).check("nightdesk", "android", 9000) }
            .exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.INVALID_ARGUMENT, failed.code)
        assertTrue(failed.message!!.contains("trusted release key"))
    }

    @Test
    fun `an answer about another app is refused`() {
        // A compromised server: valid signature, but the manifest names another app.
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("checkOtherApp")) }
        val failed = runCatching { client(transport).check("nightdesk", "android", 9000) }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.PROTOCOL, failed.code)
    }

    @Test
    fun `a tampered manifest is refused before the verdict`() {
        val tampered = Vectors.answer("check").replace("\"versionCode\":10601", "\"versionCode\":10999")
        val transport = FakeTransport { _, _, _ -> response(text = tampered) }
        val failed = runCatching { client(transport).check("nightdesk", "android", 9000) }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.INVALID_ARGUMENT, failed.code)
        assertTrue(failed.message!!.contains("trusted release key"))
    }

    @Test
    fun `empty pinned keys still accept a signed manifest`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("latest")) }
        val m = client(transport, emptyList()).latest("nightdesk", "android")
        assertEquals(10601L, m.versionCode)
    }

    @Test
    fun `latest asks for the channel and verifies`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("beta")) }
        val m = client(transport).latest("nightdesk", "android", "beta")
        assertEquals("beta", m.channel)
        assertEquals(10700L, m.versionCode)
        assertTrue(transport.calls.single().url.endsWith("/v1/apps/nightdesk/android/latest?channel=beta"))
    }

    @Test
    fun `latest refuses a manifest for another channel`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("main")) }
        val failed = runCatching { client(transport).latest("nightdesk", "android", "beta") }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.PROTOCOL, failed.code)
    }

    @Test
    fun `history keeps the yank flag`() {
        val transport = FakeTransport { _, _, _ -> response(text = Vectors.answer("releases")) }
        val list = client(transport).releases("nightdesk", "android", limit = 20, includeYanked = true)
        assertEquals(3, list.releases.size)
        assertEquals(10200L, list.next)
        assertTrue(list.releases[2].yanked)
        assertEquals("broken update dialog", list.releases[2].yankReason)
        assertTrue(transport.calls.single().url.contains("includeYanked=1"))
    }

    @Test
    fun `errors carry the server's code and status`() {
        val conflict = FakeTransport { _, _, _ -> response(409, text = Vectors.answer("errorBody")) }
        val e = runCatching { client(conflict).apps() }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.CONFLICT, e.code)
        assertEquals(409, e.status)
        assertTrue(e.message!!.contains("not higher than"))
        assertFalse(isRetryable(e))

        val down = FakeTransport { _, _, _ -> response(503, text = "gateway") }
        val d = runCatching { client(down).apps() }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.UNAVAILABLE, d.code)
        assertTrue(isRetryable(d))
    }

    @Test
    fun `status and content range helpers`() {
        assertEquals(400, httpStatus(ErrorCodes.INVALID_ARGUMENT))
        assertEquals(503, httpStatus(ErrorCodes.UNAVAILABLE))
        assertEquals(ErrorCodes.NOT_FOUND, codeFromStatus(404))
        assertEquals(ErrorCodes.UNAVAILABLE, codeFromStatus(504))
        assertEquals(0L, RelhubClient.contentRangeStart("bytes 0-99/300000"))
        assertEquals(1000L, RelhubClient.contentRangeStart("bytes 1000-299999/300000"))
        assertEquals(-1L, RelhubClient.contentRangeStart("bytes */300000"))
        assertEquals(-1L, RelhubClient.contentRangeStart(null))
        assertEquals("invalid_argument" to "bad", RelhubClient.parseErrorBody("""{"error":{"code":"invalid_argument","message":"bad"}}"""))
        assertEquals(null to null, RelhubClient.parseErrorBody("<html>nope</html>"))
    }
}
