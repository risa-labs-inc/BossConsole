package ai.rever.boss.components.plugin

import ai.rever.boss.plugin.api.PanelRegistry
import ai.rever.boss.plugin.api.PluginContext
import ai.rever.boss.plugin.api.TabRegistry
import ai.rever.boss.plugin.browser.BrowserConfig
import ai.rever.boss.plugin.browser.BrowserHandle
import ai.rever.boss.plugin.browser.BrowserService
import ai.rever.boss.plugin.browser.TabAudioCapture
import ai.rever.boss.plugin.browser.TabAudioChunk
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import java.lang.reflect.Proxy
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNotSame
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

class TabAudioBrowserServiceTest {
    private class FakeCapture(
        private val onEnded: () -> Unit,
    ) : TabAudioCapture {
        override var isActive = true

        override suspend fun read(
            afterSecond: Int,
            finish: Boolean,
        ): TabAudioChunk? = null

        override fun close() {
            if (isActive) onEnded()
            isActive = false
        }
    }

    private val captures = mutableListOf<FakeCapture>()
    private val shown get() = TabAudioRecordings.active.value

    private fun handle(id: String): BrowserHandle =
        Proxy.newProxyInstance(javaClass.classLoader, arrayOf(BrowserHandle::class.java)) { self, method, args ->
            when (method.name) {
                "getId", "toString" -> id
                "hashCode" -> System.identityHashCode(self)
                "equals" -> self === args[0]
                else -> error("unexpected ${method.name}")
            }
        } as BrowserHandle

    private val handles = ArrayDeque(List(5) { handle("tab-$it") })
    private val base =
        object : BrowserService by unsupported() {
            override suspend fun createBrowser(config: BrowserConfig) = handles.removeFirst()
        }

    private fun unsupported(): BrowserService =
        Proxy.newProxyInstance(javaClass.classLoader, arrayOf(BrowserService::class.java)) { _, method, _ ->
            error("unexpected ${method.name}")
        } as BrowserService

    private val starts: suspend (BrowserHandle, () -> Unit) -> TabAudioCapture? = { _, ended -> capture(ended) }

    private fun service(start: suspend (BrowserHandle, () -> Unit) -> TabAudioCapture? = starts) =
        TabAudioBrowserService(base, "test.plugin", "Max", start)

    private fun capture(ended: () -> Unit) = FakeCapture(ended).also { captures += it }

    private fun config(
        allow: Boolean = true,
        ephemeral: Boolean = true,
    ) = BrowserConfig(url = "about:blank").apply {
        allowTabAudioCapture = allow
        ephemeralProfile = ephemeral
    }

    @AfterTest
    fun nothingLeftShown() {
        shown.forEach { TabAudioRecordings.remove(it) }
    }

    @Test
    fun `only a throwaway browser that asked for it when it was made can be recorded`() =
        runBlocking<Unit> {
            val service = service()
            assertFalse(BrowserConfig(url = "about:blank").allowTabAudioCapture, "off by default")

            val late = config(allow = false)
            val lateTab = assertNotNull(service.createBrowser(late))
            late.allowTabAudioCapture = true
            val users = assertNotNull(service.createBrowser(config(ephemeral = false)))
            for (refused in listOf(lateTab, users, handle("somebody else's"))) {
                assertNull(service.startTabAudioCapture(refused), refused.id)
            }
            assertTrue(captures.isEmpty() && shown.isEmpty())

            assertNotNull(service.startTabAudioCapture(service.createBrowser(config())!!))
            assertEquals(listOf("Max"), shown.map { it.pluginName })
        }

    @Test
    fun `it is shown before it starts and until it ends`() =
        runBlocking<Unit> {
            var before = -1
            val service =
                service { _, ended ->
                    before = shown.size
                    capture(ended)
                }
            val capture = service.startTabAudioCapture(service.createBrowser(config())!!)
            assertEquals(1, before)
            capture!!.close()
            assertTrue(shown.isEmpty())
        }

    @Test
    fun `nothing stays shown when it does not start`() =
        runBlocking<Unit> {
            val service = service { _, _ -> null }
            assertNull(service.startTabAudioCapture(service.createBrowser(config())!!))
            assertTrue(shown.isEmpty())
            val broken = service { _, _ -> error("no") }
            val tab = broken.createBrowser(config())!!
            assertTrue(runCatching { broken.startTabAudioCapture(tab) }.isFailure)
            assertTrue(shown.isEmpty())
        }

    @Test
    fun `after the user stops it that tab cannot be recorded again`() =
        runBlocking<Unit> {
            val service = service()
            val tab = service.createBrowser(config())!!
            assertNotNull(service.startTabAudioCapture(tab))
            shown.single().stop()
            assertFalse(captures.single().isActive)
            assertTrue(shown.isEmpty())
            assertNull(service.startTabAudioCapture(tab))
        }

    @Test
    fun `a stop during start-up wins`() =
        runBlocking<Unit> {
            val gate = CompletableDeferred<Unit>()
            val service =
                service { _, ended ->
                    gate.await()
                    capture(ended)
                }
            val tab = service.createBrowser(config())!!
            val starting = async(start = CoroutineStart.UNDISPATCHED) { service.startTabAudioCapture(tab) }
            service.shutDown()
            gate.complete(Unit)
            assertNull(starting.await())
            assertFalse(captures.single().isActive)
            assertTrue(shown.isEmpty())
        }

    private inner class Context : PluginContext {
        override val panelRegistry = PanelRegistry()
        override val tabRegistry = TabRegistry()
        override val pluginScope = CoroutineScope(Dispatchers.Default)
        override val browserService: BrowserService = base
    }

    @Test
    fun `other plugins get the ordinary service, where it is unsupported`() {
        val other = TrackingPluginContext("some.plugin", Context(), PluginRegistrationTracker())
        assertSame(base, other.browserService)
        assertFalse(mayRecordTabAudio("some.plugin"))
    }

    @Test
    fun `unregistering the plugin ends its permission and registering again renews it`() =
        runBlocking<Unit> {
            val max = TrackingPluginContext("ai.rever.boss.plugin.dynamic.max", Context(), PluginRegistrationTracker())
            val before = max.browserService!!
            assertSame(before, max.browserService)
            assertTrue(before.supportsTabAudioCapture)
            val tab = before.createBrowser(config())!!

            max.unregisterAll()

            assertFalse(before.supportsTabAudioCapture)
            assertNull(before.startTabAudioCapture(tab))
            assertNotSame(before, max.browserService)
            assertTrue(max.browserService!!.supportsTabAudioCapture)
        }

    @Test
    fun `shutting down stops what is running`() =
        runBlocking<Unit> {
            val service = service()
            service.startTabAudioCapture(service.createBrowser(config())!!)
            service.startTabAudioCapture(service.createBrowser(config())!!)
            assertEquals(2, shown.size)
            service.shutDown()
            assertTrue(captures.size == 2 && captures.none { it.isActive })
            assertTrue(shown.isEmpty())
        }
}
