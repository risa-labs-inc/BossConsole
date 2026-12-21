package ai.rever.boss.plugin.browser

import ai.rever.boss.utils.logging.BossLogger
import ai.rever.boss.utils.logging.LogCategory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi

/** The hidden page that listens to one browser. Every call blocks and arrives on one thread. */
internal interface TabAudioPage {
    /** Opens the page and asks it to listen, keeping at most [keepSeconds] unread seconds. */
    fun open(keepSeconds: Int)

    /** `starting`, `on`, `ended` or `failed`, the last two with an optional `:reason`. */
    fun state(): String

    /** See `take` in `tabaudio/capture.js`. */
    fun take(
        after: Int,
        finish: Boolean,
        most: Int,
    ): String?

    fun close()
}

internal class TabAudioTimings(
    val startMs: Long = 20_000,
    val pollMs: Long = 200,
    val callMs: Long = 10_000,
    val openMs: Long = 20_000,
    val checkMs: Long = 5_000,
    val idleMs: Long = 60_000,
)

/**
 * Records one browser's sound, one capture at a time.
 *
 * The audio lives in the hidden page's memory until it is read. Nothing here writes it to disk or
 * logs it. [calls] is that page's own thread, owned and shut down by the browser handle, which
 * also waits for the work queued on it: [close] queues the page's close there, so the page is gone
 * before the recorded browser and its throwaway profile are.
 *
 * @param newPage makes the page. Its argument is told when the browser ends the capture
 * @param wake makes sure the recorded page is allowed to play its sound, see [TabAudioWaker]
 */
internal class TabAudioRecorder(
    private val handleId: String,
    private val calls: BoundedBrowserCall,
    private val newPage: (onStopped: () -> Unit) -> TabAudioPage,
    private val wake: suspend () -> Unit,
    private val timings: TabAudioTimings = TabAudioTimings(),
) {
    private val logger = BossLogger.forComponent("TabAudioRecorder")
    private val current = AtomicReference<Session?>()

    @Volatile private var closed = false

    /** [onEnded] runs once, when the capture is over or did not start. */
    suspend fun start(onEnded: () -> Unit): TabAudioCapture? {
        val session = Session(onEnded)
        var started = false
        try {
            started = !closed && current.compareAndSet(null, session) && session.begin()
        } finally {
            if (!started) session.close()
        }
        return session.takeIf { started }
    }

    fun close() {
        closed = true
        current.get()?.close()
    }

    private inner class Session(
        private val onEnded: () -> Unit,
    ) : TabAudioCapture {
        // Only ever touched on the calls thread.
        private var page: TabAudioPage? = null
        private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        private val listening = AtomicBoolean(true)
        private val done = AtomicBoolean(false)

        @Volatile private var lastReadNanos = System.nanoTime()

        override val isActive: Boolean get() = listening.get() && !done.get()

        suspend fun begin(): Boolean {
            val opened =
                calls.call(timings.openMs, ::reportFailure) {
                    // Closed while this waited its turn: nothing may be opened any more.
                    if (done.get() || closed) {
                        false
                    } else {
                        newPage(::stopListening).also { page = it }.open(KEEP_SECONDS)
                        true
                    }
                }
            val on = opened == true && withTimeoutOrNull(timings.startMs) { awaitOn() } == true
            if (on && isActive) {
                tryWake()
                lastReadNanos = System.nanoTime()
                scope.launch { watch() }
            }
            return on && isActive
        }

        private suspend fun awaitOn(): Boolean {
            var state: String? = STARTING
            while (isActive && state == STARTING) {
                delay(timings.pollMs)
                state = calls.call(timings.callMs, ::reportFailure) { page?.state() }
            }
            if (state != ON) {
                val why = state?.take(MAX_REASON) ?: "no answer"
                logger.warn(LogCategory.BROWSER, "Tab audio did not start", facts("state" to why))
            }
            return state == ON
        }

        /** A page that could not be woken is recorded as silence; it must not end the watch. */
        private suspend fun tryWake() {
            runCatching { wake() }.onFailure {
                if (it is CancellationException) throw it
                reportFailure(it)
            }
        }

        /** Nobody reading means nobody is recording: do not go on listening for a stuck plugin. */
        private suspend fun watch() {
            while (!done.get()) {
                delay(timings.checkMs)
                if ((System.nanoTime() - lastReadNanos) / NANOS_PER_MS > timings.idleMs) {
                    logger.warn(LogCategory.BROWSER, "Tab audio was not read; stopping", facts())
                    close()
                } else if (isActive) {
                    // A reload takes the page's permission to play sound away again.
                    tryWake()
                }
            }
        }

        override suspend fun read(
            afterSecond: Int,
            finish: Boolean,
        ): TabAudioChunk? {
            if (done.get()) return null
            lastReadNanos = System.nanoTime()
            val taken =
                calls.call(timings.callMs, ::reportFailure) {
                    page?.take(afterSecond, finish, BLOCKS_PER_READ)?.let(::parseTabAudio)
                }
            if (taken?.ended == true) {
                stopListening()
                // Ended and empty: whatever was still unread has been handed over by now.
                if (taken.chunk.blocks.isEmpty()) close()
            }
            return taken?.chunk
        }

        /** No more sound comes in, but what is there can still be read. */
        private fun stopListening() {
            if (listening.compareAndSet(true, false)) onEnded()
        }

        override fun close() {
            if (!done.compareAndSet(false, true)) return
            scope.cancel()
            calls.post {
                page?.close()
                page = null
            }
            stopListening()
            current.compareAndSet(this, null)
        }

        // The class only: a script error can quote the script's result, and that is audio.
        private fun reportFailure(error: Throwable) =
            logger.warn(LogCategory.BROWSER, "Tab audio call failed", facts("error" to error.javaClass.simpleName))
    }

    private fun facts(vararg extra: Pair<String, String>) = mapOf("handleId" to handleId, *extra)

    companion object {
        /** Unread seconds kept, so a slow reader loses the oldest instead of filling memory. */
        const val KEEP_SECONDS = 120

        /** About 350 KB of base64 per script answer. */
        const val BLOCKS_PER_READ = 8
        private const val MAX_REASON = 60
        private const val STARTING = "starting"
        private const val NANOS_PER_MS = 1_000_000L
    }
}

internal class TakenTabAudio(
    val ended: Boolean,
    val chunk: TabAudioChunk,
)

@Serializable
private class TakenJson(
    val state: String,
    val t0: Long,
    val tracks: Int,
    val blocks: List<BlockJson>,
)

@Serializable
private class BlockJson(
    val i: Int,
    val d: String,
)

/** The page's own words for a capture that is running, see `tabaudio/capture.js`. */
private const val ON = "on"
private const val BYTES_PER_BLOCK = TAB_AUDIO_SAMPLE_RATE * 2

@OptIn(ExperimentalEncodingApi::class)
internal fun parseTabAudio(json: String): TakenTabAudio {
    val taken = Json.decodeFromString<TakenJson>(json)
    val blocks =
        taken.blocks.map { block ->
            val pcm = Base64.decode(block.d)
            require(pcm.isEmpty() || pcm.size == BYTES_PER_BLOCK) { "not one second of sound" }
            TabAudioBlock(block.i, pcm)
        }
    return TakenTabAudio(ended = taken.state != ON, TabAudioChunk(taken.t0, taken.tracks, blocks))
}
