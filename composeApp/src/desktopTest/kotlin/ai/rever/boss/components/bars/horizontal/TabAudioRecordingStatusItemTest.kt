package ai.rever.boss.components.bars.horizontal

import ai.rever.boss.app.shouldShowBottomBar
import ai.rever.boss.components.plugin.TabAudioRecording
import ai.rever.boss.components.plugin.TabAudioRecordings
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import org.junit.Rule
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class TabAudioRecordingStatusItemTest {
    @get:Rule
    val rule = createComposeRule()

    @Test
    fun `a recording is named, keeps a hidden bar on screen and stops when clicked`() {
        var stops = 0
        var held = false
        lateinit var recording: TabAudioRecording
        recording =
            TabAudioRecording("Max") {
                stops++
                TabAudioRecordings.remove(recording)
            }
        rule.setContent {
            held = recordingKeepsBottomBarVisible()
            // The bar the scaffold would draw with both the setting and focus mode hiding it.
            if (shouldShowBottomBar(heldVisible = held, configuredVisible = false, focusModeRevealed = false)) {
                TabAudioRecordingStatusItem()
            }
        }
        rule.waitForIdle()
        assertFalse(held)

        try {
            TabAudioRecordings.add(recording)
            rule.waitForIdle()
            assertTrue(held)
            rule.onNodeWithText("Max is recording a tab's sound", substring = true).performClick()
            rule.waitForIdle()
        } finally {
            TabAudioRecordings.remove(recording)
        }

        assertEquals(1, stops)
        assertFalse(held)
        rule.onAllNodesWithText("Stop", substring = true).assertCountEquals(0)
    }
}
