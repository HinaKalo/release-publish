package dev.relhub.market.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The rules a market row follows: newer version, forced floor, first install,
 * and the market updating itself. No device, no network.
 */
class DecisionsTest {

    private fun offered(code: Long, min: Long = 0) =
        ChannelInfo(code, "1.0.0", 100, "0".repeat(64), min, "2026-10-27T06:00:00Z", "")

    @Test
    fun `state matrix`() {
        assertEquals(OfferState.UNAVAILABLE, Decisions.state(null, null))
        assertEquals(OfferState.UNAVAILABLE, Decisions.state(null, 5))
        assertEquals(OfferState.NOT_INSTALLED, Decisions.state(offered(100), null))
        assertEquals(OfferState.UP_TO_DATE, Decisions.state(offered(100), 100))
        assertEquals(OfferState.UP_TO_DATE, Decisions.state(offered(100), 101))
        assertEquals(OfferState.UPDATE, Decisions.state(offered(100), 99))
        assertEquals(OfferState.MANDATORY, Decisions.state(offered(100, min = 100), 99))
        assertEquals(OfferState.UPDATE, Decisions.state(offered(100, min = 99), 99))
    }

    @Test
    fun `offer prefers the chosen channel then stable`() {
        val app = AppInfo(
            id = "nightdesk", name = "NightDesk", description = "", createdAt = "",
            platforms = listOf(
                PlatformInfo("android", mapOf("beta" to offered(200), "stable" to offered(100))),
            ),
        )
        assertEquals(200L, Decisions.offer(app, "android", "beta", null).release!!.versionCode)
        assertEquals(100L, Decisions.offer(app, "android", "stable", null).release!!.versionCode)
        // An app without the platform still shows up, just with nothing installable.
        val pcOnly = app.copy(platforms = listOf(PlatformInfo("win-x64", mapOf("stable" to offered(100)))))
        assertEquals(OfferState.UNAVAILABLE, Decisions.offer(pcOnly, "android", "stable", null).state)
    }

    @Test
    fun `self update needs a newer signed build`() {
        val current = Vectors.main // code 10601
        assertEquals(SelfUpdate.NONE, Decisions.selfUpdate(current, 10601))
        assertEquals(SelfUpdate.NONE, Decisions.selfUpdate(current, 20000))
        val update = Decisions.selfUpdate(current, 10000)
        assertTrue(update.available)
        assertTrue("minVersionCode 10000 is above 9000 only", !update.mandatory)
        val mandatory = Decisions.selfUpdate(current, 9999)
        assertTrue(mandatory.available)
        assertTrue(mandatory.mandatory)
        assertEquals(current.sha256, mandatory.manifest!!.sha256)
        // An empty app id (a manifest that names nothing) is never an update.
        assertFalse(Decisions.selfUpdate(current.copy(app = ""), 1).available)
        assertNull(Decisions.selfUpdate(current, 10601).manifest)
    }

    @Test
    fun `staged packages are one file per app and version`() {
        val dir = File("/tmp/relhub-test")
        val file = Decisions.packageFile(dir, "nightdesk", 10601)
        assertEquals(File(File(dir, "nightdesk"), "nightdesk-10601.apk"), file)
        assertFalse(file == Decisions.packageFile(dir, "nightdesk", 10602))
    }
}
