package io.github.kurt_cb.viewer

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class SettingsSectionTest {
    private fun profile(name: String) = JSONObject(File(System.getProperty("repository"), "schema/$name").readText())

    private fun section(settings: String) = SettingsSection.of(JSONObject("""{"settings": $settings}"""))

    @Test
    fun theServersSettingsAreRead() {
        val section = SettingsSection.of(profile("examples/profile.example-server.json")) as SettingsSection.Items
        assertEquals("/viewer/settings", section.values)
        assertEquals(listOf("home-context", "code-life", "code-tries"), section.settings.map { it.id })
        assertEquals(Setting.Kind.Toggle, section.settings[0].kind)
        assertNotNull(section.settings[0].help)
        assertEquals(
            Setting.Kind.OneOf(listOf("5", "15", "30").map { Setting.Choice(it, "$it minutes") }),
            section.settings[1].kind,
        )
        assertEquals(Setting.Kind.Number(Steps(1.0, 10.0, 1.0, "tries")), section.settings[2].kind)
        assertNull(SettingsSection.of(profile("examples/profile.minimal.json")))
    }

    @Test
    fun aSectionTheAppCantShowIsLeftOut() {
        for (name in listOf("settings-path-and-items", "setting-choice-without-choices", "setting-number-without-step",
            "setting-number-max-not-above-min")) {
            val listed = profile("not-valid/profile.$name.json")
            assertNotNull(name, listed.opt("settings"))
            assertNull(name, SettingsSection.of(listed))
        }
    }

    @Test
    fun aKindTheAppDoesntKnowLeavesOutThatSettingAlone() {
        val section = section(
            """{"values": "/v", "items": [
                {"id": "a", "label": "A", "kind": "colour"},
                {"id": "b", "label": "B", "kind": "toggle"},
                {"id": "b", "label": "Again", "kind": "toggle"},
                {"id": "c", "label": 3, "kind": "toggle"}]}""",
        )
        assertEquals(SettingsSection.Items(listOf(Setting("b", "B", Setting.Kind.Toggle, null)), "/v"), section)
        assertEquals(SettingsSection.Page("/mine"), section("""{"path": "/mine"}"""))
        assertNull(section("""{"items": [{"id": "b", "label": "B", "kind": "toggle"}]}"""))
        val many = (1..9).joinToString(",") { """{"id": "s$it", "label": "S", "kind": "toggle"}""" }
        assertEquals(8, (section("""{"values": "/v", "items": [$many]}""") as SettingsSection.Items).settings.size)
    }

    @Test
    fun aNumberIsSaidWithItsUnitAndStaysOnItsSteps() {
        val tries = Steps(1.0, 10.0, 1.0, "tries")
        assertEquals("5 tries", tries.said(5.0))
        assertEquals("nothing until the value is read", "", tries.said(null))
        assertEquals("0.5", Steps(0.0, 1.0, 0.5, null).said(0.5))

        val margin = Steps(0.0, 2.0, 0.1, "m")
        assertNotEquals("a stepper's sum leaves the steps", 0.3, 0.2 + 0.1, 0.0)
        assertEquals(0.3, margin.snapped(0.2 + 0.1), 0.0)
        assertEquals("0.3 m", margin.said(0.2 + 0.1))
        assertEquals("said with the step's decimals", "1.0 m", margin.said(1.0))
        assertEquals("0.0 m", margin.said(-0.0))
        assertEquals(0.3, margin.snapped(0.34), 0.0)
        assertEquals("never past max", 2.0, margin.snapped(2.04), 0.0)
        assertEquals("never below min", 0.0, margin.snapped(-1.0), 0.0)
        assertEquals("a value off the steps is said as it is", "0.25 m", margin.said(0.25))
        val offset = Steps(0.05, 1.0, 0.1, null)
        assertEquals(0.25, offset.snapped(0.05 + 0.1 + 0.1), 0.0)
        assertEquals("the last step at or under max", 0.95, offset.snapped(1.0), 0.0)
    }
}
