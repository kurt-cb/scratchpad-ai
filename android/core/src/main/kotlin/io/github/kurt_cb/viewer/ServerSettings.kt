package io.github.kurt_cb.viewer

import org.json.JSONException
import org.json.JSONObject

/** A server setting's value: on or off, the value of one of its choices, or a number. */
sealed interface SettingValue {
    val json: Any

    data class On(val on: Boolean) : SettingValue {
        override val json: Any get() = on
    }

    data class Chosen(val value: String) : SettingValue {
        override val json: Any get() = value
    }

    data class Number(val value: Double) : SettingValue {
        override val json: Any get() = value
    }
}

/**
 * The values of the settings a server declares for its section of Settings: read when the section
 * opens, and set one at a time, through the pinned key and with the device's token.
 *
 * A refusal is said in the server's words, and the values stay as they were. After a change with no
 * answer the app can read, the server may have made it all the same, so the values are read again. So
 * are they when the app comes back in front, since they may have been changed elsewhere meanwhile.
 *
 * Every call that asks the server blocks until it's done, so none is made on the main thread.
 * [changed] is told each new [State], on the thread that made it, in the order they were made and one
 * at a time. The next one waits for it to return, so it asks nothing of these settings itself, and
 * waits for no thread that does.
 *
 * References: docs/DESIGN.md, section 2, "Settings and About"
 */
class ServerSettings(
    private val token: String?,
    private val changed: (State) -> Unit = {},
    private val ask: (change: JSONObject?) -> Answer,
) {
    /** What the section shows. */
    data class State(
        val values: Map<String, SettingValue> = emptyMap(),
        /** The server's own words about a setting as it stands now, by setting id, shown under it. */
        val notes: Map<String, String> = emptyMap(),
        val words: ViewerError? = null,
        /** The setting being set now, if any. */
        val setting: String? = null,
        /** Whether the values are the server's: until then none can be changed. */
        val answered: Boolean = false,
    ) {
        val canChange: Boolean get() = answered && setting == null
    }

    constructor(client: PinnedClient, token: String?, values: String, changed: (State) -> Unit = {}) :
        this(token, changed, { change -> client.request(if (change == null) "GET" else "POST", values, token, change) })

    @Volatile
    var state = State()
        private set

    /** Counts the times the values shown may have gone old, so an answer asked for before one doesn't count. */
    private var age = 0

    /** Held while the server is asked, so its answers are kept in the order they were asked for. */
    private val asking = Any()

    /** Held while a new state is made and told, so none is told after a newer one. */
    private val telling = Any()

    /** Whether to offer reading the values again: they weren't read, and this device can ask. */
    val canTryAgain: Boolean get() = canTryAgain(state)

    private fun canTryAgain(now: State) = token != null && !now.answered && now.words != null

    /** Read every setting's value. */
    fun read() {
        val problem = outcome(null)
        become { it.copy(words = problem) }
    }

    /**
     * The app came back in front with the section open: read the values again. None can be changed until
     * the server answers, so a step is never taken from an old number. One being set now ends with the
     * values as they are, so it isn't asked for twice.
     */
    fun cameBack() {
        if (become(unless = { it.setting != null }) { age += 1; it.copy(answered = false) }) read()
    }

    /**
     * Read the values again, as the person asked. The reason goes while the server is asked, so it's
     * asked once at a time.
     */
    fun tryAgain() {
        if (become(unless = { !canTryAgain(it) }) { it.copy(words = null) }) read()
    }

    /**
     * Set one setting. The values shown are the server's answer, or as before when it refused. Nothing is
     * sent before the values have been read, or while another is being set.
     *
     * When it isn't known whether the server made the change, the values are read again: what went wrong
     * is said until they show the change made.
     */
    fun set(id: String, value: SettingValue) {
        if (!become(unless = { !it.canChange }) { it.copy(setting = id) }) return
        var problem: ViewerError? = null
        try {
            problem = outcome(JSONObject().put("id", id).put("value", value.json))
            if (problem?.mayBeDone == true && outcome(null) == null && state.values[id] == value) problem = null
        } finally {
            become { it.copy(words = problem, setting = null) }
        }
    }

    /** Ask the server, and keep the values and notes it answers; or why there are none, in words. */
    private fun outcome(change: JSONObject?): ViewerError? {
        if (token == null) {
            return ViewerError.Words(
                "This device doesn't hold this pairing's token, so its server's settings can't be read.",
                "Pair again, with the code the server shows.",
            )
        }
        synchronized(asking) {
            val asked = synchronized(this) { age }
            try {
                val answer = ask(change)
                if (answer.status != 200) throw ViewerError.refusal(answer.body, answer.status)
                val values = values(answer.body)
                val notes = notes(answer.body)
                become { it.copy(values = values, notes = notes, answered = it.answered || asked == age) }
                return null
            } catch (e: ViewerError) {
                return e
            }
        }
    }

    /** Take a new state, unless it isn't the time for it; whether it was taken. */
    private fun become(unless: (State) -> Boolean = { false }, next: (State) -> State): Boolean {
        synchronized(telling) {
            val now = synchronized(this) {
                if (unless(state)) return false
                next(state).also { state = it }
            }
            changed(now)
        }
        return true
    }

    companion object {
        /**
         * The values in a server's answer, by setting id: a boolean for a toggle, a string for a choice, a
         * number for a number. Any other is left out.
         */
        fun values(body: String): Map<String, SettingValue> {
            val listed = document(body)?.opt("values") as? JSONObject
                ?: throw ViewerError.Unsure("The server's answer about its settings isn't the contract's.")
            return listed.keys().asSequence().mapNotNull { id ->
                val value = when (val given = listed.opt(id)) {
                    is Boolean -> SettingValue.On(given)
                    is String -> SettingValue.Chosen(given)
                    is Number -> given.toDouble().takeIf { it.isFinite() }?.let { SettingValue.Number(it) }
                    else -> null
                }
                value?.let { id to it }
            }.toMap()
        }

        /** The notes in a server's answer, by setting id: none when it has none, and never one with no words. */
        fun notes(body: String): Map<String, String> {
            val listed = document(body)?.opt("notes") as? JSONObject ?: return emptyMap()
            return listed.keys().asSequence().mapNotNull { id ->
                (listed.opt(id) as? String)?.takeIf { it.isNotEmpty() }?.let { id to it }
            }.toMap()
        }

        private fun document(body: String): JSONObject? = try {
            JSONObject(body)
        } catch (_: JSONException) {
            null
        }
    }
}
