package io.github.kurt_cb.viewer

import org.json.JSONException
import org.json.JSONObject

/** Why something didn't work, in words a person reads, and what to do about it. */
sealed class ViewerError(val words: String, val fix: String?) : Exception(words) {
    /** What was asked wasn't done. */
    class Words(words: String, fix: String? = null) : ViewerError(words, fix)

    /** A server's own refusal, with its HTTP status. */
    class Refused(val status: Int, words: String, fix: String? = null) : ViewerError(words, fix)

    /** No answer the app can read came, so the server may have done what was asked all the same. */
    class Unsure(words: String, fix: String? = null) : ViewerError(words, fix)

    /**
     * Whether the server may have done what was asked, though this came of it. A gateway's 502 or 504
     * says nothing of the server behind it.
     */
    val mayBeDone: Boolean
        get() = when (this) {
            is Unsure -> true
            is Refused -> status == 502 || status == 504
            is Words -> false
        }

    companion object {
        /** A server's refusal, `{"ok": false, "error", "fix"}`, as it gives it; or its status in words. */
        fun refusal(body: String, status: Int): ViewerError {
            val doc = try {
                JSONObject(body)
            } catch (_: JSONException) {
                null
            }
            val error = (doc?.opt("error") as? String)?.takeIf { it.isNotEmpty() }
                ?: return Refused(status, "The server answered $status, and said nothing more.")
            return Refused(status, error, doc.opt("fix") as? String)
        }
    }
}
