package ai.rever.boss.components.bars.horizontal

import ai.rever.boss.components.plugin.TabAudioRecordings
import ai.rever.boss.plugin.ui.BossTheme
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * Shows that BOSS is recording a browser tab for a plugin, and stops it when clicked.
 *
 * Nothing while nothing is recorded. The scaffold keeps the bar on screen meanwhile
 * ([recordingKeepsBottomBarVisible]), whatever focus mode or the appearance settings say.
 */
@Composable
internal fun TabAudioRecordingStatusItem() {
    val recordings by TabAudioRecordings.active.collectAsState()
    recordings.forEach { recording ->
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier =
                Modifier
                    .clickable(onClickLabel = "Stop recording", onClick = recording.stop)
                    .padding(horizontal = 8.dp),
        ) {
            Box(Modifier.size(7.dp).background(BossTheme.colors.alert, CircleShape))
            Spacer(Modifier.width(5.dp))
            Text(
                text = "${recording.pluginName} is recording a tab's sound",
                fontSize = 11.sp,
                color = BossTheme.colors.alert,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Spacer(Modifier.width(6.dp))
            Text(text = "Stop", fontSize = 11.sp, color = BossTheme.colors.textSecondary, maxLines = 1)
        }
    }
}

/** Whether the bar shows something the user must see now, whatever the settings hide. */
@Composable
internal fun statusKeepsBottomBarVisible(): Boolean {
    val setup = setupKeepsBottomBarVisible()
    val recording = recordingKeepsBottomBarVisible()
    return setup || recording
}

/** A recording the user cannot see is not allowed, so it outranks a hidden bar. */
@Composable
internal fun recordingKeepsBottomBarVisible(): Boolean {
    val recordings by TabAudioRecordings.active.collectAsState()
    return recordings.isNotEmpty()
}
