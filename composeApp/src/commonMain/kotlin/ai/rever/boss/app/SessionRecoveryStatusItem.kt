package ai.rever.boss.app

import ai.rever.boss.components.bars.horizontal.HoldBottomBar
import ai.rever.boss.components.workspaces.openWorkspaceDirectory
import ai.rever.boss.plugin.ui.BossAlertDialog
import ai.rever.boss.plugin.ui.BossTheme
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.padding
import androidx.compose.material.Text
import androidx.compose.material.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** Remains available after transient status messages disappear, including when preservation failed. */
@Composable
internal fun SessionRecoveryStatusItem() {
    val notice by SessionRecoveryNotice.current.collectAsState()
    val current = notice ?: return
    var showDetails by remember { mutableStateOf(false) }
    Text(
        text = "Session recovery",
        color = BossTheme.colors.alert,
        fontSize = 12.sp,
        modifier = Modifier.clickable { showDetails = true }.padding(horizontal = 8.dp),
    )
    if (showDetails) {
        HoldBottomBar("session-recovery-dialog")
        BossAlertDialog(
            onDismissRequest = { showDetails = false },
            title = { Text("Some saved tabs could not be restored", color = BossTheme.colors.textPrimary) },
            text = {
                Text(
                    if (current.archivePath != null) {
                        "Your original session files were preserved. " +
                            "New work will continue to be saved for recovery. " +
                            "You can inspect the preserved files or restore their Spaces after the missing tab " +
                            "types are available.\n\n${current.archivePath}"
                    } else {
                        "BOSS could not preserve the original recovery files, so automatic session recovery " +
                            "saving is paused to keep them safe. Save new work as named Spaces before quitting. " +
                            "Check disk space and access to your BOSS workspaces folder before restarting."
                    },
                    color = BossTheme.colors.textSecondary,
                )
            },
            confirmButton = {
                TextButton(onClick = { showDetails = false }) {
                    Text("Close", color = BossTheme.colors.signalText)
                }
            },
            dismissButton = {
                current.archivePath?.let { path ->
                    TextButton(onClick = { openWorkspaceDirectory(path) }) {
                        Text("Open preserved files", color = BossTheme.colors.signalText)
                    }
                }
            },
        )
    }
}
