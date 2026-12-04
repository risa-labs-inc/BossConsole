package ai.rever.boss.app

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

internal object SessionRecoveryNotice {
    data class Notice(
        val archivePath: String?,
    )

    private val mutableNotice = MutableStateFlow<Notice?>(null)
    val current = mutableNotice.asStateFlow()

    fun publish(archivePath: String?) {
        mutableNotice.value = Notice(archivePath)
    }
}
