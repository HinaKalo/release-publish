package dev.relhub.market.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * The downloader is the last place before an install, so: resume must splice the
 * right bytes, a mismatch must delete the file, and the destination must only
 * appear complete.
 */
class DownloadTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val pkg = Vectors.packageBytes
    private val sum = Crypto.sha256Hex(pkg)
    private val manifest = Vectors.main
    private val dest by lazy { File(tmp.root, "nightdesk.apk") }
    private val part by lazy { File(tmp.root, "nightdesk.apk.part") }

    private fun client(transport: Transport) =
        RelhubClient("http://relhub.test/release", transport, listOf(Vectors.publicKey))

    @Test
    fun `downloads, verifies and renames into place`() {
        val transport = FakeTransport { _, _, _ ->
            response(bytes = pkg, headers = mapOf("X-Content-SHA256" to sum))
        }
        val progress = mutableListOf<Pair<Long, Long>>()
        val got = client(transport).download(manifest, dest) { done, total -> progress += done to total }

        assertEquals(dest, got)
        assertTrue(dest.isFile)
        assertEquals(pkg.size.toLong(), dest.length())
        assertEquals(sum, Crypto.sha256Hex(dest))
        assertFalse("the part file must be gone", part.exists())
        assertEquals(pkg.size.toLong(), progress.last().first)
        assertEquals(pkg.size.toLong(), progress.last().second)
        val url = transport.calls.single().url
        assertTrue(url.endsWith("/v1/apps/nightdesk/android/releases/10601/download"))
        assertFalse("a first request must not carry a Range", transport.calls.single().headers.containsKey("Range"))
    }

    @Test
    fun `resumes from the part file with Range and If-Range`() {
        val already = 1000
        part.writeBytes(pkg.copyOfRange(0, already))
        val transport = FakeTransport { _, _, headers ->
            assertEquals("bytes=$already-", headers["Range"])
            assertEquals("\"$sum\"", headers["If-Range"])
            response(
                status = 206,
                bytes = pkg.copyOfRange(already, pkg.size),
                headers = mapOf("Content-Range" to "bytes $already-${pkg.size - 1}/${pkg.size}"),
            )
        }
        client(transport).download(manifest, dest)
        assertEquals(sum, Crypto.sha256Hex(dest))
        assertFalse(part.exists())
    }

    @Test
    fun `a resume the server answers out of order restarts the download`() {
        part.writeBytes(pkg.copyOfRange(0, 1000))
        var calls = 0
        val transport = FakeTransport { _, _, headers ->
            calls++
            if (calls == 1) {
                // 206 with the wrong start: the file on disk cannot be trusted.
                response(status = 206, bytes = pkg, headers = mapOf("Content-Range" to "bytes 0-${pkg.size - 1}/${pkg.size}"))
            } else {
                assertFalse("the retry must start at zero", headers.containsKey("Range"))
                response(status = 200, bytes = pkg)
            }
        }
        client(transport).download(manifest, dest)
        assertEquals(sum, Crypto.sha256Hex(dest))
        assertEquals(2, calls)
    }

    @Test
    fun `a bad checksum deletes everything and installs nothing`() {
        val corrupt = pkg.copyOf()
        corrupt[corrupt.size / 2] = (corrupt[corrupt.size / 2].toInt() xor 0xff).toByte()
        val transport = FakeTransport { _, _, _ -> response(bytes = corrupt) }
        val failed = runCatching { client(transport).download(manifest, dest) }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.CHECKSUM, failed.code)
        assertFalse(dest.exists())
        assertFalse(part.exists())
    }

    @Test
    fun `a server that names another build is refused before the body is read`() {
        val transport = FakeTransport { _, _, _ ->
            response(bytes = pkg, headers = mapOf("X-Content-SHA256" to "0".repeat(64)))
        }
        val failed = runCatching { client(transport).download(manifest, dest) }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.CHECKSUM, failed.code)
        assertFalse(dest.exists())
    }

    @Test
    fun `an already verified file is not downloaded again`() {
        dest.writeBytes(pkg)
        val transport = FakeTransport { _, _, _ -> error("no request expected") }
        val progress = mutableListOf<Pair<Long, Long>>()
        client(transport).download(manifest, dest) { done, total -> progress += done to total }
        assertTrue(transport.calls.isEmpty())
        assertEquals(listOf(pkg.size.toLong() to pkg.size.toLong()), progress)
    }

    @Test
    fun `a client error is final and not retried`() {
        val transport = FakeTransport { _, _, _ -> response(404, text = """{"error":{"code":"not_found","message":"no such release"}}""") }
        val failed = runCatching { client(transport).download(manifest, dest) }.exceptionOrNull() as RelhubException
        assertEquals(ErrorCodes.NOT_FOUND, failed.code)
        assertEquals(1, transport.calls.size)
    }

    @Test
    fun `downloadRelease uses the record's own path`() {
        val release = Release(
            app = "nightdesk", platform = "android", versionCode = 10300, versionName = "1.3.0",
            file = "nightdesk-1.3.0.apk", size = pkg.size.toLong(), sha256 = sum,
            notes = "", publishedAt = "2026-10-01T06:00:00Z", yanked = false, yankReason = "",
        )
        val transport = FakeTransport { _, _, _ -> response(bytes = pkg) }
        client(transport).downloadRelease(release, dest)
        assertTrue(transport.calls.single().url.endsWith("/v1/apps/nightdesk/android/releases/10300/download"))
        assertEquals(sum, Crypto.sha256Hex(dest))
    }
}
