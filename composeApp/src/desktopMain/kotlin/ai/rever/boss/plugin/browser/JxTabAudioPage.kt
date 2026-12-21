package ai.rever.boss.plugin.browser

import ai.rever.boss.sharing.AppBrowserKeyDispatch
import ai.rever.boss.utils.WindowFocusManager
import com.sun.net.httpserver.HttpServer
import com.teamdev.jxbrowser.browser.Browser
import com.teamdev.jxbrowser.browser.callback.StartCaptureSessionCallback
import com.teamdev.jxbrowser.browser.event.CaptureSessionStarted
import com.teamdev.jxbrowser.capture.AudioCaptureMode
import com.teamdev.jxbrowser.capture.NotificationVisibility
import com.teamdev.jxbrowser.capture.event.CaptureSessionStopped
import com.teamdev.jxbrowser.ui.KeyCode
import com.teamdev.jxbrowser.ui.event.KeyPressed
import com.teamdev.jxbrowser.ui.event.KeyReleased
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.net.InetSocketAddress
import java.time.Duration
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Listens to [target] from a browser nobody sees.
 *
 * The page asks Chromium for one display capture and the callback below answers it with [target]
 * itself, so there is no picker and no way to end up with another tab, a window, the screen or the
 * system's sound. The page never asks for a microphone.
 *
 * It lives on [target]'s own profile: Chromium refuses to capture a browser of another one. That
 * makes it part of what has to be closed before the throwaway profile can be deleted.
 */
internal class JxTabAudioPage(
    private val target: Browser,
    private val onStopped: () -> Unit,
) : TabAudioPage {
    private var browser: Browser? = null
    private var server: HttpServer? = null

    override fun open(keepSeconds: Int) {
        val pages = tabAudioPageServer().also { server = it }
        val listener = target.profile().newBrowser()
        browser = listener
        installBrowserChromeOrClose(listener)
        val asked = AtomicBoolean(false)
        listener.set(
            StartCaptureSessionCallback::class.java,
            StartCaptureSessionCallback { params, tell ->
                if (params.audioCaptureRequested() && asked.compareAndSet(false, true)) {
                    // HIDE is Chromium's own floating bar, which has no window to sit in here. BOSS
                    // shows the recording in its bottom bar instead.
                    tell.selectSource(target, AudioCaptureMode.CAPTURE, NotificationVisibility.HIDE)
                } else {
                    tell.cancel()
                }
            },
        )
        listener.on(CaptureSessionStarted::class.java) { started ->
            started.capture().on(CaptureSessionStopped::class.java) { onStopped() }
        }
        listener.navigation().loadUrlAndWait("http://127.0.0.1:${pages.address.port}/", LOAD_TIMEOUT)
        script<Any>("bossTabAudio.start($keepSeconds)")
    }

    override fun state(): String {
        val state = script<String>("bossTabAudio.state()") ?: "failed:no_answer"
        // Every file is loaded once it is on. Nothing needs to be served after that.
        if (state != "starting") stopServer()
        return state
    }

    override fun take(
        after: Int,
        finish: Boolean,
        most: Int,
    ): String? = script("bossTabAudio.take($after, $finish, $most)")

    override fun close() {
        stopServer()
        browser?.close()
        browser = null
    }

    private fun stopServer() {
        server?.stop(0)
        server = null
    }

    private fun <T> script(source: String): T? =
        browser
            ?.mainFrame()
            ?.orElse(null)
            ?.executeJavaScript<T>(source)

    private companion object {
        val LOAD_TIMEOUT: Duration = Duration.ofSeconds(10)
    }
}

/** The three files of the hidden page, on this computer only. They hold no data. */
internal fun tabAudioPageServer(): HttpServer {
    val files =
        mapOf(
            "/" to ("capture.html" to "text/html; charset=utf-8"),
            "/capture.js" to ("capture.js" to "text/javascript"),
            "/worklet.js" to ("worklet.js" to "text/javascript"),
        ).mapValues { (_, file) ->
            val (name, type) = file
            val bytes = checkNotNull(JxTabAudioPage::class.java.getResourceAsStream("/tabaudio/$name")) { name }
            bytes.use { it.readBytes() } to type
        }
    val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
    server.createContext("/") { exchange ->
        exchange.use {
            val file = files[exchange.requestURI.path]
            if (file == null) {
                exchange.sendResponseHeaders(NOT_FOUND, -1)
            } else {
                val (bytes, type) = file
                exchange.responseHeaders.add("Content-Type", type)
                exchange.responseHeaders.add("Content-Security-Policy", PAGE_POLICY)
                exchange.sendResponseHeaders(OK, bytes.size.toLong())
                exchange.responseBody.write(bytes)
            }
        }
    }
    server.start()
    return server
}

/** Own scripts and nothing else: the page that holds the audio has no way to send it anywhere. */
private const val PAGE_POLICY =
    "default-src 'none'; script-src 'self'; connect-src 'none'; form-action 'none'; " +
        "base-uri 'none'; frame-ancestors 'none'"
private const val OK = 200
private const val NOT_FOUND = 404

/**
 * Lets a page that only a program has operated play its sound.
 *
 * Chromium keeps a page silent until somebody has pressed a key or a mouse button in it, and a
 * scripted `element.click()` does not count. Such a page can be captured, but the recording is
 * silence. So press a key no page has a use for, then resume the live streams that were refused.
 *
 * BOSS drops the keys of a browser whose window is not the focused one, which is where a page
 * nobody looks at usually is. [AppBrowserKeyDispatch] lets exactly this one key through, and past
 * every shortcut.
 */
internal class TabAudioWaker(
    private val target: Browser,
    private val ownerWindowId: String,
    private val calls: BoundedBrowserCall,
) {
    @Volatile private var resumed = false

    suspend fun wake() {
        var awake = isAwake()
        if (awake && resumed) return
        var presses = 0
        while (!awake && presses++ < MAX_PRESSES) {
            press()
            delay(PRESS_MS)
            awake = isAwake()
        }
        if (awake) calls.call { run(RESUME) }
        resumed = awake
    }

    /** Browser-process calls: not answered by the page, so not bounded like one. */
    private suspend fun press() {
        val window = WindowFocusManager.getWindow(ownerWindowId) ?: return
        withContext(Dispatchers.IO) {
            val key = KeyPressed.newBuilder(KeyCode.KEY_CODE_F13).build()
            AppBrowserKeyDispatch.press(target, window, key) { !target.isClosed }
            target.dispatch(KeyReleased.newBuilder(KeyCode.KEY_CODE_F13).build())
        }
    }

    private suspend fun isAwake(): Boolean = calls.call { run("navigator.userActivation.hasBeenActive") } == true

    private fun run(script: String): Any? = target.mainFrame().orElse(null)?.executeJavaScript<Any>(script)

    private companion object {
        const val MAX_PRESSES = 10
        const val PRESS_MS = 100L
        const val RESUME =
            "document.querySelectorAll('audio,video').forEach((e) => { " +
                "if (e.paused && e.srcObject) e.play().catch(() => {}); }); true"
    }
}
