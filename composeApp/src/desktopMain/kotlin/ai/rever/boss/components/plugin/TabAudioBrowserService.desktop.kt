package ai.rever.boss.components.plugin

import ai.rever.boss.plugin.browser.BrowserHandle
import ai.rever.boss.plugin.browser.BrowserHandleImpl
import ai.rever.boss.plugin.browser.TabAudioCapture

internal actual suspend fun startHostTabAudioCapture(
    handle: BrowserHandle,
    onEnded: () -> Unit,
): TabAudioCapture? = (handle as? BrowserHandleImpl)?.startTabAudioCapture(onEnded)
