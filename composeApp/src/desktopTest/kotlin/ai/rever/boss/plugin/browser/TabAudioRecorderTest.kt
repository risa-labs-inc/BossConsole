package ai.rever.boss.plugin.browser

import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.net.HttpURLConnection
import java.net.URI
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

@OptIn(ExperimentalEncodingApi::class)
class TabAudioRecorderTest {
    private class FakePage(
        val onStopped: () -> Unit,
        @Volatile var state: String,
    ) : TabAudioPage {
        val events = CopyOnWriteArrayList<String>()
        val takes = CopyOnWriteArrayList<String>()

        @Volatile var answer: String? = """{"state":"on","t0":5,"tracks":1,"blocks":[]}"""

        override fun open(keepSeconds: Int) {
            events += "open $keepSeconds"
        }

        override fun state() = state

        override fun take(
            after: Int,
            finish: Boolean,
            most: Int,
        ): String? {
            takes += "$after $finish"
            return answer
        }

        override fun close() {
            events += "close"
        }
    }

    private val calls = BoundedBrowserCall("test-tab-audio")
    private val pages = CopyOnWriteArrayList<FakePage>()
    private val ended = AtomicInteger()
    private val wakes = AtomicInteger()

    @AfterTest
    fun tearDown() = calls.shutdown()

    private fun recorder(
        state: String = "on",
        timings: TabAudioTimings = TabAudioTimings(startMs = 300, pollMs = 5, checkMs = 10, idleMs = 60_000),
        wake: () -> Unit = {},
    ) = TabAudioRecorder(
        handleId = "h",
        calls = calls,
        newPage = { onStopped -> FakePage(onStopped, state).also { pages += it } },
        wake = {
            wakes.incrementAndGet()
            wake()
        },
        timings = timings,
    )

    private suspend fun TabAudioRecorder.start() = start { ended.incrementAndGet() }

    private suspend fun eventually(condition: () -> Boolean) = withTimeout(5_000) { while (!condition()) delay(5) }

    private fun block(
        second: Int,
        pcm: ByteArray,
    ) = """{"i":$second,"d":"${Base64.encode(pcm)}"}"""

    @Test
    fun `reads whole seconds, with silence left out`() =
        runBlocking<Unit> {
            val pcm = ByteArray(32_000) { it.toByte() }
            val capture = assertNotNull(recorder().start())
            pages.single().answer = """{"state":"on","t0":1700,"tracks":1,"blocks":[${block(3, pcm)},{"i":4,"d":""}]}"""

            val chunk = assertNotNull(capture.read(2))

            assertEquals(1700, chunk.startedAtEpochMs)
            assertEquals(listOf(3, 4), chunk.blocks.map { it.second })
            assertContentEquals(pcm, chunk.blocks[0].pcm)
            assertEquals(0, chunk.blocks[1].pcm.size)
            assertEquals(listOf("2 false"), pages.single().takes.toList())
            assertTrue(capture.isActive)
            assertTrue(wakes.get() > 0)
            assertEquals(0, ended.get())
        }

    @Test
    fun `finishing stops listening at once but hands over what is left`() =
        runBlocking<Unit> {
            val capture = assertNotNull(recorder().start())
            pages.single().answer = """{"state":"ended","t0":5,"tracks":0,"blocks":[{"i":0,"d":""}]}"""

            assertEquals(1, capture.read(-1, finish = true)?.blocks?.size)
            assertFalse(capture.isActive)
            assertEquals(1, ended.get())

            pages.single().answer = """{"state":"ended","t0":5,"tracks":0,"blocks":[]}"""
            assertEquals(0, capture.read(0, finish = true)?.blocks?.size)
            assertNull(capture.read(0), "over once everything was read")
            eventually { "close" in pages.single().events }
            assertEquals(1, ended.get(), "told once")
        }

    @Test
    fun `closing drops the page and allows another capture`() =
        runBlocking<Unit> {
            val recorder = recorder()
            val capture = assertNotNull(recorder.start())
            assertNull(recorder.start(), "one capture at a time")

            capture.close()
            capture.close()

            assertNull(capture.read(-1))
            eventually { "close" in pages.single().events }
            assertNotNull(recorder.start())
            assertEquals(2, pages.size)
        }

    @Test
    fun `the browser ending the capture ends the recording`() =
        runBlocking<Unit> {
            val capture = assertNotNull(recorder().start())
            pages.single().onStopped()
            assertFalse(capture.isActive)
            assertEquals(1, ended.get())
        }

    @Test
    fun `a page that fails or never starts leaves nothing open`() =
        runBlocking<Unit> {
            for (state in listOf("failed:NotAllowedError", "starting", "ended")) {
                assertNull(recorder(state).start(), state)
            }
            eventually { pages.all { it.events.toList() == listOf("open 120", "close") } }
            assertEquals(3, ended.get())
        }

    @Test
    fun `disposing the browser closes the page before its native close can run`() =
        runBlocking<Unit> {
            val order = CopyOnWriteArrayList<String>()
            val recorder = recorder()
            assertNotNull(recorder.start())
            val disposal =
                BrowserNativeDisposal(listOf(calls.executor)) {
                    order += pages.single().events
                    order += "native close"
                }

            recorder.close()
            disposal.start()
            withTimeout(5_000) { disposal.awaitCompletion() }

            assertEquals(listOf("open 120", "close", "native close"), order.toList())
            assertEquals(1, ended.get())
            assertNull(recorder.start(), "a disposed browser cannot be recorded")
            assertEquals(1, pages.size)
        }

    @Test
    fun `disposing while it starts opens nothing that stays open`() =
        runBlocking<Unit> {
            val recorder = recorder("starting", TabAudioTimings(startMs = 10_000, pollMs = 5))
            val starting = async(kotlinx.coroutines.Dispatchers.Default) { recorder.start() }
            eventually { pages.isNotEmpty() }
            recorder.close()
            assertNull(withTimeout(5_000) { starting.await() })
            eventually { "close" in pages.single().events }
            assertEquals(1, ended.get())
        }

    @Test
    fun `nobody reading ends it`() =
        runBlocking<Unit> {
            val timings = TabAudioTimings(pollMs = 5, checkMs = 10, idleMs = 50)
            val capture = assertNotNull(recorder(timings = timings).start())
            eventually { !capture.isActive && "close" in pages.single().events }
            assertEquals(1, ended.get())
        }

    @Test
    fun `a page that cannot be woken still records and still stops when nobody reads`() =
        runBlocking<Unit> {
            val timings = TabAudioTimings(pollMs = 5, checkMs = 10, idleMs = 100)
            val capture = assertNotNull(recorder(timings = timings) { error("no permit") }.start())
            eventually { wakes.get() > 1 }
            eventually { !capture.isActive }
        }

    @Test
    fun `an answer that is not whole seconds of sound is refused`() =
        runBlocking<Unit> {
            val capture = assertNotNull(recorder().start())
            pages.single().answer = """{"state":"on","t0":5,"tracks":1,"blocks":[${block(0, ByteArray(10))}]}"""
            assertNull(capture.read(-1))
            assertFailsWith<IllegalArgumentException> { parseTabAudio(pages.single().answer!!) }
        }

    @Test
    fun `the hidden page is served whole, cannot send anything and serves nothing else`() {
        val server = tabAudioPageServer()
        try {
            val base = "http://127.0.0.1:${server.address.port}"

            fun get(path: String) = URI(base + path).toURL().openConnection() as HttpURLConnection

            for (path in listOf("/", "/capture.js", "/worklet.js")) {
                val answer = get(path)
                assertEquals(200, answer.responseCode, path)
                val policy = answer.getHeaderField("Content-Security-Policy")
                assertTrue(policy.contains("default-src 'none'") && policy.contains("connect-src 'none'"), policy)
                assertTrue(answer.inputStream.readBytes().isNotEmpty())
            }
            assertEquals(404, get("/other").responseCode)
            assertTrue(server.address.address.isLoopbackAddress)
        } finally {
            server.stop(0)
        }
    }
}
