package io.github.kurt_cb.viewer

import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ServerSettingsTest {
    private fun number(value: Double) = SettingValue.Number(value)

    private fun values(tries: Double) = Answer(200, """{"ok": true, "values": {"tries": $tries}}""")

    @Test
    fun aChangeWithNoAnswerReadsTheValuesAgain() {
        var kept = 5.0
        var makes = true
        var reads = true
        var comes: () -> Answer = { throw ViewerError.Unsure("The server didn't answer.") }
        val asked = mutableListOf<String>()
        val settings = ServerSettings("EXAMPLE-token") { change ->
            asked += if (change == null) "read" else "set"
            when {
                change != null -> {
                    if (makes) kept = change.getDouble("value")
                    comes()
                }
                reads -> values(kept)
                else -> throw ViewerError.Words("The server isn't there.")
            }
        }
        settings.read()
        settings.set("tries", number(4.0))
        assertEquals(listOf("read", "set", "read"), asked)
        assertEquals(number(4.0), settings.state.values["tries"])
        assertNull("the values show the change made", settings.state.words)

        makes = false
        settings.set("tries", number(3.0))
        assertEquals("the server's value, read again", number(4.0), settings.state.values["tries"])
        assertEquals("a change not made is still said", "The server didn't answer.", settings.state.words?.words)

        makes = true
        comes = { Answer(200, "not the contract's") }
        settings.set("tries", number(2.0))
        assertEquals("an answer the app can't read is no answer", number(2.0), settings.state.values["tries"])
        assertNull(settings.state.words)

        comes = { Answer(502, """{"ok": false, "error": "Nothing behind it answered."}""") }
        reads = false
        settings.set("tries", number(1.0))
        assertEquals("with no values read, they stay as they were", number(2.0), settings.state.values["tries"])
        assertEquals("the change's own words", "Nothing behind it answered.", settings.state.words?.words)
        assertTrue(settings.state.canChange)

        asked.clear()
        comes = { Answer(400, """{"ok": false, "error": "Not that."}""") }
        settings.set("tries", number(9.0))
        assertEquals("a refusal is an answer, so nothing is read again", listOf("set"), asked)
        assertEquals("Not that.", settings.state.words?.words)
    }

    @Test
    fun theValuesAreReadAgainWhenTheAppComesBack() {
        var kept = 1.0
        var answers = true
        val asked = mutableListOf<String>()
        val seen = mutableListOf<ServerSettings.State>()
        val settings = ServerSettings("EXAMPLE-token", { seen += it }) { change ->
            asked += if (change == null) "read" else "set"
            if (!answers) throw ViewerError.Words("The server didn't answer.")
            if (change != null) kept = change.getDouble("value")
            values(kept)
        }
        settings.read()
        kept = 7.0
        seen.clear()
        settings.cameBack()
        assertFalse("nothing can be changed while the server is asked", seen.first().canChange)
        assertEquals("changed elsewhere while the app was away", number(7.0), settings.state.values["tries"])
        assertTrue(settings.state.canChange)
        answers = false
        settings.cameBack()
        assertFalse("the number on the screen may be old", settings.state.canChange)
        settings.set("tries", number(2.0))
        assertEquals("nothing is set from a number that may be old", listOf("read", "read", "read"), asked)
        assertTrue(settings.canTryAgain)
        settings.tryAgain()
        assertEquals("the server is asked again", 4, asked.size)
        assertEquals("The server didn't answer.", settings.state.words?.words)
        answers = true
        settings.tryAgain()
        assertNull(settings.state.words)
        assertTrue(settings.state.canChange)
        settings.tryAgain()
        assertEquals("nothing is left to try", 5, asked.size)
        settings.set("tries", number(8.0))
        assertEquals(8.0, kept, 0.0)
    }

    @Test
    fun aChangeIsMadeOnceWhileAnotherIsBeingMade() {
        lateinit var settings: ServerSettings
        val asked = mutableListOf<String>()
        settings = ServerSettings("EXAMPLE-token") { change ->
            asked += if (change == null) "read" else "set"
            if (change != null) {
                assertEquals("tries", settings.state.setting)
                settings.set("tries", number(9.0))
                settings.cameBack()
            }
            values(change?.getDouble("value") ?: 1.0)
        }
        settings.read()
        settings.set("tries", number(2.0))
        assertEquals(listOf("read", "set"), asked)
        assertEquals(number(2.0), settings.state.values["tries"])
        assertNull(settings.state.setting)
    }

    @Test
    fun anAnswerAskedForBeforeTheAppCameBackDoesntCount() {
        lateinit var settings: ServerSettings
        var reads = 0
        settings = ServerSettings("EXAMPLE-token") {
            reads += 1
            val turn = reads
            if (turn == 1) settings.cameBack()
            if (turn == 2) throw ViewerError.Words("The server isn't there.")
            values(1.0)
        }
        settings.read()
        assertEquals(2, reads)
        assertFalse(settings.state.canChange)
    }

    @Test
    fun aStateIsNeverToldAfterANewerOne() {
        lateinit var settings: ServerSettings
        val telling = CountDownLatch(1)
        val newer = CountDownLatch(1)
        val old = Collections.synchronizedList(mutableListOf<ServerSettings.State>())
        settings = ServerSettings("EXAMPLE-token", { told ->
            if (telling.count > 0) {
                telling.countDown()
                newer.await(500, TimeUnit.MILLISECONDS)
            } else {
                newer.countDown()
            }
            if (told !== settings.state) old += told
        }) { values(1.0) }
        val reading = thread { settings.read() }
        assertTrue(telling.await(10, TimeUnit.SECONDS))
        val back = thread { settings.cameBack() }
        reading.join(10_000)
        back.join(10_000)
        assertFalse("both have ended", reading.isAlive || back.isAlive)
        assertEquals(emptyList<ServerSettings.State>(), old)
        assertTrue(settings.state.canChange)
    }

    @Test
    fun aValueIsABooleanAStringOrANumberAndNothingElse() {
        assertEquals(
            mapOf("a" to SettingValue.On(true), "b" to SettingValue.Chosen("15"), "c" to number(1.0), "e" to number(2.5)),
            ServerSettings.values("""{"ok": true, "values": {"a": true, "b": "15", "c": 1, "d": [1], "e": 2.5, "f": null}}"""),
        )
        assertEquals(
            mapOf("a" to "Words."),
            ServerSettings.notes("""{"ok": true, "values": {}, "notes": {"a": "Words.", "b": 1, "c": ""}}"""),
        )
        assertEquals(emptyMap<String, String>(), ServerSettings.notes("""{"ok": true, "values": {}}"""))
        assertThrows(ViewerError.Unsure::class.java) { ServerSettings.values("""{"ok": true}""") }
        assertEquals("""{"value":3}""", JSONObject().put("value", number(3.0).json).toString())
    }
}
