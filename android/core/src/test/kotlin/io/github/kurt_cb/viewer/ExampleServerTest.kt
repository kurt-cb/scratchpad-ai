package io.github.kurt_cb.viewer

import java.io.File
import java.io.IOException
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import org.json.JSONObject
import org.junit.AfterClass
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.BeforeClass
import org.junit.Test

/** The settings and the pinned requests, against the example server this repository holds. */
class ExampleServerTest {
    companion object {
        private lateinit var server: Process
        private lateinit var address: ServerAddress
        private lateinit var pin: String
        private lateinit var token: String
        private lateinit var section: SettingsSection.Items

        @BeforeClass
        @JvmStatic
        fun start() {
            server = ProcessBuilder("python3", File(System.getProperty("repository"), "tools/serve-examples.py").path, "1")
                .redirectError(ProcessBuilder.Redirect.INHERIT).start()
            val (port, code, key) = server.inputStream.bufferedReader().readLine().split(",").first().split(":")
            address = ServerAddress("127.0.0.1", port.toInt())
            pin = key
            val app = JSONObject().put("id", "io.github.kurt-cb.viewer").put("version", "0.1.0").put("platform", "android")
                .put("contract", JSONObject().put("profile", 1).put("channel", 1).put("bridge", 1))
            val paired = PinnedClient(address, pin).request(
                "POST", "/.well-known/viewer/pair",
                json = JSONObject().put("code", code).put("name", "A tablet").put("kind", "android").put("app", app),
            )
            assertEquals(paired.body, 201, paired.status)
            val doc = JSONObject(paired.body)
            token = doc.getString("token")
            section = SettingsSection.of(doc.getJSONObject("profile")) as SettingsSection.Items
        }

        @AfterClass
        @JvmStatic
        fun stop() {
            server.destroy()
            if (!server.waitFor(10, TimeUnit.SECONDS)) server.destroyForcibly()
        }
    }

    private lateinit var settings: ServerSettings

    @Before
    fun open() {
        settings = ServerSettings(PinnedClient(address, pin), token, section.values)
    }

    @Test
    fun theSettingsAreReadAndSetAndARefusalIsSaidInTheServersWords() {
        settings.set("code-life", SettingValue.Chosen("15"))
        assertEquals("a change before the read sends nothing", ServerSettings.State(), settings.state)
        settings.read()
        assertNull(settings.state.words?.words)
        assertTrue(settings.state.canChange)
        assertEquals(SettingValue.On(true), settings.state.values["home-context"])

        settings.set("home-context", SettingValue.On(false))
        assertEquals(SettingValue.On(false), settings.state.values["home-context"])
        settings.set("code-life", SettingValue.Chosen("15"))
        assertEquals(SettingValue.Chosen("15"), settings.state.values["code-life"])
        settings.set("code-life", SettingValue.Chosen("7"))
        assertTrue(settings.state.words!!.words, "is one of" in settings.state.words!!.words)
        assertEquals("a refused value changes nothing", SettingValue.Chosen("15"), settings.state.values["code-life"])

        settings.set("code-tries", SettingValue.Number(1.0))
        assertNull("the next answer clears the refusal", settings.state.words)
        assertTrue("the server's note is kept", "single typing mistake" in settings.state.notes.getValue("code-tries"))
        settings.set("code-tries", SettingValue.Number(11.0))
        assertNotNull("a refusal", settings.state.words)
        assertNotNull("a refusal leaves the note as it was", settings.state.notes["code-tries"])
        settings.set("code-tries", SettingValue.Number(5.0))
        assertEquals("an answer without a note ends it", emptyMap<String, String>(), settings.state.notes)
    }

    @Test
    fun aDeviceWithNoTokenOrOneTheServerDoesntKnowIsToldSo() {
        val none = ServerSettings(PinnedClient(address, pin), null, section.values)
        none.read()
        assertTrue("token" in none.state.words!!.words)
        assertFalse("there's nothing to try again with", none.canTryAgain)

        val client = PinnedClient(address, pin)
        val read = client.request("GET", section.values, "not-a-token")
        assertEquals(401, read.status)
        assertTrue("the server's words: ${read.body}", JSONObject(read.body).getString("error").isNotEmpty())
        val change = JSONObject().put("id", "code-tries").put("value", 4)
        assertEquals(401, client.request("POST", section.values, "not-a-token", change).status)
    }

    @Test
    fun anotherKeyIsSentNothing() {
        val stranger = ServerSettings(PinnedClient(address, "0".repeat(64)), token, section.values)
        stranger.read()
        val problem = stranger.state.words!!
        assertTrue(problem.words, "another key" in problem.words)
        assertFalse("nothing was sent", problem.mayBeDone)
        assertFalse(stranger.state.canChange)
    }

    @Test
    fun aServerThatIsntThereWasSentNothing() {
        val free = ServerSocket(0).use { it.localPort }
        val gone = assertThrows(ViewerError.Words::class.java) {
            PinnedClient(ServerAddress("127.0.0.1", free), pin).request("GET", "/")
        }
        assertTrue(gone.words, "didn't answer" in gone.words)

        // One that isn't a TLS server.
        ServerSocket(0).use { plain ->
            thread(isDaemon = true) {
                plain.accept().use { it.getOutputStream().write("HTTP/1.1 200 OK\r\n\r\n".toByteArray()) }
            }
            val secure = assertThrows(ViewerError.Words::class.java) {
                PinnedClient(ServerAddress("127.0.0.1", plain.localPort), pin).request("GET", "/")
            }
            assertTrue(secure.words, "secure connection" in secure.words || "didn't answer" in secure.words)
        }
    }

    @Test
    fun aChangeWhoseAnswerIsLostMayHaveBeenMade() {
        settings.read()
        ServerSocket(0).use { between ->
            thread(isDaemon = true) { loseTheAnswer(between) }
            val change = JSONObject().put("id", "code-tries").put("value", 7)
            val lost = assertThrows(ViewerError.Unsure::class.java) {
                PinnedClient(ServerAddress("127.0.0.1", between.localPort), pin, timeoutMs = 2_000)
                    .request("POST", section.values, token, change)
            }
            assertTrue(lost.mayBeDone)
        }
        settings.read()
        assertEquals(SettingValue.Number(7.0), settings.state.values["code-tries"])
        settings.set("code-tries", SettingValue.Number(5.0))
    }

    /** Pass one connection on to the server, and nothing back once the handshake's first answer is through. */
    private fun loseTheAnswer(between: ServerSocket) {
        val client = between.accept()
        val server = Socket(address.host, address.port)
        val shaken = AtomicBoolean()
        thread(isDaemon = true) {
            val part = ByteArray(16_384)
            while (true) {
                val n = try { server.getInputStream().read(part) } catch (_: IOException) { -1 }
                if (n < 0) break
                if (!shaken.get()) client.getOutputStream().write(part, 0, n)
            }
        }
        val part = ByteArray(16_384)
        var hello = true
        while (true) {
            val n = try { client.getInputStream().read(part) } catch (_: IOException) { -1 }
            if (n < 0) break
            if (!hello) shaken.set(true)
            hello = false
            server.getOutputStream().write(part, 0, n)
        }
        server.close()
    }

    @Test
    fun onlyAPathOnTheServerIsAsked() {
        for (path in listOf("//elsewhere.example/v", "https://elsewhere.example/v", "v", "/\\elsewhere.example", "/a b")) {
            assertNull(path, address.url(path))
            assertThrows(path, ViewerError.Words::class.java) { PinnedClient(address, pin).request("GET", path, token) }
        }
        assertEquals("https://[fd00::1]:8443/v?a=1", ServerAddress("fd00::1", 8443).url("/v?a=1").toString())
        for (host in listOf("server.local/x@elsewhere.example", "me@elsewhere.example", "fd00::1]@[fd00::2", "a..b", "")) {
            assertNull("a name can't carry more: $host", ServerAddress(host).url("/v"))
        }
        assertEquals("https://my_server.local:443/v", ServerAddress("my_server.local").url("/v").toString())
    }

    /** The contract's path is any printable ASCII but a space and a backslash. */
    @Test
    fun everyPathTheContractAllowsIsAsked() {
        assertEquals("/v%7Bid%7D%7C?q=50%25&r=%20&s%5B%5D=%5E#a%23b", address.url("/v{id}|?q=50%&r=%20&s[]=^#a#b")?.run { "$file#$ref" })
        for (c in '!'..'~') {
            if (c == '\\') continue
            val path = "/nothing-here$c"
            assertEquals(path, 404, PinnedClient(address, pin).request("GET", path, token).status)
        }
        assertEquals("/%2F", address.url("/%2F")?.file)
        assertEquals("/%252", address.url("/%2")?.file)
    }
}
