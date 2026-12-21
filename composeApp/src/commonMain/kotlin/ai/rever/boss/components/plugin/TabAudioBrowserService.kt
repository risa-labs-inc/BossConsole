package ai.rever.boss.components.plugin

import ai.rever.boss.plugin.browser.BrowserConfig
import ai.rever.boss.plugin.browser.BrowserHandle
import ai.rever.boss.plugin.browser.BrowserService
import ai.rever.boss.plugin.browser.TabAudioCapture
import ai.rever.boss.utils.logging.BossLogger
import ai.rever.boss.utils.logging.LogCategory
import java.util.Collections
import java.util.WeakHashMap

/**
 * Plugins that may record a tab they opened. Everybody else gets the ordinary browser service,
 * where it is unsupported. A list in the host and not a manifest permission, because a manifest is
 * written by the plugin: being able to record people is ours to give.
 */
private val TAB_AUDIO_PLUGINS = setOf("ai.rever.boss.plugin.dynamic.max")

internal fun mayRecordTabAudio(pluginId: String): Boolean = pluginId in TAB_AUDIO_PLUGINS

/**
 * Starts recording exactly [handle]'s browser. [onEnded] runs once when that recording is over for
 * any reason, and also when it never started.
 */
internal expect suspend fun startHostTabAudioCapture(
    handle: BrowserHandle,
    onEnded: () -> Unit,
): TabAudioCapture?

/**
 * The browser service of one plugin that may record.
 *
 * It records only a browser this instance created, and only if the plugin asked for that when it
 * created it. An instance lasts from the plugin's registration to its unregistration: [shutDown]
 * ends every recording and lets none begin, also one that was starting at that moment.
 */
internal class TabAudioBrowserService(
    private val delegate: BrowserService,
    private val pluginId: String,
    private val pluginName: String,
    private val start: suspend (BrowserHandle, () -> Unit) -> TabAudioCapture? = ::startHostTabAudioCapture,
) : BrowserService by delegate {
    private val logger = BossLogger.forComponent("TabAudio")
    private val lock = Any()

    // Weak: a handle the plugin forgot to dispose must not be kept alive by its permission.
    private val recordable = Collections.newSetFromMap(WeakHashMap<BrowserHandle, Boolean>())
    private val attempts = mutableSetOf<Attempt>()
    private var shutDown = false

    override val supportsTabAudioCapture: Boolean get() = synchronized(lock) { !shutDown }

    override suspend fun createBrowser(config: BrowserConfig): BrowserHandle? {
        // Read before the browser exists: the config is mutable and stays in the plugin's hands.
        val wanted = config.allowTabAudioCapture && config.ephemeralProfile
        val handle = delegate.createBrowser(config)
        if (wanted && handle != null) synchronized(lock) { recordable += handle }
        return handle
    }

    override suspend fun startTabAudioCapture(handle: BrowserHandle): TabAudioCapture? {
        val attempt = admit(handle) ?: return null
        var capture: TabAudioCapture? = null
        try {
            capture = start(handle, attempt::ended)
        } finally {
            if (capture == null) attempt.ended()
        }
        return capture?.takeIf(attempt::attach)
    }

    /** Shown as recording from here, before any sound is captured, and never the other way round. */
    private fun admit(handle: BrowserHandle): Attempt? =
        synchronized(lock) {
            if (shutDown || handle !in recordable) {
                null
            } else {
                Attempt(handle).also {
                    attempts += it
                    TabAudioRecordings.add(it.shown)
                }
            }
        }

    fun shutDown() {
        val running =
            synchronized(lock) {
                shutDown = true
                recordable.clear()
                attempts.toList()
            }
        running.forEach { it.stop("plugin_unregistered") }
    }

    private inner class Attempt(
        private val handle: BrowserHandle,
    ) {
        val shown = TabAudioRecording(pluginName, ::stoppedByUser)
        private var capture: TabAudioCapture? = null
        private var stopped = false
        private var over = false

        private fun stoppedByUser() {
            synchronized(lock) { recordable -= handle }
            stop("user")
        }

        fun stop(reason: String) {
            val running =
                synchronized(lock) {
                    stopped = true
                    capture
                }
            log("Tab audio recording stop requested", "reason" to reason)
            running?.close()
        }

        /** False, with the capture closed again, when somebody stopped it while it was starting. */
        fun attach(started: TabAudioCapture): Boolean {
            val wanted =
                synchronized(lock) {
                    capture = started
                    !stopped
                }
            if (wanted) log("Tab audio recording started") else started.close()
            return wanted
        }

        fun ended() {
            synchronized(lock) {
                if (over) return
                over = true
                attempts -= this
            }
            TabAudioRecordings.remove(shown)
            log("Tab audio recording ended")
        }

        // Who recorded and when, for the audit trail. Never the page, the sound or its size.
        private fun log(
            message: String,
            vararg extra: Pair<String, String>,
        ) = logger.info(LogCategory.BROWSER, message, mapOf("pluginId" to pluginId, "handleId" to handle.id, *extra))
    }
}
