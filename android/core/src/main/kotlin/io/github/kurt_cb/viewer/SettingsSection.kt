package io.github.kurt_cb.viewer

import java.util.Locale
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.pow
import org.json.JSONArray
import org.json.JSONObject

/**
 * The server's section of Settings, from its profile: a page of its own, or the settings it declares
 * and where their values are read and set.
 *
 * References: docs/DESIGN.md, section 2, "Settings and About"
 */
sealed interface SettingsSection {
    data class Page(val path: String) : SettingsSection
    data class Items(val settings: List<Setting>, val values: String) : SettingsSection

    companion object {
        private const val MOST = 8

        /**
         * A profile's section, or null when it has none. A section that is neither a page nor settings,
         * or is both, is left out, and so is a setting the app can't show.
         */
        fun of(profile: JSONObject): SettingsSection? {
            val listed = profile.opt("settings") as? JSONObject ?: return null
            if (listed.has("path")) {
                if (listed.has("items") || listed.has("values")) return null
                return (listed.opt("path") as? String)?.let(::Page)
            }
            val items = listed.opt("items") as? JSONArray ?: return null
            val values = listed.opt("values") as? String ?: return null
            val usable = (0 until items.length()).mapNotNull { (items.opt(it) as? JSONObject)?.let(Setting::of) }
                .distinctBy { it.id }.take(MOST)
            return if (usable.isEmpty()) null else Items(usable, values)
        }
    }
}

/** One setting a server declares: on or off, one of a few choices, or a number in steps. */
data class Setting(val id: String, val label: String, val kind: Kind, val help: String?) {
    sealed interface Kind {
        data object Toggle : Kind
        data class OneOf(val choices: List<Choice>) : Kind
        data class Number(val steps: Steps) : Kind
    }

    data class Choice(val value: String, val label: String)

    companion object {
        /** A setting as the profile lists it, or null for one the app can't show. */
        fun of(listed: JSONObject): Setting? {
            val id = listed.opt("id") as? String ?: return null
            val label = listed.opt("label") as? String ?: return null
            val kind = when (listed.opt("kind")) {
                "toggle" -> Kind.Toggle
                "choice" -> choices(listed.opt("choices") as? JSONArray)?.let(Kind::OneOf)
                "number" -> steps(listed)?.let(Kind::Number)
                else -> null
            } ?: return null
            return Setting(id, label, kind, listed.opt("help") as? String)
        }

        private fun choices(listed: JSONArray?): List<Choice>? {
            if (listed == null || listed.length() < 2) return null
            return (0 until listed.length()).map {
                val choice = listed.opt(it) as? JSONObject ?: return null
                Choice(choice.opt("value") as? String ?: return null, choice.opt("label") as? String ?: return null)
            }
        }

        private fun steps(listed: JSONObject): Steps? {
            fun number(name: String) = (listed.opt(name) as? Number)?.toDouble()?.takeIf { it.isFinite() }
            val min = number("min") ?: return null
            val max = number("max") ?: return null
            val step = number("step") ?: return null
            if (step <= 0 || max <= min) return null
            return Steps(min, max, step, (listed.opt("unit") as? String)?.takeIf { it.isNotEmpty() })
        }
    }
}

/** A number's least and greatest values, its step, and the words after it. */
data class Steps(val min: Double, val max: Double, val step: Double, val unit: String?) {
    /** The decimals a value on the steps can have: the step's, or min's if it has more. */
    val decimals: Int get() = max(fewestDecimals(step), fewestDecimals(min))

    /**
     * A value as the person reads it, with its unit; empty until the value is read. It has as many
     * decimals as the steps have, or more when the value itself needs them.
     */
    fun said(value: Double?): String {
        if (value == null || !value.isFinite()) return ""
        val places = max(decimals, fewestDecimals(value))
        // Adding 0.0 makes a negative zero a plain one.
        val text = String.format(Locale.ROOT, "%.${places}f", value + 0.0)
        return if (unit == null) text else "$text $unit"
    }

    /**
     * The value on the steps nearest to [value]: min and a whole number of steps, no more than max,
     * with the steps' own decimals, so adding a step of 0.1 to 0.2 gives 0.3.
     */
    fun snapped(value: Double): Double {
        if (!value.isFinite()) return min
        val most = floor((max - min) / step + 1e-9)
        val count = nearest((value - min) / step).coerceIn(0.0, most)
        val scale = 10.0.pow(decimals)
        return nearest((min + count * step) * scale) / scale + 0.0
    }

    companion object {
        /** The nearest whole number, a half going away from zero. */
        private fun nearest(value: Double): Double =
            if (value < 0) -floor(-value + 0.5) else floor(value + 0.5)

        /** The fewest decimals, up to 6, that write [value] without losing it. */
        private fun fewestDecimals(value: Double): Int = (0 until 6).firstOrNull { places ->
            val scaled = value * 10.0.pow(places)
            abs(scaled - nearest(scaled)) <= 1e-9 * max(1.0, abs(scaled))
        } ?: 6
    }
}
