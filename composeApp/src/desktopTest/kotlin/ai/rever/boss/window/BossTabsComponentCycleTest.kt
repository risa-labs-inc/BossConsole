package ai.rever.boss.window

import ai.rever.boss.components.plugin.TabUpdateRegistry
import ai.rever.boss.components.window_panel.components.main_window_panels.BossTabsComponent
import ai.rever.boss.keymap.KeymapSettingsManager
import ai.rever.boss.keymap.model.KeymapSettings
import ai.rever.boss.keymap.model.TabSwitchMode
import ai.rever.boss.plugin.api.TabComponentWithUI
import ai.rever.boss.plugin.api.TabInfo
import ai.rever.boss.plugin.api.TabRegistry
import ai.rever.boss.plugin.api.TabTypeId
import ai.rever.boss.plugin.api.TabTypeInfo
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Language
import androidx.compose.runtime.Composable
import com.arkivanov.decompose.ComponentContext
import com.arkivanov.decompose.DefaultComponentContext
import com.arkivanov.essenty.lifecycle.LifecycleRegistry
import kotlinx.coroutines.flow.MutableStateFlow
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class BossTabsComponentCycleTest {
    private val type =
        object : TabTypeInfo {
            override val typeId = TabTypeId("cycle-test", "test.plugin")
            override val displayName = "Cycle test"
            override val icon get() = Icons.Outlined.Language
        }

    private data class TestTab(
        override val id: String,
        override val typeId: TabTypeId,
    ) : TabInfo {
        override val title get() = id
        override val icon get() = Icons.Outlined.Language
    }

    private class TestComponent(
        context: ComponentContext,
        override val config: TabInfo,
        override val tabTypeInfo: TabTypeInfo,
    ) : TabComponentWithUI,
        ComponentContext by context {
        @Composable
        override fun Content() = Unit
    }

    private lateinit var panel: BossTabsComponent
    private lateinit var settings: MutableStateFlow<KeymapSettings>
    private lateinit var previous: KeymapSettings

    @BeforeTest
    fun setup() {
        val field = KeymapSettingsManager::class.java.getDeclaredField("_currentSettings")
        field.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        settings = field.get(KeymapSettingsManager) as MutableStateFlow<KeymapSettings>
        previous = settings.value
        settings.value = previous.copy(tabSwitchMode = TabSwitchMode.MRU)
        val registry =
            TabRegistry().apply {
                registerTabType(type) { config, ctx -> TestComponent(ctx, config, type) }
            }
        panel = BossTabsComponent(DefaultComponentContext(LifecycleRegistry()), registry, "cycle-test-window")
        listOf("a", "b", "c").forEach { panel.addTab(TestTab(it, type.typeId)) }
    }

    @AfterTest
    fun cleanup() {
        panel.disposeAllTabsBlocking()
        settings.value = previous
        TabUpdateRegistry.clear()
        ClosedTabHistory.clear("cycle-test-window")
    }

    @Test
    fun `preview skips intermediate tab activation and commits the final candidate once`() {
        val activations = mutableListOf<String?>()
        val subscription = panel.tabsState.subscribe { activations.add(it.activeTab?.id) }
        activations.clear()
        try {
            panel.switchToNextTab()
            assertEquals("b", candidate())
            panel.switchToNextTab()
            assertEquals("a", candidate())
            assertEquals("c", panel.getCurrentTab()?.id)
            assertTrue(activations.isEmpty(), "Preview must not mount intermediate plugin content")
            panel.commitTabCycle()
            panel.commitTabCycle()
            assertEquals(listOf<String?>("a"), activations)
            assertNull(panel.currentCycleOverlay())
            panel.switchToNextTab()
            assertEquals("c", candidate(), "Only the committed candidate changes MRU order")
        } finally {
            subscription.cancel()
        }
    }

    @Test
    fun `cancel leaves the original tab and MRU order intact`() {
        panel.switchToNextTab()
        panel.cancelTabCycle()
        panel.commitTabCycle()
        assertEquals("c", panel.getCurrentTab()?.id)
        assertNull(panel.currentCycleOverlay())
        panel.switchToNextTab()
        assertEquals("b", candidate())
        panel.switchToPreviousTab()
        assertEquals("c", candidate())
    }

    @Test
    fun `direct selection or removal cannot leave an old preview that later commits`() {
        panel.switchToNextTab()
        panel.selectTab(0)
        panel.commitTabCycle()
        assertEquals("a", panel.getCurrentTab()?.id)
        assertNull(panel.currentCycleOverlay())
        panel.switchToNextTab()
        panel.removeTab(2)
        assertNull(panel.currentCycleOverlay())
        panel.commitTabCycle()
        assertEquals("a", panel.getCurrentTab()?.id)
    }

    @Test
    fun `positional switching remains immediate and dismisses a prior preview`() {
        panel.switchToNextTab()
        panel.switchToPreviousTabPositional()
        assertEquals("b", panel.getCurrentTab()?.id)
        assertNull(panel.currentCycleOverlay())
    }

    private fun candidate(): String {
        val overlay = assertNotNull(panel.currentCycleOverlay())
        return overlay.tabs[overlay.highlightedIndex].id
    }
}
