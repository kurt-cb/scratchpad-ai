package io.github.kurt_cb.viewer

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpRetryException
import java.net.Socket
import java.net.URI
import java.net.URISyntaxException
import java.net.URL
import java.net.UnknownHostException
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLException
import javax.net.ssl.X509ExtendedTrustManager
import org.json.JSONObject

/** A server's host, a name or an address, and its port. */
data class ServerAddress(val host: String, val port: Int = 443) {
    val shown: String get() = if (port == 443) named else "$named:$port"

    private val named: String get() = if (':' in host) "[$host]" else host

    /** A path on this server, over https; null for anything that would lead elsewhere. */
    fun url(path: String): URL? {
        if (!path.startsWith("/") || path.startsWith("//") || '\\' in path) return null
        val authority = "$named:$port"
        return try {
            val uri = URI("https://$authority${encoded(path)}")
            // Java gives no host for a name with an underscore, so a name is checked by itself.
            val ours = if (':' in host) uri.host == named else NAME.matches(host)
            if (ours && uri.rawAuthority == authority) uri.toURL() else null
        } catch (_: URISyntaxException) {
            null
        }
    }

    /** The path with each character that a server may give and Java's URI refuses percent-encoded. */
    private fun encoded(path: String): String = buildString {
        var fragment = false
        path.forEachIndexed { i, c ->
            val whole = when (c) {
                '%' -> ESCAPE.matchesAt(path, i)
                '#' -> !fragment
                else -> c !in REFUSED
            }
            if (c == '#') fragment = true
            if (whole) append(c) else append("%%%02X".format(c.code))
        }
    }

    private companion object {
        val NAME = Regex("[A-Za-z0-9_-]+(\\.[A-Za-z0-9_-]+)*\\.?")
        val ESCAPE = Regex("%[0-9A-Fa-f]{2}")
        const val REFUSED = "\"<>[]^`{|}"
    }
}

/** A server's answer: its status and body. */
data class Answer(val status: Int, val body: String)

/**
 * The app's own requests to one server. Each goes over https to the pinned key, or not at all.
 *
 * The key alone decides, never an authority or the name on the certificate. A redirect isn't
 * followed: its status is the answer.
 *
 * References: docs/DESIGN.md, section 1
 */
class PinnedClient(private val address: ServerAddress, private val pin: String, private val timeoutMs: Int = 20_000) {
    /** One request, or a [ViewerError]. It blocks, so it's never called on the main thread. */
    fun request(method: String, path: String, token: String? = null, json: JSONObject? = null): Answer {
        val url = address.url(path)
            ?: throw ViewerError.Words("The server gave an address that isn't its own: $path")
        val trust = PinTrust(pin)
        val connection = url.openConnection() as HttpsURLConnection
        connection.sslSocketFactory = SSLContext.getInstance("TLS").apply { init(null, arrayOf(trust), null) }.socketFactory
        connection.setHostnameVerifier { _, _ -> true }
        connection.instanceFollowRedirects = false
        connection.useCaches = false
        connection.connectTimeout = timeoutMs
        connection.readTimeout = timeoutMs
        connection.requestMethod = method
        // A body sent again by itself could make a change twice, so it's streamed, on a connection of its own.
        connection.setRequestProperty("Connection", "close")
        if (token != null) connection.setRequestProperty("Authorization", "Bearer $token")
        val body = json?.toString()?.toByteArray()
        if (body != null) {
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json")
            connection.setFixedLengthStreamingMode(body.size)
        }
        try {
            try {
                connection.connect()
            } catch (e: IOException) {
                throw notReached(e, trust.presented)
            }
            try {
                if (body != null) connection.outputStream.use { it.write(body) }
                val status = connection.responseCode
                val stream = if (status >= 400) connection.errorStream else connection.inputStream
                return Answer(status, stream?.use(::text) ?: "")
            } catch (e: HttpRetryException) {
                // Java's own client gives a 401 to a body it can't send again this way, without its words.
                // Android's gives the answer itself.
                return Answer(e.responseCode(), "")
            } catch (e: IOException) {
                throw ViewerError.Unsure("The server at ${address.shown} didn't answer.", NETWORK)
            }
        } finally {
            connection.disconnect()
        }
    }

    private fun text(stream: InputStream): String {
        val kept = ByteArrayOutputStream()
        val part = ByteArray(8192)
        while (true) {
            val n = stream.read(part)
            if (n < 0) return kept.toString("UTF-8")
            kept.write(part, 0, n)
            if (kept.size() > MOST_BYTES) throw ViewerError.Unsure("The server's answer was too long to read.")
        }
    }

    /** A request that never reached the server, in words: nothing was sent. */
    private fun notReached(error: IOException, presented: String?): ViewerError = when {
        presented != null && presented != pin -> ViewerError.Words(
            "The server at ${address.shown} presented another key than the one this app paired with, " +
                "so nothing was sent to it.",
            "If the server was set up again, pair with it again. If not, something else answers there.",
        )
        error is UnknownHostException -> ViewerError.Words(
            "No server called ${address.host} was found.", "Check the name on the server's screen.",
        )
        error is SSLException -> ViewerError.Words(
            "The server at ${address.shown} didn't complete a secure connection.",
            "Check that the name and port are the server's.",
        )
        else -> ViewerError.Words("The server at ${address.shown} didn't answer.", NETWORK)
    }

    private companion object {
        const val NETWORK = "Check that this device is on the server's network."
        const val MOST_BYTES = 1_000_000
    }
}

/** Trusts exactly one key: the SHA-256 of a certificate's public key, in lower-case hex. */
internal class PinTrust(private val pin: String) : X509ExtendedTrustManager() {
    /** The key the server presented, once it has. */
    @Volatile
    var presented: String? = null
        private set

    private fun check(chain: Array<out X509Certificate>?) {
        val leaf = chain?.firstOrNull() ?: throw CertificateException("the server presented no certificate")
        // A public key's encoding is the certificate's SubjectPublicKeyInfo.
        val key = MessageDigest.getInstance("SHA-256").digest(leaf.publicKey.encoded).joinToString("") { "%02x".format(it) }
        presented = key
        if (key != pin) throw CertificateException("the server's key isn't the pinned one")
    }

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = check(chain)

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = refuse()
    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = refuse()
    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = refuse()

    private fun refuse(): Unit = throw CertificateException("this app is never a server")

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}
