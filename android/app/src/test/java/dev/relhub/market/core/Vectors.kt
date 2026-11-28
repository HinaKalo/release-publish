package dev.relhub.market.core

import org.json.JSONObject

/**
 * The fixtures written by `go run ./android/tools/genvectors` — the real
 * relproto types, signed with a fixed key by Go's crypto/ed25519. Nothing here
 * is hand-written: the Kotlin side has to arrive at the same bytes.
 */
object Vectors {

    private val root: JSONObject by lazy {
        val stream = Vectors::class.java.getResourceAsStream("/relhub-vectors.json")
            ?: error("relhub-vectors.json is missing; run go run ./android/tools/genvectors > app/src/test/resources/relhub-vectors.json")
        JSONObject(stream.use { it.readBytes().toString(Charsets.UTF_8) })
    }

    val fixtures: JSONObject get() = root.getJSONObject("fixtures")

    class ValidVector(
        val name: String,
        val publicKey: ByteArray,
        val message: ByteArray,
        val signature: ByteArray,
    )

    val valid: List<ValidVector> by lazy {
        val list = root.getJSONArray("valid")
        (0 until list.length()).map { i ->
            val o = list.getJSONObject(i)
            ValidVector(
                name = o.getString("name"),
                publicKey = hex(o.getString("publicKeyHex")),
                message = hex(o.getString("messageHex")),
                signature = hex(o.getString("signatureHex")),
            )
        }
    }

    /** The Ed25519 key that signed the fixtures, as base64 (as `/v1/info` would show it). */
    val publicKeyBase64: String get() = fixtures.getString("publicKey")

    val publicKey: ByteArray get() = java.util.Base64.getDecoder().decode(publicKeyBase64)

    fun manifest(name: String): Manifest = Manifest.parse(JSONObject(fixtures.getString(name)))

    val main: Manifest get() = manifest("main")
    val beta: Manifest get() = manifest("beta")
    val otherApp: Manifest get() = manifest("otherApp")
    val unsigned: Manifest get() = manifest("unsigned")

    /** JSON text of one of the canned answers ("info", "apps", "check", …). */
    fun answer(name: String): String = fixtures.getString(name)

    /** Byte i of the fixture package is i mod 251, exactly like the Go generator. */
    val packageBytes: ByteArray by lazy { ByteArray(fixtures.getInt("packageSize")) { (it % 251).toByte() } }

    fun hex(s: String): ByteArray {
        if (s.isEmpty()) return ByteArray(0)
        require(s.length % 2 == 0) { "odd hex length" }
        return ByteArray(s.length / 2) { i -> ((Character.digit(s[2 * i], 16) shl 4) + Character.digit(s[2 * i + 1], 16)).toByte() }
    }
}
