package ai.rever.boss.components.plugin

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/** One browser tab being recorded, as the user sees it: which plugin, and a way to stop it. */
class TabAudioRecording internal constructor(
    val pluginName: String,
    /** Stops the recording because the user asked. The plugin cannot start it again for that tab. */
    val stop: () -> Unit,
)

/**
 * Every tab BOSS is recording for a plugin right now, in all windows.
 *
 * Process-wide on purpose: the recorded tab may belong to no visible window at all, so every
 * window's bottom bar shows it.
 */
object TabAudioRecordings {
    private val current = MutableStateFlow<List<TabAudioRecording>>(emptyList())
    val active: StateFlow<List<TabAudioRecording>> = current.asStateFlow()

    internal fun add(recording: TabAudioRecording) = current.update { it + recording }

    internal fun remove(recording: TabAudioRecording) = current.update { it - recording }
}
