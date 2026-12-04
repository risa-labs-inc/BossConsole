package ai.rever.boss.components.window_panel

import ai.rever.boss.components.dividers.VDivider
import ai.rever.boss.components.model.PanelDropZones
import ai.rever.boss.components.model.TabDraggableComponent
import ai.rever.boss.components.model.TabDropResult
import ai.rever.boss.components.model.TabDropTarget
import ai.rever.boss.components.overlays.OverlayCorner
import ai.rever.boss.components.overlays.PanelDropZoneOverlay
import ai.rever.boss.components.plugin.TabTypeAvailability
import ai.rever.boss.components.plugin.disposePluginBrowsers
import ai.rever.boss.components.plugin.tab_types.PanelHostTabInfo
import ai.rever.boss.components.plugin.tab_types.fluck.FluckTabInfo
import ai.rever.boss.components.sidebar.HiddenSidebarHoverEdge
import ai.rever.boss.components.sidebar.SidebarContentHost
import ai.rever.boss.components.sidebar.integratedSidebarLayout
import ai.rever.boss.components.sidebar.integratedSidebarToggle
import ai.rever.boss.components.sidebar.mainPanelSidebarClip
import ai.rever.boss.components.sidebar.rememberSidebarRevealMotion
import ai.rever.boss.components.sidebar.sidebarFrameWidth
import ai.rever.boss.components.sidebar.sidebarRegion
import ai.rever.boss.components.sidebar.sidebarResizeResult
import ai.rever.boss.components.window_panel.components.BossResizablePanel
import ai.rever.boss.components.window_panel.components.main_window_panels.BossMainPanel
import ai.rever.boss.components.window_panel.components.main_window_panels.BossTabsComponent
import ai.rever.boss.components.window_panel.components.main_window_panels.TabBarLayout
import ai.rever.boss.components.window_panel.components.main_window_panels.TabBarRevealState
import ai.rever.boss.components.window_panel.components.main_window_panels.TrackTabBarRevealPointer
import ai.rever.boss.components.window_panel.components.main_window_panels.VerticalTabBarResizeHandle
import ai.rever.boss.components.window_panel.components.main_window_panels.WindowRevealedTabBarDrawer
import ai.rever.boss.components.window_panel.components.main_window_panels.WindowVerticalTabBar
import ai.rever.boss.components.window_panel.components.main_window_panels.createBossAppContext
import ai.rever.boss.components.window_panel.components.main_window_panels.edgeRevealTracking
import ai.rever.boss.components.window_panel.components.main_window_panels.overlayRegionInWindow
import ai.rever.boss.components.window_panel.components.main_window_panels.paneGlyphs
import ai.rever.boss.components.window_panel.components.main_window_panels.paneLabel
import ai.rever.boss.components.window_panel.components.main_window_panels.rememberPinDrawerAction
import ai.rever.boss.components.window_panel.components.main_window_panels.rememberTabBarLayout
import ai.rever.boss.components.window_panel.components.main_window_panels.rememberTabBarRevealState
import ai.rever.boss.components.window_panel.components.main_window_panels.rememberTabGroupExpansion
import ai.rever.boss.components.window_panel.components.main_window_panels.rememberToggleCollapseAction
import ai.rever.boss.components.window_panel.components.main_window_panels.rememberWindowTabGroups
import ai.rever.boss.components.window_panel.components.main_window_panels.tabBarRailWidth
import ai.rever.boss.html.HtmlFileOpenQueue
import ai.rever.boss.icons.FileIcons
import ai.rever.boss.platform.bossFileDropTarget
import ai.rever.boss.plugin.api.Panel
import ai.rever.boss.plugin.api.TabIcon
import ai.rever.boss.plugin.api.TabInfo
import ai.rever.boss.plugin.api.TabRegistry
import ai.rever.boss.plugin.api.TabTypeId
import ai.rever.boss.plugin.events.DiffOpenEvent
import ai.rever.boss.plugin.tab.codeeditor.CodeEditorTabType
import ai.rever.boss.plugin.tab.codeeditor.EditorTabInfo
import ai.rever.boss.plugin.tab.diff.DiffTabInfo
import ai.rever.boss.plugin.tab.diff.DiffTabType
import ai.rever.boss.plugin.tab.fluck.FluckTabType
import ai.rever.boss.plugin.tab.jupyter.JupyterTabInfo
import ai.rever.boss.plugin.tab.terminal.TerminalTabInfo
import ai.rever.boss.plugin.tab.terminal.TerminalTabType
import ai.rever.boss.plugin.ui.BossTheme
import ai.rever.boss.plugin.workspace.uniqueId
import ai.rever.boss.project.DefaultWorkingDirectory
import ai.rever.boss.topofmind.ActiveTab
import ai.rever.boss.utils.CleanupRunner
import ai.rever.boss.utils.extractFileName
import ai.rever.boss.utils.logging.BossLogger
import ai.rever.boss.utils.logging.LogCategory
import ai.rever.boss.window.LocalWindowFullscreen
import ai.rever.boss.window.WindowAppearanceSettings
import ai.rever.boss.window.WindowAppearanceSettingsManager
import ai.rever.boss.window.WindowProjectStateRegistry
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.hoverable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.Icon
import androidx.compose.material.Surface
import androidx.compose.material.Text
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.CloseFullscreen
import androidx.compose.material.icons.outlined.Code
import androidx.compose.runtime.*
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.arkivanov.decompose.extensions.compose.subscribeAsState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlin.math.roundToInt
import kotlin.random.Random

// Sealed class representing the split tree structure
sealed class SplitNode {
    data class Panel(
        val id: String,
        val tabsComponent: BossTabsComponent,
    ) : SplitNode()

    data class VerticalSplit(
        val left: SplitNode,
        val right: SplitNode,
    ) : SplitNode()

    data class HorizontalSplit(
        val top: SplitNode,
        val bottom: SplitNode,
    ) : SplitNode()
}

/** A split that has been asked for and is waiting on the tab that will fill it. */
data class PendingSplit(
    val panelId: String,
    val direction: SplitDirection,
)

enum class SplitOrientation {
    HORIZONTAL, // Split top/bottom
    VERTICAL, // Split left/right
}

/**
 * Which side of a pane the NEW pane goes on.
 *
 * [SplitOrientation] says only which way the divider runs. For a long time that was the whole
 * answer, because a new pane always went second - to the right, or below - and the two menu
 * entries that could ask for one were worded to match ("Split Right", "Split Down").
 *
 * The split map's four regions ask for the other two, so the side is now part of the request
 * rather than implied by it. [placeBefore] is the whole difference: the new pane takes the
 * left or top half and the original moves over.
 */
enum class SplitDirection(
    val orientation: SplitOrientation,
    val placeBefore: Boolean,
) {
    LEFT(SplitOrientation.VERTICAL, placeBefore = true),
    RIGHT(SplitOrientation.VERTICAL, placeBefore = false),
    UP(SplitOrientation.HORIZONTAL, placeBefore = true),
    DOWN(SplitOrientation.HORIZONTAL, placeBefore = false),
    ;

    /** How this direction is worded to the user. */
    val displayName: String
        get() =
            when (this) {
                LEFT -> "Left"
                RIGHT -> "Right"
                UP -> "Above"
                DOWN -> "Below"
            }
}

/**
 * Represents the screen bounds of a panel in global coordinates.
 */
data class PanelBounds(
    val x: Float,
    val y: Float,
    val width: Float,
    val height: Float,
) {
    val left: Float get() = x
    val right: Float get() = x + width
    val top: Float get() = y
    val bottom: Float get() = y + height

    val centerX: Float get() = x + width / 2
    val centerY: Float get() = y + height / 2

    /** Check if this bounds overlaps with another vertically */
    fun hasVerticalOverlapWith(other: PanelBounds): Boolean = !(bottom <= other.top || top >= other.bottom)

    /** Check if this bounds overlaps with another horizontally */
    fun hasHorizontalOverlapWith(other: PanelBounds): Boolean = !(right <= other.left || left >= other.right)
}

/**
 * Navigation direction for spatial panel navigation.
 */
enum class NavigationDirection {
    LEFT,
    RIGHT,
    UP,
    DOWN,
}

private val splitViewLogger = BossLogger.forComponent("SplitView")

@Stable
class SplitViewState(
    internal val tabRegistry: TabRegistry,
    private val windowId: String,
    initialTabsComponent: BossTabsComponent? = null,
) {
    /**
     * Scope for the deferred opens in [requireTabTypeThen].
     *
     * Window-lived and cancelled by [dispose], which `BossAppStartupEffects`
     * calls from a `DisposableEffect` keyed on this state alone. What it holds is
     * a wait of up to five minutes on a person answering a dialog, so closing the
     * window has to abandon that rather than leave a coroutine holding a
     * reference to a disposed window's panels.
     *
     * `Dispatchers.Main`: every continuation ends in an `addTab`, which touches
     * Compose state.
     */
    private val openScope = CoroutineScope(Dispatchers.Main + SupervisorJob())
    internal val htmlFileOpens = HtmlFileOpenQueue()

    /**
     * Cancels the deferred opens. Called when this state leaves the composition.
     *
     * Deliberately NOT called from `SplitViewStateRegistry.unregister`, which was
     * the first attempt: that runs from a `DisposableEffect` keyed on seven
     * values, only one of which is this state, so a change to any of the other
     * six would cancel a live window's scope and leave every later deferred open
     * silently doing nothing.
     */
    internal fun dispose() {
        val cleanup = CleanupRunner("SplitViewState", mapOf("windowId" to windowId))
        cleanup.run("Deferred tab opens") { openScope.cancel() }
        cleanup.run("HTML file open queue") { htmlFileOpens.close() }
    }

    /**
     * Runs [open] once [typeId]'s plugin is available, asking the user to install
     * or enable it if it is not.
     *
     * Every open below goes through this, because the alternative is what shipped:
     * `addTab` logs "Dropped tab - no factory registered for its type", returns
     * -1, and every caller ignores it - so with the browser plugin absent the OS
     * could hand BOSS a link and nothing whatsoever appeared.
     *
     * The fast path is synchronous in effect: [TabTypeAvailability.require]
     * returns immediately when the type is registered, which is the normal case,
     * and `launch` on `Dispatchers.Main` from the UI thread runs the continuation
     * without yielding to another frame. The suspension only happens when there
     * is genuinely something to wait for.
     *
     * @param purpose what the user was trying to do, for the dialog's copy.
     */
    internal fun requireTabTypeThen(
        typeId: TabTypeId,
        purpose: String,
        open: () -> Unit,
    ) {
        if (tabRegistry.isRegistered(typeId)) {
            open()
            return
        }
        openScope.launch {
            if (!TabTypeAvailability.require(tabRegistry, typeId, purpose)) return@launch
            // The wait can be five minutes long, because what it waits for is a
            // person answering a dialog. Cancelling the scope is the primary
            // guard; this is the one that survives a window teardown that did not
            // reach it, rather than adding a tab to a panel tree nothing renders.
            if (SplitViewStateRegistry.getState(windowId) !== this@SplitViewState) {
                splitViewLogger.debug(
                    LogCategory.UI,
                    "Dropping a deferred open; its window is gone",
                    mapOf("typeId" to typeId.typeId),
                )
                return@launch
            }
            open()
        }
    }

    // Root node of the split tree
    private var _rootNode =
        mutableStateOf<SplitNode>(
            SplitNode.Panel(
                id = "main",
                tabsComponent = initialTabsComponent ?: BossTabsComponent(createBossAppContext, tabRegistry, windowId),
            ),
        )
    val rootNode: SplitNode get() = _rootNode.value

    // One FocusRequester per panel, handed out rather than remembered by whoever needs one.
    //
    // A panel attaches its own to the Box it draws, and a tab bar uses it to give focus back to
    // that panel after closing a tab from a menu. With a bar per panel the two were the same
    // composition and a local `remember` sufficed; the window-level vertical bar is outside every
    // panel, so the requester has to live somewhere both can reach.
    private val panelFocusRequesters = mutableMapOf<String, FocusRequester>()

    /**
     * The pane shown alone, filling the split area, or null when the split is laid out normally.
     *
     * Zoom hides panes; it does not close them. The split tree is untouched, so exiting restores
     * the arrangement exactly - and every pane's tabs go on existing while zoomed, which is what
     * lets the window bar keep listing them.
     *
     * It follows the active pane rather than pinning one: activating another pane while zoomed
     * shows that one. Otherwise clicking a tab in another pane's group would appear to do
     * nothing, which is the same complaint the single bar was built to answer.
     */
    var zoomedPanelId by mutableStateOf<String?>(null)
        private set

    /**
     * Names the user has given panes, by id.
     *
     * A pane has no name of its own: what the map and the group headers show is derived from
     * where it sits - "Left", "Top right", "Pane 3" - which is true but says nothing about what
     * is in it. This overrides that for panes someone has bothered to name.
     *
     * Held in the window rather than in the split tree, and so NOT persisted: PanelConfig is a
     * published serialized type and adding a field to it is an ABI change for every plugin that
     * holds one. A name therefore lasts as long as the window does. See renamePanel.
     */
    private val panelNames = mutableStateMapOf<String, String>()

    /** The name someone gave this pane, or null to fall back to its position. */
    fun panelName(panelId: String): String? = panelNames[panelId]

    /** Name a pane, or clear the name with a blank string. */
    fun renamePanel(
        panelId: String,
        name: String,
    ) {
        if (name.isBlank()) panelNames.remove(panelId) else panelNames[panelId] = name.trim()
    }

    /**
     * A split waiting on the tab that will fill it.
     *
     * Splitting a pane cannot make an EMPTY one: `checkAndCloseEmptyPanels` closes a panel with no
     * tabs about 50ms later, so the split would appear to do nothing at all. So the pane menu asks
     * for a tab FIRST and the split happens with that tab in hand, through
     * `splitPanel(tabToMove = ...)` - the new pane is never empty for even a frame.
     *
     * Held here rather than in BossAppState because both ends already have the split state: the
     * map that requests it and the dialog that fulfils it.
     */
    var pendingSplit by mutableStateOf<PendingSplit?>(null)
        private set

    /** Ask for a tab, then split [panelId] and put that tab in the new pane. */
    fun requestSplitWithNewTab(
        panelId: String,
        direction: SplitDirection,
    ) {
        pendingSplit = PendingSplit(panelId, direction)
    }

    /**
     * Take the pending split, if there is one. Returns null when the next tab is an ordinary one.
     *
     * Consumed rather than read, so a dialog dismissed and reopened later does not split on a tab
     * nobody asked to be split.
     */
    fun consumePendingSplit(): PendingSplit? = pendingSplit.also { pendingSplit = null }

    /** Forget a split that was asked for and then abandoned. */
    fun cancelPendingSplit() {
        pendingSplit = null
    }

    /** Show this pane alone. */
    fun zoomPanel(panelId: String) {
        setActivePanel(panelId)
        zoomedPanelId = panelId
    }

    /** Put the split back. */
    fun exitZoom() {
        zoomedPanelId = null
    }

    // Track active panel for file operations
    private var _activePanelId = mutableStateOf("main")
    val activePanelId: String get() = _activePanelId.value
    val activePanelIdState: State<String> get() = _activePanelId

    // Track last interacted tab ID
    private var _lastInteractedTabId: String? = null

    // Track panel activation history for MOST_RECENT_ACTIVE mode in terminal link handling
    // Maintains order of recently activated panels (most recent first, limited to last 10)
    private val _panelActivationHistory = mutableListOf("main")

    // Track preserved workspace states.
    //
    // A state MAP rather than a plain one: these keys are what `liveWorkspaceIds` reports, and
    // that is read from composition. A plain map would leave the workspace menu marking whatever
    // was true when it last happened to recompose.
    private val preservedWorkspaceStates = mutableStateMapOf<String, PreservedWorkspaceState>()
    private var selectedWorkspaceId by mutableStateOf<String?>(null)
    internal var workspaceSelectionRevision: Long = 0L
        private set
    private var _currentWorkspaceId: String?
        get() = selectedWorkspaceId
        set(value) {
            if (value != selectedWorkspaceId) workspaceSelectionRevision++
            selectedWorkspaceId = value
        }
    val currentWorkspaceId: String? get() = _currentWorkspaceId

    /**
     * Rebind the displayed tree after it is saved under [workspaceId].
     *
     * This changes only the window-local Space identity. It deliberately does not preserve,
     * restore, or replace any layout tree.
     */
    fun rebindCurrentWorkspace(workspaceId: String) {
        _currentWorkspaceId = workspaceId
    }

    /**
     * Every workspace this window is actually running, displayed or not.
     *
     * Switching workspaces does not tear the old one down: `preserveCurrentState` keeps its whole
     * split tree, and those are live BossTabsComponents with live tabs - which is why
     * `collectAllTabs` walks the preserved states too. So one window runs several workspaces at
     * once and shows one of them, and "which workspaces are running" is this set, not the single
     * id of the one on screen.
     */
    val liveWorkspaceIds: Set<String>
        get() = preservedWorkspaceStates.keys + setOfNotNull(_currentWorkspaceId)

    /**
     * One workspace this window is running: which it is, and the split tree it is running.
     *
     * What the multi-Space session record is written from. `liveWorkspaceIds` answers WHICH
     * workspaces are running and `panelsInWorkspace` answers what panes one has, but neither hands
     * back the TREE, and the tree is the shape - a flat list of panes cannot say which of them are
     * beside each other.
     */
    data class RunningWorkspace(
        val workspaceId: String,
        /**
         * The name recorded when this tree was preserved, or "" for the one on screen.
         *
         * Empty for the current workspace because nothing has preserved it yet - the caller knows
         * its name, from `WorkspaceManager.currentWorkspace`. A preserved state carries the name
         * `preserveCurrentState` was given, which is the name of the workspace whose tree it is.
         */
        val workspaceName: String,
        val rootNode: SplitNode,
    )

    /**
     * Every workspace this window is running, preserved ones first and the one on screen LAST.
     *
     * The order matches [liveWorkspaceIds]'s composition and is not the order anything is restored
     * in - `restoreOrder` derives that from which workspace was active, because what has to be
     * applied last is whichever one was showing.
     */
    fun runningWorkspaces(): List<RunningWorkspace> =
        preservedWorkspaceStates.map { (workspaceId, preserved) ->
            RunningWorkspace(
                workspaceId = workspaceId,
                workspaceName = preserved.workspaceName,
                rootNode = preserved.rootNode,
            )
        } +
            listOfNotNull(
                _currentWorkspaceId?.let { currentId ->
                    RunningWorkspace(workspaceId = currentId, workspaceName = "", rootNode = _rootNode.value)
                },
            )

    // Data class to hold preserved state
    data class PreservedWorkspaceState(
        val rootNode: SplitNode,
        val activePanelId: String,
        val workspaceName: String = "",
    )

    // Track panel positions for spatial navigation

    /**
     * Maps panel IDs to their screen bounds.
     * Updated by RenderSplitNode via onGloballyPositioned callbacks.
     */
    private val _panelBounds = mutableStateMapOf<String, PanelBounds>()

    /**
     * Update the bounds for a specific panel.
     * Called from Compose layout during positioning.
     */
    fun updatePanelBounds(
        panelId: String,
        bounds: PanelBounds,
    ) {
        _panelBounds[panelId] = bounds
    }

    /**
     * Get the current bounds for a panel, or null if not yet positioned.
     */
    fun getPanelBounds(panelId: String): PanelBounds? = _panelBounds[panelId]

    /**
     * Clear bounds for a specific panel (e.g., when removed).
     */
    fun clearPanelBounds(panelId: String) {
        _panelBounds.remove(panelId)
    }

    // Debounce active panel changes to prevent rapid oscillation from spurious focus events.
    // 50ms chosen based on observed oscillation intervals (~8ms) - provides enough filtering
    // while remaining responsive to genuine user interactions.
    private val lastActivePanelChangeTime =
        java.util.concurrent.atomic
            .AtomicLong(0L)
    private val activePanelDebounceMs = 50L

    fun setActivePanel(panelId: String) {
        // Zoom follows. See zoomedPanelId for why it is not a pinned pane.
        if (zoomedPanelId != null) zoomedPanelId = panelId
        // Skip if already active
        if (panelId == _activePanelId.value) return

        // Debounce: ignore rapid changes (likely spurious focus events from Compose recomposition)
        // Uses AtomicLong for thread-safe timestamp comparison (see docs/THREADING.md)
        val now = System.currentTimeMillis()
        val lastChange = lastActivePanelChangeTime.get()
        if (now - lastChange < activePanelDebounceMs) return

        // Atomic update to prevent race conditions if called from multiple threads
        if (!lastActivePanelChangeTime.compareAndSet(lastChange, now)) return

        _activePanelId.value = panelId
        // Record in activation history for MOST_RECENT_ACTIVE mode
        recordPanelActivation(panelId)
    }

    /**
     * Records a panel activation in the history.
     * Moves the panel to the front of the list (most recent), removes duplicates,
     * and limits history to last 10 panels.
     */
    private fun recordPanelActivation(panelId: String) {
        _panelActivationHistory.remove(panelId)
        _panelActivationHistory.add(0, panelId)
        // Limit to last 10 panels to avoid unbounded growth
        while (_panelActivationHistory.size > 10) {
            _panelActivationHistory.removeAt(_panelActivationHistory.size - 1)
        }
    }

    fun trackTabInteraction(
        panelId: String,
        tabId: String,
    ) {
        _lastInteractedTabId = tabId
        setActivePanel(panelId) // Now handles both active and lastInteracted
    }

    fun getLastInteractedTabComponent(): BossTabsComponent? = findPanel(_activePanelId.value)?.tabsComponent

    fun getActiveTabsComponent(): BossTabsComponent? = findPanel(_activePanelId.value)?.tabsComponent

    companion object {
        private val BROWSER_FILE_EXTENSIONS =
            setOf(
                // Images
                "png",
                "jpg",
                "jpeg",
                "gif",
                "svg",
                "bmp",
                "ico",
                "webp",
                // Documents
                "pdf",
                // Video
                "mp4",
                "webm",
                "mov",
                "avi",
                "mkv",
                // Audio
                "mp3",
                "wav",
                "flac",
                "aac",
                "m4a",
                "ogg",
            )

        fun shouldOpenInBrowser(fileName: String): Boolean {
            val ext = fileName.substringAfterLast('.', "").lowercase()
            return ext in BROWSER_FILE_EXTENSIONS
        }

        fun isHtmlFile(fileName: String): Boolean {
            val ext = fileName.substringAfterLast('.', "").lowercase()
            return ext == "html" || ext == "htm"
        }

        fun toFileUrl(filePath: String): String =
            java.io
                .File(filePath)
                .toURI()
                .toString()
    }

    @Suppress("ReturnCount")
    fun openFileInActivePanel(
        filePath: String,
        fileName: String,
        line: Int = 0,
    ) {
        // A source location (search result / go-to-definition) is explicit editor intent.
        if (line > 0) {
            openFileInEditorTab(filePath, fileName)
            return
        }

        // Route browser-renderable files (images, PDFs) to the browser tab
        if (shouldOpenInBrowser(fileName)) {
            openUrlInActivePanel(toFileUrl(filePath), fileName)
            return
        }

        // Route .html / .htm files based on user preference
        if (isHtmlFile(fileName)) {
            openScope.launch {
                htmlFileOpens.enqueue(filePath, fileName)
            }
            return
        }

        // Route .ipynb to the notebook editor — but only when the jupyter-notebook
        // plugin is actually registered. If it isn't, fall through to the code editor
        // rather than creating an unrenderable/blank notebook tab.
        if (fileName.substringAfterLast('.', "").equals("ipynb", ignoreCase = true) &&
            tabRegistry.isRegistered(JupyterTabInfo.TYPE_ID)
        ) {
            openNotebookTab(filePath, fileName)
            return
        }

        openFileInEditorTab(filePath, fileName)
    }

    /**
     * Force-open a file in a browser tab, bypassing smart file routing.
     * Used by "Open With > Browser" context menu action / explicit override.
     */
    fun openFileInBrowserTab(
        filePath: String,
        fileName: String,
    ) {
        openUrlInActivePanel(toFileUrl(filePath), fileName)
    }

    /**
     * Open a `.ipynb` file as a Jupyter notebook tab. Mirrors
     * [openFileInEditorTab]'s dedupe-then-add behavior, but creates a
     * [JupyterTabInfo] (rendered by the jupyter-notebook plugin).
     */
    fun openNotebookTab(
        filePath: String,
        fileName: String,
    ) {
        val activeComponent = getActiveTabsComponent() ?: return

        findPanelWithNotebookTab(filePath)?.let { (panelId, component, tabIndex) ->
            component.selectTab(tabIndex)
            setActivePanel(panelId)
            return
        }

        val notebookTab = JupyterTabInfo.create(filePath, title = fileName)
        activeComponent.addTab(notebookTab).takeIf { it >= 0 }?.let {
            activeComponent.selectTab(it)
        }
    }

    private fun findPanelWithNotebookTab(filePath: String): PanelTabMatch? =
        findPanelWithTabMatching { tab ->
            tab is JupyterTabInfo && TabPaths.pathsMatch(tab.filePath, filePath)
        }

    /** Find the first panel containing a tab that satisfies [predicate]. */
    private fun findPanelWithTabMatching(predicate: (TabInfo) -> Boolean): PanelTabMatch? {
        getAllPanels().forEach { panel ->
            val tabIndex =
                panel.tabsComponent.tabsState.value.tabs
                    .indexOfFirst(predicate)
            if (tabIndex >= 0) {
                return PanelTabMatch(panel.id, panel.tabsComponent, tabIndex)
            }
        }
        return null
    }

    /**
     * Force-open a file in the code editor, bypassing smart file routing.
     * Used by "Open With > Editor" context menu action.
     */
    fun openFileInEditorTab(
        filePath: String,
        fileName: String,
    ) {
        requireTabTypeThen(CodeEditorTabType.typeId, "Opening $fileName") {
            openFileInEditorTabNow(filePath, fileName)
        }
    }

    private fun openFileInEditorTabNow(
        filePath: String,
        fileName: String,
    ) {
        val activeComponent = getActiveTabsComponent() ?: return

        // Check if file is already open in an editor tab in any panel
        findPanelWithEditorTab(filePath)?.let { (panelId, component, tabIndex) ->
            component.selectTab(tabIndex)
            setActivePanel(panelId)
            return
        }

        // File not open, create new tab in active panel
        val fileIconInfo = FileIcons.forFile(fileName)
        val editorTab =
            EditorTabInfo(
                id = "editor-${Random.nextLong()}",
                typeId =
                    ai.rever.boss.components.registery
                        .TabTypeId("editor"),
                title = fileName,
                icon = fileIconInfo.icon,
                tabIcon =
                    ai.rever.boss.plugin.api.TabIcon
                        .Vector(fileIconInfo.icon, fileIconInfo.color),
                filePath = filePath,
            )
        activeComponent.addTab(editorTab).takeIf { it >= 0 }?.let {
            activeComponent.selectTab(it)
        }
    }

    /**
     * Open a git diff in the active panel (from a [DiffOpenEvent], i.e. the
     * git data provider's `openDiff` or a deep link). The diff tab type is
     * registered by the editor-tab PLUGIN, not the host, so the gate is real:
     * with that plugin absent or still starting, [requireTabTypeThen] waits for
     * the type (or prompts) rather than dropping the open.
     */
    fun openDiffTabInActivePanel(event: DiffOpenEvent) {
        requireTabTypeThen(DiffTabType.typeId, "Opening diff") {
            openDiffTabNow(event)
        }
    }

    private fun openDiffTabNow(event: DiffOpenEvent) {
        val activeComponent = getActiveTabsComponent() ?: return

        // Reuse an open diff of the same thing, like every other open path.
        // Without this, clicking a changed file added a tab per click.
        findPanelWithDiffTab(event)?.let { (panelId, component, tabIndex) ->
            component.selectTab(tabIndex)
            setActivePanel(panelId)
            return
        }

        val diffTab =
            DiffTabInfo.create(
                filePath = event.filePath,
                staged = event.staged,
                fromRef = event.fromRef,
                toRef = event.toRef,
            )
        activeComponent.addTab(diffTab).takeIf { it >= 0 }?.let {
            activeComponent.selectTab(it)
        }
    }

    /**
     * Open a URL in the active panel
     *
     * If the URL is already open in any panel, switches to that tab.
     * Otherwise, creates a new Fluck browser tab in the active panel.
     * If no active panel exists (app just started), uses the first available panel.
     *
     * @param url The URL to open
     * @param title Initial title for the tab
     */
    fun openUrlInActivePanel(
        url: String,
        title: String,
        forceNewTab: Boolean = false,
    ) {
        requireTabTypeThen(FluckTabType.typeId, "Opening $title") {
            openUrlInActivePanelNow(url, title, forceNewTab)
        }
    }

    private fun openUrlInActivePanelNow(
        url: String,
        title: String,
        forceNewTab: Boolean,
    ) {
        val activeComponent = getActiveTabsComponent()

        // If no active component, this is likely the first URL on app startup
        // Find any available panel to add the tab to
        if (activeComponent == null) {
            // Try to get first available panel
            val firstPanel = getAllPanels().firstOrNull()
            if (firstPanel == null) {
                splitViewLogger.error(LogCategory.UI, "No panels available to create tab")
                return
            }

            val component = firstPanel.tabsComponent

            // Create tab in first available panel
            val fluckTab =
                FluckTabInfo(
                    id = "fluck-${Random.nextLong()}",
                    typeId = TabTypeId("fluck"),
                    _title = title,
                    url = url,
                )

            val tabIndex = component.addTab(fluckTab)
            if (tabIndex >= 0) {
                component.selectTab(tabIndex)
                setActivePanel(firstPanel.id)
            } else {
                splitViewLogger.error(LogCategory.UI, "Failed to add tab to panel")
            }
            return
        }

        // Check if URL is already open in any panel (skip if forceNewTab is true)
        if (!forceNewTab) {
            findPanelWithUrl(url)?.let { (panelId, component) ->
                component.tabsState.value.tabs
                    .indexOfFirst { tab ->
                        tab is FluckTabInfo &&
                            tab.currentUrl == url // Only check current URL to avoid focusing tabs that navigated away
                    }.takeIf { it >= 0 }
                    ?.let { tabIndex ->
                        component.selectTab(tabIndex)
                        setActivePanel(panelId)
                    }
                return
            }
        }

        // URL not open, create new Fluck tab in active panel
        val fluckTab =
            FluckTabInfo(
                id = "fluck-${Random.nextLong()}",
                typeId = TabTypeId("fluck"),
                _title = title,
                url = url,
            )
        activeComponent.addTab(fluckTab).takeIf { it >= 0 }?.let {
            activeComponent.selectTab(it)
        }
    }

    /**
     * Open a terminal tab in the active panel
     *
     * Creates a new terminal tab in the active panel.
     * If no active panel exists (app just started), uses the first available panel.
     *
     * @param command Optional initial command to run in the terminal
     * @param workingDirectory Optional working directory for the terminal (overrides project path)
     */
    fun openTerminalInActivePanel(
        command: String? = null,
        workingDirectory: String? = null,
    ) {
        requireTabTypeThen(TerminalTabType.typeId, "Opening a terminal") {
            openTerminalInActivePanelNow(command, workingDirectory)
        }
    }

    /**
     * Where a terminal opened in this window should start.
     *
     * Extracted from [openTerminalInActivePanelNow] to keep that function under
     * the length limit once the availability gate split it in two; the rule it
     * encodes is worth reading on its own anyway.
     *
     * `selectedOrNull` on the override too, not just `?:`. A run configuration
     * with an unset working directory reaches here as "", which is not null, so
     * it would pass straight through to the terminal service and land in the home
     * directory - the thing this is meant to stop. Blank counts as absent, the
     * same rule DefaultWorkingDirectory applies to a project path.
     */
    private fun terminalWorkingDirectory(workingDirectory: String?): String {
        val projectPath =
            WindowProjectStateRegistry
                .get(windowId)
                ?.selectedProject
                ?.value
                ?.path ?: ""
        return DefaultWorkingDirectory.selectedOrNull(workingDirectory)
            ?: DefaultWorkingDirectory.resolve(projectPath)
    }

    /**
     * Mint a tab id that no tab this window is running already holds. [uniqueId]'s random
     * suffix is what makes a same-millisecond collision vanishingly rare; the lookup is
     * the deterministic backstop, since a tab id is addressed across every workspace
     * this window has live.
     */
    private fun mintTabId(prefix: String): String {
        var id = uniqueId(prefix)
        while (findTabLocation(id) != null) {
            id = uniqueId(prefix)
        }
        return id
    }

    @Suppress("ReturnCount")
    internal fun openTerminalInActivePanelNow(
        command: String?,
        workingDirectory: String?,
    ): TerminalTabInfo? {
        val activeComponent = getActiveTabsComponent()
        val terminalWorkingDir = terminalWorkingDirectory(workingDirectory)

        // If no active component, this is likely the first terminal on app startup
        // Find any available panel to add the tab to
        if (activeComponent == null) {
            // Try to get first available panel
            val firstPanel = getAllPanels().firstOrNull()
            if (firstPanel == null) {
                splitViewLogger.error(LogCategory.UI, "No panels available to create terminal tab")
                return null
            }

            val component = firstPanel.tabsComponent

            // Create terminal tab in first available panel
            val terminalTab =
                TerminalTabInfo(
                    id = mintTabId("terminal"),
                    typeId = TabTypeId("terminal"),
                    title = if (command != null) "Terminal: $command" else "Terminal",
                    initialCommand = command,
                    workingDirectory = terminalWorkingDir,
                )

            val tabIndex = component.addTab(terminalTab)
            if (tabIndex >= 0) {
                component.selectTab(tabIndex)
                setActivePanel(firstPanel.id)
                splitViewLogger.debug(
                    LogCategory.UI,
                    "Terminal tab created in first panel",
                    if (command !=
                        null
                    ) {
                        mapOf("command" to command)
                    } else {
                        emptyMap()
                    },
                )
                return terminalTab
            } else {
                splitViewLogger.error(LogCategory.UI, "Failed to add terminal tab to panel")
                return null
            }
        }

        // Create new terminal tab in active panel
        val terminalTab =
            TerminalTabInfo(
                id = mintTabId("terminal"),
                typeId = TabTypeId("terminal"),
                title = if (command != null) "Terminal: $command" else "Terminal",
                initialCommand = command,
                workingDirectory = terminalWorkingDir,
            )

        val tabIndex = activeComponent.addTab(terminalTab)
        if (tabIndex >= 0) {
            activeComponent.selectTab(tabIndex)
            splitViewLogger.debug(LogCategory.UI, "Terminal tab created", if (command != null) mapOf("command" to command) else emptyMap())
            return terminalTab
        } else {
            splitViewLogger.error(LogCategory.UI, "Failed to create terminal tab")
            return null
        }
    }

    /**
     * Finds the panel containing a tab with the given ID by recursively searching the split tree.
     * Returns null if no panel contains a tab with that ID.
     */
    private fun findPanelContainingTab(tabId: String): SplitNode.Panel? {
        fun searchNode(node: SplitNode): SplitNode.Panel? =
            when (node) {
                is SplitNode.Panel -> {
                    if (node.tabsComponent.tabsState.value.tabs
                            .any { it.id == tabId }
                    ) {
                        node
                    } else {
                        null
                    }
                }

                is SplitNode.VerticalSplit -> {
                    searchNode(node.left) ?: searchNode(node.right)
                }

                is SplitNode.HorizontalSplit -> {
                    searchNode(node.top) ?: searchNode(node.bottom)
                }
            }
        return searchNode(_rootNode.value)
    }

    fun splitPanel(
        panelId: String,
        orientation: SplitOrientation,
        tabToMove: TabInfo? = null,
        detachedTab: BossTabsComponent.DetachedTab? = null,
        /**
         * Put the new pane in the left or top half, moving the original over.
         *
         * Defaults to false, which is what every caller did before the split map could ask for
         * a direction: the original keeps its side and the new pane goes second.
         */
        placeBefore: Boolean = false,
    ): String {
        // Mutually exclusive by contract: passing both would adopt the live component AND
        // add a copy of the same tab, duplicating it across the two panels.
        require(tabToMove == null || detachedTab == null) {
            "splitPanel: pass either tabToMove (copy) or detachedTab (move), not both"
        }
        if (findPanel(panelId) == null) {
            // A detached tab is already out of its source panel: silently returning would
            // lose it from the UI while its live component (e.g. a Chromium process) keeps
            // running — the leak this mechanism exists to eliminate. Rescue it into the
            // first available panel instead ("main" always exists).
            detachedTab?.let { detached ->
                splitViewLogger.warn(
                    LogCategory.UI,
                    "splitPanel target panel missing; rescuing detached tab",
                    mapOf(
                        "targetPanelId" to panelId,
                        "tabId" to detached.config.id,
                    ),
                )
                val rescue = getAllPanels().firstOrNull()
                if (rescue != null) {
                    val index = rescue.tabsComponent.adoptTab(detached)
                    if (index >= 0) rescue.tabsComponent.selectTab(index)
                    setActivePanel(rescue.id)
                } else {
                    detached.destroy()
                }
            }
            return panelId
        }

        // Create new panel with copied tab
        val newPanelId = "split-${Random.nextLong()}"
        val newComponent = BossTabsComponent(createBossAppContext, tabRegistry, windowId)

        // A tab detached from another panel (cross-panel edge drag) transfers its live
        // component instance — no copy, no reload, and nothing left behind to leak.
        detachedTab?.let { detached ->
            val newIndex = newComponent.adoptTab(detached)
            if (newIndex >= 0) newComponent.selectTab(newIndex)
        }

        // Copy tab if specified
        tabToMove?.let { tab ->
            // For FluckTabInfo, get fresh instance from source panel to get latest navigation state
            // This ensures we copy the current URL, not the stale URL from when drag started
            val freshTab =
                if (tab is FluckTabInfo) {
                    // Find the panel containing this tab
                    val sourcePanel = findPanelContainingTab(tab.id)
                    val foundTab =
                        sourcePanel
                            ?.tabsComponent
                            ?.tabsState
                            ?.value
                            ?.tabs
                            ?.find { it.id == tab.id } as? FluckTabInfo
                    foundTab ?: tab // Fallback to provided tab if not found
                } else {
                    tab
                }

            val copiedTab =
                when (freshTab) {
                    is EditorTabInfo -> {
                        freshTab.copy(id = "editor-${Random.nextLong()}")
                    }

                    is FluckTabInfo -> {
                        freshTab.copy(
                            id = "fluck-${Random.nextLong()}",
                            url = freshTab.currentUrl, // Set initial URL to current URL (Issue #406)
                            _currentUrl = freshTab.currentUrl, // Preserve the current URL
                            navigationHistory = freshTab.navigationHistory.toMutableList(), // Deep copy the history
                        )
                    }

                    is TerminalTabInfo -> {
                        freshTab.copy(id = "terminal-${Random.nextLong()}")
                    }

                    is JupyterTabInfo -> {
                        freshTab.copy(id = JupyterTabInfo.newId())
                    }

                    // PanelHostTabInfo deliberately falls through uncopied: its id is fixed
                    // ("panel-tab:<panelId>") and it renders the panel's single cached component
                    // instance, so a copy would compose that instance in two tabs at once.
                    // Splitting MOVES it instead — see below.
                    else -> {
                        freshTab
                    }
                }

            val newIndex = newComponent.addTab(copiedTab)
            if (newIndex >= 0) newComponent.selectTab(newIndex)

            // Move semantics for panel-host tabs: remove the original (still present for
            // context-menu Split Right/Down and same-panel edge drops; the cross-panel drag
            // handler removed it before calling splitPanel) only AFTER the new hosting tab
            // was created, so the hosted-as-tab count never transiently drops to zero and
            // unhides the sidebar panel. newComponent isn't in the split tree yet, so the
            // search below can only ever find the original.
            if (copiedTab is PanelHostTabInfo && newIndex >= 0) {
                // recordForReopen = false: this is the second half of a move, and the tab is
                // already live in newComponent by the time it runs.
                findPanelContainingTab(copiedTab.id)
                    ?.tabsComponent
                    ?.removeTabById(copiedTab.id, recordForReopen = false)
            }
        }

        // Create new panel node
        val newPanelNode = SplitNode.Panel(newPanelId, newComponent)

        // Replace the panel node with a split node
        _rootNode.value =
            replacePanelWithSplit(
                _rootNode.value,
                panelId,
                orientation,
                newPanelNode,
                placeBefore,
            )

        return newPanelId
    }

    private fun replacePanelWithSplit(
        node: SplitNode,
        targetPanelId: String,
        orientation: SplitOrientation,
        newPanel: SplitNode.Panel,
        placeBefore: Boolean,
    ): SplitNode =
        when (node) {
            is SplitNode.Panel -> {
                if (node.id == targetPanelId) {
                    // Replace this panel with a split. The original keeps all its tabs either
                    // way; placeBefore only decides which half it ends up in.
                    when (orientation) {
                        SplitOrientation.VERTICAL -> {
                            SplitNode.VerticalSplit(
                                left = if (placeBefore) newPanel else node,
                                right = if (placeBefore) node else newPanel,
                            )
                        }

                        SplitOrientation.HORIZONTAL -> {
                            SplitNode.HorizontalSplit(
                                top = if (placeBefore) newPanel else node,
                                bottom = if (placeBefore) node else newPanel,
                            )
                        }
                    }
                } else {
                    node
                }
            }

            is SplitNode.VerticalSplit -> {
                SplitNode.VerticalSplit(
                    left = replacePanelWithSplit(node.left, targetPanelId, orientation, newPanel, placeBefore),
                    right = replacePanelWithSplit(node.right, targetPanelId, orientation, newPanel, placeBefore),
                )
            }

            is SplitNode.HorizontalSplit -> {
                SplitNode.HorizontalSplit(
                    top = replacePanelWithSplit(node.top, targetPanelId, orientation, newPanel, placeBefore),
                    bottom = replacePanelWithSplit(node.bottom, targetPanelId, orientation, newPanel, placeBefore),
                )
            }
        }

    fun closePanel(panelId: String) {
        // Don't close the main panel if it's the only one
        if (panelId == "main" && getAllPanels().size == 1) return

        // First, dispose all tabs in the panel being closed
        findPanel(panelId)?.let { panel ->
            panel.tabsComponent.clearAllTabs()
        }

        // A zoomed pane that is being closed cannot stay zoomed onto nothing.
        if (zoomedPanelId == panelId) zoomedPanelId = null
        // Ids are not reused, but a name outliving its pane is a leak with a user-visible tail:
        // it would reappear if one ever were.
        panelNames.remove(panelId)

        _rootNode.value = removePanel(_rootNode.value, panelId)

        // Clean up activation history to prevent accumulation of deleted panel IDs
        _panelActivationHistory.remove(panelId)

        // If active panel was closed, switch to first available
        if (_activePanelId.value == panelId) {
            getAllPanels().firstOrNull()?.let {
                _activePanelId.value = it.id
            }
        }
    }

    private fun removePanel(
        node: SplitNode,
        targetPanelId: String,
    ): SplitNode =
        when (node) {
            is SplitNode.Panel -> {
                // If this is the panel to remove, return a marker that it should be removed
                if (node.id == targetPanelId) {
                    // Return a special marker - we'll handle this in the parent
                    node // For now, return the node and let parent handle it
                } else {
                    node
                }
            }

            is SplitNode.VerticalSplit -> {
                // Check if the target panel is in left subtree
                if (node.left is SplitNode.Panel && node.left.id == targetPanelId) {
                    // Left panel should be removed, return right
                    node.right
                } else if (node.right is SplitNode.Panel && node.right.id == targetPanelId) {
                    // Right panel should be removed, return left
                    node.left
                } else {
                    // Recursively check deeper in the tree
                    val newLeft =
                        if (isPanelInNode(node.left, targetPanelId)) {
                            removePanel(node.left, targetPanelId)
                        } else {
                            node.left
                        }
                    val newRight =
                        if (isPanelInNode(node.right, targetPanelId)) {
                            removePanel(node.right, targetPanelId)
                        } else {
                            node.right
                        }

                    // If either side is now empty, promote the other side
                    when {
                        newLeft === node.left && newRight === node.right -> node

                        // No change
                        else -> SplitNode.VerticalSplit(newLeft, newRight)
                    }
                }
            }

            is SplitNode.HorizontalSplit -> {
                // Check if the target panel is in top subtree
                if (node.top is SplitNode.Panel && node.top.id == targetPanelId) {
                    // Top panel should be removed, return bottom
                    node.bottom
                } else if (node.bottom is SplitNode.Panel && node.bottom.id == targetPanelId) {
                    // Bottom panel should be removed, return top
                    node.top
                } else {
                    // Recursively check deeper in the tree
                    val newTop =
                        if (isPanelInNode(node.top, targetPanelId)) {
                            removePanel(node.top, targetPanelId)
                        } else {
                            node.top
                        }
                    val newBottom =
                        if (isPanelInNode(node.bottom, targetPanelId)) {
                            removePanel(node.bottom, targetPanelId)
                        } else {
                            node.bottom
                        }

                    // If either side is now empty, promote the other side
                    when {
                        newTop === node.top && newBottom === node.bottom -> node

                        // No change
                        else -> SplitNode.HorizontalSplit(newTop, newBottom)
                    }
                }
            }
        }

    private fun isPanelInNode(
        node: SplitNode,
        panelId: String,
    ): Boolean =
        when (node) {
            is SplitNode.Panel -> node.id == panelId
            is SplitNode.VerticalSplit -> isPanelInNode(node.left, panelId) || isPanelInNode(node.right, panelId)
            is SplitNode.HorizontalSplit -> isPanelInNode(node.top, panelId) || isPanelInNode(node.bottom, panelId)
        }

    /**
     * Find a panel by its ID.
     * Returns null if no panel with the given ID exists.
     */
    internal fun findPanel(panelId: String): SplitNode.Panel? = findPanelInNode(_rootNode.value, panelId)

    private fun findPanelInNode(
        node: SplitNode,
        panelId: String,
    ): SplitNode.Panel? =
        when (node) {
            is SplitNode.Panel -> {
                if (node.id == panelId) node else null
            }

            is SplitNode.VerticalSplit -> {
                findPanelInNode(node.left, panelId) ?: findPanelInNode(node.right, panelId)
            }

            is SplitNode.HorizontalSplit -> {
                findPanelInNode(node.top, panelId) ?: findPanelInNode(node.bottom, panelId)
            }
        }

    private fun findPanelWithFile(filePath: String): Pair<String, BossTabsComponent>? {
        val fileUrl = toFileUrl(filePath)
        getAllPanels().forEach { panel ->
            if (panel.tabsComponent.tabsState.value.tabs.any { tab ->
                    (tab is EditorTabInfo && tab.filePath == filePath) ||
                        (tab is FluckTabInfo && tab.currentUrl == fileUrl)
                }
            ) {
                return panel.id to panel.tabsComponent
            }
        }
        return null
    }

    private data class PanelTabMatch(
        val panelId: String,
        val component: BossTabsComponent,
        val tabIndex: Int,
    )

    /**
     * An open diff of the same scope: same file, same side of the index, same
     * refs. A staged diff and a working-tree diff of one file are different
     * views and each gets its own tab, as in VS Code.
     */
    private fun findPanelWithDiffTab(event: DiffOpenEvent): PanelTabMatch? =
        findPanelWithTabMatching { tab ->
            tab is DiffTabInfo &&
                diffTabMatches(tab, event.filePath, event.staged, event.fromRef, event.toRef)
        }

    private fun findPanelWithEditorTab(filePath: String): PanelTabMatch? {
        // A blank path never matches: normalize("") is "", so a blank query
        // would focus the first Untitled editor tab.
        if (filePath.isBlank()) return null
        // pathsMatch keeps the canonicalPath syscalls out of the common case
        // (identical spellings), paying for them only on a lexical mismatch.
        return findPanelWithTabMatching { tab ->
            tab is EditorTabInfo && TabPaths.pathsMatch(tab.filePath, filePath)
        }
    }

    /**
     * Find the panel that contains a tab with the given URL
     *
     * @param url The URL to search for
     * @return Pair of panel ID and BossTabsComponent if found, null otherwise
     */
    private fun findPanelWithUrl(url: String): Pair<String, BossTabsComponent>? {
        getAllPanels().forEach { panel ->
            if (panel.tabsComponent.tabsState.value.tabs.any { tab ->
                    tab is FluckTabInfo &&
                        tab.currentUrl == url // Only check current URL to avoid focusing tabs that navigated away
                }
            ) {
                return panel.id to panel.tabsComponent
            }
        }
        return null
    }

    /**
     * This panel's focus requester, created on first ask.
     *
     * Deliberately not tied to a composition: the panel and its tab bar ask on different frames
     * and in either order, and both must get the same instance or the bar's `requestFocus` lands
     * on something nothing is attached to.
     */
    fun focusRequesterFor(panelId: String): FocusRequester = panelFocusRequesters.getOrPut(panelId) { FocusRequester() }

    /**
     * Drop a panel's focus requester once that panel is really gone.
     *
     * Guarded by the tree rather than by the caller, because the dispose that calls this also
     * fires when a panel's composition is merely re-keyed - and dropping a live panel's requester
     * would hand out a second one while the first is still the attached one.
     */
    internal fun releaseFocusRequester(panelId: String) {
        if (findPanel(panelId) == null) panelFocusRequesters.remove(panelId)
    }

    fun getAllPanels(): List<SplitNode.Panel> = getAllPanelsInNode(_rootNode.value)

    private fun getAllPanelsInNode(node: SplitNode): List<SplitNode.Panel> =
        when (node) {
            is SplitNode.Panel -> {
                listOf(node)
            }

            is SplitNode.VerticalSplit -> {
                getAllPanelsInNode(node.left) + getAllPanelsInNode(node.right)
            }

            is SplitNode.HorizontalSplit -> {
                getAllPanelsInNode(node.top) + getAllPanelsInNode(node.bottom)
            }
        }

    /**
     * Synchronously dispose all browser tabs in all panels.
     * Called when the window is closing to ensure JxBrowser instances
     * are fully closed before AWT window destruction.
     *
     * This is critical for preventing crashes when closing windows:
     * - JxBrowser browsers must be disposed BEFORE the AWT window is destroyed
     * - The dispose is synchronous (blocking) to ensure completion before window destruction
     * - Prevents EXC_BAD_ACCESS crashes in getWindowHandle native code
     */
    fun disposeAllBrowsersBlocking() {
        val cleanup = CleanupRunner("SplitViewState", mapOf("windowId" to windowId))
        getAllPanels().forEach { panel ->
            cleanup.run("Panel browser tabs ${panel.id}") { panel.tabsComponent.disposeAllTabsBlocking() }
        }
        cleanup.run("Window plugin browsers") { disposePluginBrowsers(windowId) }
    }

    /**
     * Check if any splits exist (more than one panel).
     */
    fun hasSplits(): Boolean = getAllPanels().size > 1

    /**
     * Check if any tabs exist in any panel.
     */
    fun hasTabs(): Boolean =
        getAllPanels().any { panel ->
            panel.tabsComponent.tabsState.value.tabs
                .isNotEmpty()
        }

    /**
     * Get the first panel that is not the currently active panel.
     * Useful for opening content in an existing split.
     */
    fun getOtherPanel(): SplitNode.Panel? {
        val allPanels = getAllPanels()
        return allPanels.firstOrNull { it.id != activePanelId }
    }

    /**
     * Get the most recently active panel that is not the specified panel.
     * Uses panel activation history to prefer panels the user recently interacted with.
     * Useful for opening content in a split other than where the action originated.
     *
     * @param excludePanelId The panel ID to exclude from the search
     * @return The most recently active panel with a different ID, or null if only one panel exists
     */
    fun getOtherPanelExcluding(excludePanelId: String): SplitNode.Panel? {
        val allPanels = getAllPanels()
        val allPanelIds = allPanels.map { it.id }.toSet()

        // Find the most recently activated panel (excluding the specified one) that still exists
        for (panelId in _panelActivationHistory) {
            if (panelId != excludePanelId && panelId in allPanelIds) {
                return allPanels.firstOrNull { it.id == panelId }
            }
        }

        // Fallback: return the first available panel that isn't the excluded one
        return allPanels.firstOrNull { it.id != excludePanelId }
    }

    /**
     * Get the first panel that is not the specified panel (FIRST_AVAILABLE mode).
     * Unlike getOtherPanelExcluding which uses activation history, this simply
     * returns the first panel in the tree traversal order.
     *
     * @param excludePanelId The panel ID to exclude from the search
     * @return The first available panel with a different ID, or null if only one panel exists
     */
    fun getFirstOtherPanelExcluding(excludePanelId: String): SplitNode.Panel? =
        getAllPanels().firstOrNull {
            it.id !=
                excludePanelId
        }

    /**
     * Find the panel that contains a tab with the given ID.
     * Issue #347: Used for runner terminal management.
     *
     * @param tabId The tab ID to search for
     * @return The panel containing the tab, or null if not found
     */
    fun findPanelWithTab(tabId: String): SplitNode.Panel? =
        getAllPanels().find { panel ->
            panel.tabsComponent.tabsState.value.tabs
                .any { it.id == tabId }
        }

    // Spatial Navigation Methods

    /**
     * Find the best panel to navigate to in the given direction from the active panel.
     * Returns null if no suitable panel exists in that direction.
     */
    fun findPanelInDirection(direction: NavigationDirection): SplitNode.Panel? {
        val currentBounds = getPanelBounds(activePanelId) ?: return null
        val allPanels = getAllPanels().filter { it.id != activePanelId }

        return when (direction) {
            NavigationDirection.LEFT -> findClosestPanelToLeft(currentBounds, allPanels)
            NavigationDirection.RIGHT -> findClosestPanelToRight(currentBounds, allPanels)
            NavigationDirection.UP -> findClosestPanelAbove(currentBounds, allPanels)
            NavigationDirection.DOWN -> findClosestPanelBelow(currentBounds, allPanels)
        }
    }

    /**
     * Find the closest panel to the left of the current bounds.
     * Prioritizes panels with maximum vertical overlap.
     */
    private fun findClosestPanelToLeft(
        currentBounds: PanelBounds,
        allPanels: List<SplitNode.Panel>,
    ): SplitNode.Panel? {
        data class Candidate(
            val panel: SplitNode.Panel,
            val bounds: PanelBounds,
            val overlap: Float,
            val distance: Float,
        )

        val candidates =
            allPanels.mapNotNull { panel ->
                val bounds = getPanelBounds(panel.id) ?: return@mapNotNull null

                // Panel must be to the left (right edge <= current left edge, with small tolerance)
                if (bounds.right > currentBounds.left + 1f) return@mapNotNull null

                // Calculate vertical overlap
                val overlapTop = maxOf(currentBounds.top, bounds.top)
                val overlapBottom = minOf(currentBounds.bottom, bounds.bottom)
                val overlap = maxOf(0f, overlapBottom - overlapTop)

                // Must have some vertical overlap to be reachable
                if (overlap <= 0f) return@mapNotNull null

                // Calculate horizontal distance (gap between panels)
                val distance = currentBounds.left - bounds.right

                Candidate(panel, bounds, overlap, distance)
            }

        if (candidates.isEmpty()) return null

        // Sort by overlap (descending), then by distance (ascending)
        val best =
            candidates.maxByOrNull { candidate ->
                candidate.overlap * 1000f - candidate.distance
            }!!

        return best.panel
    }

    /**
     * Find the closest panel to the right of the current bounds.
     */
    private fun findClosestPanelToRight(
        currentBounds: PanelBounds,
        allPanels: List<SplitNode.Panel>,
    ): SplitNode.Panel? {
        data class Candidate(
            val panel: SplitNode.Panel,
            val bounds: PanelBounds,
            val overlap: Float,
            val distance: Float,
        )

        val candidates =
            allPanels.mapNotNull { panel ->
                val bounds = getPanelBounds(panel.id) ?: return@mapNotNull null

                // Panel must be to the right (left edge >= current right edge)
                if (bounds.left < currentBounds.right - 1f) return@mapNotNull null

                // Calculate vertical overlap
                val overlapTop = maxOf(currentBounds.top, bounds.top)
                val overlapBottom = minOf(currentBounds.bottom, bounds.bottom)
                val overlap = maxOf(0f, overlapBottom - overlapTop)

                if (overlap <= 0f) return@mapNotNull null

                // Calculate horizontal distance
                val distance = bounds.left - currentBounds.right

                Candidate(panel, bounds, overlap, distance)
            }

        if (candidates.isEmpty()) return null

        val best =
            candidates.maxByOrNull { candidate ->
                candidate.overlap * 1000f - candidate.distance
            }!!

        return best.panel
    }

    /**
     * Find the closest panel above the current bounds.
     * Prioritizes panels with maximum horizontal overlap.
     */
    private fun findClosestPanelAbove(
        currentBounds: PanelBounds,
        allPanels: List<SplitNode.Panel>,
    ): SplitNode.Panel? {
        data class Candidate(
            val panel: SplitNode.Panel,
            val bounds: PanelBounds,
            val overlap: Float,
            val distance: Float,
        )

        val candidates =
            allPanels.mapNotNull { panel ->
                val bounds = getPanelBounds(panel.id) ?: return@mapNotNull null

                // Panel must be above (bottom edge <= current top edge)
                if (bounds.bottom > currentBounds.top + 1f) return@mapNotNull null

                // Calculate horizontal overlap
                val overlapLeft = maxOf(currentBounds.left, bounds.left)
                val overlapRight = minOf(currentBounds.right, bounds.right)
                val overlap = maxOf(0f, overlapRight - overlapLeft)

                if (overlap <= 0f) return@mapNotNull null

                // Calculate vertical distance
                val distance = currentBounds.top - bounds.bottom

                Candidate(panel, bounds, overlap, distance)
            }

        if (candidates.isEmpty()) return null

        val best =
            candidates.maxByOrNull { candidate ->
                candidate.overlap * 1000f - candidate.distance
            }!!

        return best.panel
    }

    /**
     * Find the closest panel below the current bounds.
     */
    private fun findClosestPanelBelow(
        currentBounds: PanelBounds,
        allPanels: List<SplitNode.Panel>,
    ): SplitNode.Panel? {
        data class Candidate(
            val panel: SplitNode.Panel,
            val bounds: PanelBounds,
            val overlap: Float,
            val distance: Float,
        )

        val candidates =
            allPanels.mapNotNull { panel ->
                val bounds = getPanelBounds(panel.id) ?: return@mapNotNull null

                // Panel must be below (top edge >= current bottom edge)
                if (bounds.top < currentBounds.bottom - 1f) return@mapNotNull null

                // Calculate horizontal overlap
                val overlapLeft = maxOf(currentBounds.left, bounds.left)
                val overlapRight = minOf(currentBounds.right, bounds.right)
                val overlap = maxOf(0f, overlapRight - overlapLeft)

                if (overlap <= 0f) return@mapNotNull null

                // Calculate vertical distance
                val distance = bounds.top - currentBounds.bottom

                Candidate(panel, bounds, overlap, distance)
            }

        if (candidates.isEmpty()) return null

        val best =
            candidates.maxByOrNull { candidate ->
                candidate.overlap * 1000f - candidate.distance
            }!!

        return best.panel
    }

    fun checkAndCloseEmptyPanels() {
        // First, count how many panels we have in total
        val allPanels = getAllPanels()

        // If we only have one panel, don't close it regardless of tabs
        if (allPanels.size <= 1) return

        // Find all empty panels
        val emptyPanels =
            allPanels.filter { panel ->
                panel.tabsComponent.tabsState.value.tabs
                    .isEmpty()
            }

        // If all panels are empty, keep the main one
        if (emptyPanels.size == allPanels.size) {
            emptyPanels.filter { it.id != "main" }.forEach { panel ->
                closePanel(panel.id)
            }
        } else {
            // Close all empty panels
            emptyPanels.forEach { panel ->
                closePanel(panel.id)
            }
        }
    }

    fun clearAllPanels() {
        // The outgoing tree becomes unreachable the moment _rootNode is reassigned, so
        // its tabs are disposed HERE: destroy() is what releases a browser or terminal
        // tab's native process, and closeCurrentWorkspace clears tabs through the same
        // clearAllTabs path for that reason. A tree still held by preserveCurrentState is
        // exempt - it must survive to be restored on switch-back, and its live tabs keep
        // moving through moveTabToWorkspace and collectAllActiveTabs while preserved.
        val outgoingRoot = _rootNode.value
        val stillPreserved = preservedWorkspaceStates.values.any { it.rootNode === outgoingRoot }
        if (!stillPreserved) {
            getAllPanels().forEach { panel -> panel.tabsComponent.clearAllTabs() }
        }
        // Reset to single main panel
        val mainComponent = BossTabsComponent(createBossAppContext, tabRegistry, windowId)
        _rootNode.value =
            SplitNode.Panel(
                id = "main",
                tabsComponent = mainComponent,
            )
        _activePanelId.value = "main"
    }

    fun preserveCurrentState(
        workspaceId: String,
        workspaceName: String = "",
    ) {
        // Save current state before switching
        _currentWorkspaceId?.let { currentId ->
            preservedWorkspaceStates[currentId] =
                PreservedWorkspaceState(
                    rootNode = _rootNode.value,
                    activePanelId = _activePanelId.value,
                    workspaceName = workspaceName,
                )
        }
        _currentWorkspaceId = workspaceId
    }

    /**
     * Stop running the workspace this window is showing, instead of preserving it.
     *
     * The opposite of [preserveCurrentState] and the other half of a switch. Two things have to
     * happen, and neither is implied by simply applying the next workspace over the top:
     *
     * - Its tabs are CLEARED. Applying a workspace replaces the root node, which drops the
     *   reference to the old tree but disposes nothing - so its browsers would keep running with
     *   nothing on screen pointing at them, which is the memory this is meant to free.
     * - Any state preserved for it on an EARLIER visit is dropped. Otherwise closing a workspace
     *   you had previously kept would leave that older copy behind, and switching back would
     *   restore a layout from two visits ago.
     */
    fun closeCurrentWorkspace() {
        val currentId = _currentWorkspaceId ?: return
        preservedWorkspaceStates.remove(currentId)
        getAllPanels().forEach { panel -> panel.tabsComponent.clearAllTabs() }
    }

    /**
     * Stop running [workspaceId], whether or not it is the one on screen.
     *
     * [closeCurrentWorkspace] cannot do this and the reason is structural rather than an
     * oversight: it clears tabs through [getAllPanels], which reads `_rootNode.value`, so it only
     * ever reaches the tree being shown. [panelsInWorkspace] walks the preserved trees as well -
     * it was added for cross-workspace tab addressing - so a Space this window is merely holding
     * can now be closed from a list that names it, which is what Top of Mind's Space rows are.
     *
     * Closing the CURRENT Space leaves the window on an emptied tree, exactly as
     * [closeCurrentWorkspace] does; closing any other simply drops it. The saved file is untouched
     * either way, so a closed Space reopens from the picker - but its unsaved arrangement is gone,
     * because nothing preserved it.
     *
     * @return true if the Space was running here. False means it was not, so nothing was closed.
     */
    fun closeWorkspace(workspaceId: String): Boolean {
        val isCurrent = workspaceId == _currentWorkspaceId
        if (!isCurrent && !preservedWorkspaceStates.containsKey(workspaceId)) return false
        val panels = panelsInWorkspace(workspaceId)
        preservedWorkspaceStates.remove(workspaceId)
        panels.forEach { panel -> panel.tabsComponent.clearAllTabs() }
        return true
    }

    /**
     * Whether a preserved tree is held for [workspaceId] - a peek that claims nothing.
     *
     * `restorePreservedState` cannot answer this: its miss branch still repoints
     * [_currentWorkspaceId], and `applyWorkspace` must defer that claim until the incoming
     * layout is proven to build, or a refused apply would file the live tree under an id that
     * was never applied.
     */
    fun hasPreservedState(workspaceId: String): Boolean = preservedWorkspaceStates.containsKey(workspaceId)

    /**
     * Drop a preserved snapshot WITHOUT touching the tree it points at.
     *
     * For the refused-switch path in `WorkspaceSwitch`: the snapshot was just restored to the
     * screen, so `closeWorkspace` would clear the very tree the user is looking at - the map
     * entry is the only thing to drop.
     */
    fun discardPreservedState(workspaceId: String) {
        preservedWorkspaceStates.remove(workspaceId)
    }

    fun restorePreservedState(workspaceId: String): Boolean {
        // Check if we have a preserved state for this workspace
        val preservedState = preservedWorkspaceStates[workspaceId]
        return if (preservedState != null) {
            // Restore the preserved state
            _rootNode.value = preservedState.rootNode
            _activePanelId.value = preservedState.activePanelId
            _currentWorkspaceId = workspaceId
            true
        } else {
            _currentWorkspaceId = workspaceId
            false
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────────────────
    // Cross-workspace addressing
    //
    // collectAllActiveTabs walks the current tree AND the preserved ones, so a plugin can SEE
    // every tab this window is running. Every write path below it - findPanel, getAllPanels,
    // selectTabInPanel - reads _rootNode.value only, so nothing could ACT on a tab that was not
    // on screen. These close that asymmetry.
    // ─────────────────────────────────────────────────────────────────────────────────────────

    /** Where a tab lives: which running workspace, and which panel inside it. */
    data class TabLocation(
        val workspaceId: String,
        val panel: SplitNode.Panel,
    )

    /** The root of a workspace this window is running, current or preserved; null if it is not. */
    private fun rootNodeForWorkspace(workspaceId: String): SplitNode? =
        if (workspaceId == _currentWorkspaceId) {
            _rootNode.value
        } else {
            preservedWorkspaceStates[workspaceId]?.rootNode
        }

    /** Every panel of a running workspace, in depth-first order. Empty if it is not running. */
    fun panelsInWorkspace(workspaceId: String): List<SplitNode.Panel> =
        rootNodeForWorkspace(workspaceId)?.let { getAllPanelsInNode(it) } ?: emptyList()

    /**
     * The panel a running workspace would activate, which is where a tab moved into it lands.
     *
     * Falls back to its first panel: a preserved state records the activePanelId from the moment
     * it was preserved, and nothing keeps that honest if the panel was closed afterwards.
     */
    fun activePanelIdForWorkspace(workspaceId: String): String? {
        val panels = panelsInWorkspace(workspaceId)
        if (panels.isEmpty()) return null
        val preferred =
            if (workspaceId == _currentWorkspaceId) {
                _activePanelId.value
            } else {
                preservedWorkspaceStates[workspaceId]?.activePanelId
            }
        return panels.firstOrNull { it.id == preferred }?.id ?: panels.first().id
    }

    /** Find a tab anywhere this window is running it, not only on screen. */
    fun findTabLocation(tabId: String): TabLocation? {
        for (workspaceId in liveWorkspaceIds) {
            val panel =
                panelsInWorkspace(workspaceId).firstOrNull { panel ->
                    panel.tabsComponent.tabsState.value.tabs
                        .any { it.id == tabId }
                }
            if (panel != null) return TabLocation(workspaceId, panel)
        }
        return null
    }

    /**
     * Move a tab into another workspace this window is running, keeping it alive.
     *
     * The component instance and its lifecycle transfer as-is (see
     * [BossTabsComponent.detachTab] / [BossTabsComponent.adoptTab]), so a browser tab keeps its
     * page and its playing media rather than being destroyed here and rebuilt from config there.
     *
     * Deliberately does NOT switch workspaces and does NOT select the tab in its new panel: a move
     * is usually filing something away, and both of those are the caller's to ask for afterwards.
     *
     * UI thread only, like every other tab mutation.
     *
     * @return true if the tab moved.
     */
    @Suppress("ReturnCount")
    fun moveTabToWorkspace(
        tabId: String,
        targetWorkspaceId: String,
        /**
         * The pane to land in, or null to let the workspace's active pane take it.
         *
         * Named, this also makes a move WITHIN one workspace meaningful, which the workspace-only
         * verb had to refuse: without a pane there is nothing to distinguish "move it to where it
         * already is" from a real request. The same-pane check below still refuses that.
         */
        targetPanelId: String? = null,
        /**
         * Where in the destination pane's list the tab should sit, or null to append.
         *
         * Only meaningful alongside [targetPanelId]: an index into a pane nobody named is an index
         * into a list the caller cannot see. It is also what makes a move WITHIN one pane a real
         * request - a reorder - where without it there is nothing to do.
         */
        targetIndex: Int? = null,
    ): Boolean {
        val source = findTabLocation(tabId) ?: return false
        if (targetPanelId == null && source.workspaceId == targetWorkspaceId) return false
        val targetPanel = destinationPanel(targetWorkspaceId, targetPanelId) ?: return false
        // Identity, not id. Panel ids are unique only WITHIN a tree, and every workspace's first
        // pane is called "main" - comparing ids would reject the commonest move there is.
        if (targetPanel.tabsComponent === source.panel.tabsComponent) {
            // Landing in the pane it is already in is a REORDER when an index says where, and
            // nothing at all when it does not. Detach and adopt would work here too and must not
            // be used: it would destroy and rebuild a lifecycle to change a list position.
            return targetIndex != null && reorderWithinPanel(targetPanel, tabId, targetIndex)
        }

        // Same shape as TabDropHandler.handleTabDropResult's MoveToPanel branch, and for the same
        // reasons: transfer the live instance when we can; fall back to recreate-from-config only
        // when the tab ENTRY survived without its component; drop the move when the tab is gone
        // entirely, rather than resurrecting something that was closed underneath us.
        val detached = source.panel.tabsComponent.detachTab(tabId)
        val moved =
            if (detached != null) {
                // A non-null DetachedTab must be adopted or destroyed or its component leaks.
                targetPanel.tabsComponent.adoptTab(detached) >= 0
            } else {
                val config =
                    source.panel.tabsComponent.tabsState.value.tabs
                        .firstOrNull { it.id == tabId }
                if (config != null && source.panel.tabsComponent.removeTabById(tabId)) {
                    targetPanel.tabsComponent.addTab(config) >= 0
                } else {
                    false
                }
            }
        if (!moved) {
            splitViewLogger.warn(
                LogCategory.UI,
                "moveTabToWorkspace: target refused the tab",
                mapOf(
                    "tabId" to tabId,
                    "from" to source.workspaceId,
                    "to" to targetWorkspaceId,
                    "toPanel" to (targetPanelId ?: "active"),
                ),
            )
            return false
        }

        // Adopted at the END of the destination's list, so an index is applied afterwards. There is
        // no adopt-at-index on BossTabsComponent, and one move within the pane it just landed in is
        // cheaper than adding one.
        if (targetIndex != null) reorderWithinPanel(targetPanel, tabId, targetIndex)

        pruneEmptyPanelsIn(source.workspaceId)
        return true
    }

    /**
     * The pane a move should land in, or null when there is not one.
     *
     * A NAMED pane that the workspace does not have is refused rather than fallen back on: a caller
     * with the wrong idea of the layout must not have the tab quietly land somewhere else, where
     * neither it nor the user watching the tab move would learn anything.
     */
    private fun destinationPanel(
        targetWorkspaceId: String,
        targetPanelId: String?,
    ): SplitNode.Panel? {
        val panels = panelsInWorkspace(targetWorkspaceId)
        val wanted = targetPanelId ?: activePanelIdForWorkspace(targetWorkspaceId) ?: return null
        return panels.firstOrNull { it.id == wanted }
    }

    /**
     * Put [tabId] at [targetIndex] within [panel], and say whether anything moved.
     *
     * The index is clamped rather than rejected. A caller computes it from a list it read a frame
     * ago - a tab can close in between - and "as near as asked" is a better answer to that than
     * refusing a move the user has already committed to with a drop.
     *
     * Internal rather than private because the drag path needs the same two steps: `adoptTab`
     * appends and there is no adopt-at-index, so `TabDropHandler` lands a cross-pane drop by
     * adopting and then calling this. A second copy would be the one that forgot to clamp, or the
     * one that reached `tabsNavigation.moveTab` directly and skipped `pinnedCountAfterMove`.
     */
    internal fun reorderWithinPanel(
        panel: SplitNode.Panel,
        tabId: String,
        targetIndex: Int,
    ): Boolean {
        val tabs = panel.tabsComponent.tabsState.value.tabs
        val from = tabs.indexOfFirst { it.id == tabId }
        val to = targetIndex.coerceIn(0, tabs.lastIndex)
        val moves = from >= 0 && from != to
        if (moves) panel.tabsComponent.moveTab(from, to)
        return moves
    }

    /**
     * Close panes the move emptied.
     *
     * Two paths because the two kinds of tree are different objects. The current one is live and
     * has activation history, bounds and focus requesters hanging off it, so it goes through
     * [checkAndCloseEmptyPanels]. A preserved one is an immutable snapshot in a state map: it is
     * rewritten, never mutated, and none of that bookkeeping applies to a tree nothing is showing.
     */
    @Suppress("ReturnCount")
    private fun pruneEmptyPanelsIn(workspaceId: String) {
        if (workspaceId == _currentWorkspaceId) {
            checkAndCloseEmptyPanels()
            return
        }
        val state = preservedWorkspaceStates[workspaceId] ?: return
        val pruned = pruneEmptyPanels(state.rootNode) ?: return
        if (pruned === state.rootNode) return
        val survivors = getAllPanelsInNode(pruned).map { it.id }
        preservedWorkspaceStates[workspaceId] =
            state.copy(
                rootNode = pruned,
                // The recorded active panel may be the one we just dropped, and restorePreservedState
                // writes it straight into _activePanelId - which would leave the restored workspace
                // pointing at a panel that is not in its own tree.
                activePanelId = state.activePanelId.takeIf { it in survivors } ?: survivors.first(),
            )
    }

    /**
     * Drop empty panes from a detached tree, collapsing splits that lose a side.
     *
     * Pure: returns a new tree, or the same instance when nothing was empty. Null only if EVERY
     * pane is empty, which the caller reads as "leave it alone" - a workspace with no panels at
     * all has nothing to restore into.
     */
    private fun pruneEmptyPanels(node: SplitNode): SplitNode? =
        when (node) {
            is SplitNode.Panel -> {
                node.takeIf {
                    it.tabsComponent.tabsState.value.tabs
                        .isNotEmpty()
                }
            }

            is SplitNode.VerticalSplit -> {
                prunedSplit(node, node.left, node.right, SplitNode::VerticalSplit)
            }

            is SplitNode.HorizontalSplit -> {
                prunedSplit(node, node.top, node.bottom, SplitNode::HorizontalSplit)
            }
        }

    /** One side surviving collapses the split into it; both surviving unchanged reuses [original]. */
    private fun prunedSplit(
        original: SplitNode,
        first: SplitNode,
        second: SplitNode,
        rebuild: (SplitNode, SplitNode) -> SplitNode,
    ): SplitNode? {
        val prunedFirst = pruneEmptyPanels(first)
        val prunedSecond = pruneEmptyPanels(second)
        if (prunedFirst == null || prunedSecond == null) return prunedFirst ?: prunedSecond
        return if (prunedFirst === first && prunedSecond === second) original else rebuild(prunedFirst, prunedSecond)
    }

    /**
     * Select a tab wherever this window is running it, including in a workspace that is not on
     * screen - in which case it becomes that workspace's selected tab, ready for when you switch
     * to it, without dragging the current workspace anywhere.
     *
     * @return true if the tab was found and selected.
     */
    @Suppress("ReturnCount")
    fun selectTabAnywhere(tabId: String): Boolean {
        val location = findTabLocation(tabId) ?: return false
        val tabs = location.panel.tabsComponent.tabsState.value.tabs
        val index = tabs.indexOfFirst { it.id == tabId }
        if (index < 0) return false
        location.panel.tabsComponent.selectTab(index)
        if (location.workspaceId == _currentWorkspaceId) {
            setActivePanel(location.panel.id)
        } else {
            // setActivePanel writes _activePanelId, which belongs to the tree on screen; pointing
            // it at a panel from another workspace would leave the current workspace with no valid
            // active panel. Record it on the preserved state instead, where restore reads it.
            preservedWorkspaceStates[location.workspaceId]?.let { state ->
                preservedWorkspaceStates[location.workspaceId] = state.copy(activePanelId = location.panel.id)
            }
        }
        return true
    }

    /**
     * Put a workspace this window is already RUNNING back on screen.
     *
     * The cheap half of a workspace switch. A normal switch has to read a saved [LayoutWorkspace]
     * off disk and rebuild the tree from its config; this one does not, because the tree is still
     * here - it was preserved when you left. So it is only ever preserve-the-current-one and
     * restore-the-other, which is exactly what `applyWorkspace` collapses to for a live workspace
     * anyway (it early-returns once [restorePreservedState] succeeds).
     *
     * **This moves the SPLIT VIEW only.** `WorkspaceManager.currentWorkspace` is a separate notion
     * that the workspace menu and every plugin reading `WorkspaceDataProvider` observe, and nothing
     * here can reach it. A caller must update that too or the two disagree about which workspace is
     * showing - see `ApiActiveTabsProviderAdapter.selectTab`, which does both.
     *
     * UI thread only.
     *
     * @return false if that workspace is not running here, or is already the one on screen.
     */
    @Suppress("ReturnCount")
    fun switchToLiveWorkspace(
        workspaceId: String,
        leavingWorkspaceName: String = "",
    ): Boolean {
        if (workspaceId == _currentWorkspaceId) return false
        if (workspaceId !in liveWorkspaceIds) return false
        // Preserves the CURRENT tree under the current id and then points _currentWorkspaceId at
        // the target; restore then swaps the tree in. Both, in this order, or leaving a workspace
        // drops its layout.
        preserveCurrentState(workspaceId, leavingWorkspaceName)
        return restorePreservedState(workspaceId)
    }

    /** Close a tab wherever this window is running it, including in a workspace not on screen. */
    @Suppress("ReturnCount")
    fun closeTabAnywhere(tabId: String): Boolean {
        val location = findTabLocation(tabId) ?: return false
        if (!location.panel.tabsComponent.removeTabById(tabId)) return false
        pruneEmptyPanelsIn(location.workspaceId)
        return true
    }

    fun getPanelTabsComponent(panelId: String): BossTabsComponent? = findPanel(panelId)?.tabsComponent

    /**
     * Get a panel by its ID.
     */
    fun getPanel(panelId: String): SplitNode.Panel? = findPanel(panelId)

    fun selectTabInPanel(
        tabId: String,
        panelId: String,
    ) {
        val panel = findPanel(panelId)
        if (panel != null) {
            // Set the panel as active
            setActivePanel(panelId)

            // Find the tab index and select it
            val tabsComponent = panel.tabsComponent
            val tabs = tabsComponent.tabsState.value.tabs
            val tabIndex = tabs.indexOfFirst { it.id == tabId }

            if (tabIndex >= 0) {
                tabsComponent.selectTab(tabIndex)
            }
        }
    }

    /**
     * What the vertical tab bar calls each pane - a name the user gave it, else "Left", "Top right",
     * "Pane 3" - or an empty map when there is only one pane and so nothing to distinguish.
     *
     * Line for line the same derivation `WindowVerticalTabBar` uses for its group headers: a
     * `panelName` beats the derived position, the position comes from `paneLabel` over
     * `paneGlyphs` on the panes' MEASURED rectangles, and an unmeasured pane falls through to
     * "Pane N" rather than to nothing. Deliberately the same, so a panel listing these tabs and the
     * bar listing the same tabs cannot disagree about what a pane is called.
     *
     * `ActiveTab.splitPosition` has carried a comment promising exactly these values since it was
     * declared and was never once populated, so every consumer saw null and had to invent its own
     * naming from the saved layout - a different source of truth, which goes stale the moment a pane
     * is split without saving.
     *
     * Measured, so it is right for any arrangement, nested ones included, and follows a divider as
     * it is dragged. Only the workspace on screen has bounds at all; a preserved one answers
     * "Pane N", which is honest about position without inventing a side it may not be on.
     */
    private fun splitPositionsFor(panelsInOrder: List<SplitNode.Panel>): Map<String, String> {
        if (panelsInOrder.size <= 1) return emptyMap()
        val glyphs = paneGlyphs(panelsInOrder.map { it.id }, ::getPanelBounds)
        return panelsInOrder.withIndex().associate { (index, panel) ->
            panel.id to (panelName(panel.id) ?: paneLabel(index, glyphs[panel.id]))
        }
    }

    /**
     * What every tab collected out of one preserved workspace's tree has in common.
     *
     * One parameter rather than four: the two collectors recurse, so each addition was passed
     * through every call site twice more, and the pane names are the fourth.
     */
    private data class WorkspaceTabContext(
        val workspaceId: String,
        val workspaceName: String,
        val windowId: String,
        val splitPositions: Map<String, String>,
    )

    /**
     * The same names for a workspace running BEHIND the one on screen, where nothing was measured.
     *
     * A preserved workspace's panes were never composed, so they have no bounds; the rectangles
     * come from its split tree with every divider assumed centred. That assumption cannot change
     * the answer - [paneLabel] asks only which edges a pane touches and which axis it spans, and no
     * divider position changes either - so a workspace names its panes identically before and after
     * it comes on screen. Which is the point: Top of Mind lists every running workspace, and a
     * naming that only worked for the one on screen would be the drift it exists to remove.
     *
     * Deliberately NOT consulting [panelName]. Panel ids are unique only within one tree - every
     * workspace's first pane is called `main` - so a name the user gave a pane here would be
     * returned for the pane of that name in every other workspace too. The pane on screen is
     * `getAllPanels()`, which is one tree and has no such ambiguity.
     */
    private fun splitPositionsForNode(root: SplitNode): Map<String, String> {
        val rects = mutableListOf<Pair<String, PanelBounds>>()
        collectPaneRects(root, PanelBounds(0f, 0f, 1f, 1f), rects)
        if (rects.size <= 1) return emptyMap()
        val byId = rects.toMap()
        val glyphs = paneGlyphs(rects.map { it.first }) { byId[it] }
        return rects.withIndex().associate { (index, entry) ->
            entry.first to paneLabel(index, glyphs[entry.first])
        }
    }

    private fun collectPaneRects(
        node: SplitNode,
        area: PanelBounds,
        into: MutableList<Pair<String, PanelBounds>>,
    ) {
        val halfWidth = area.width / 2f
        val halfHeight = area.height / 2f
        when (node) {
            is SplitNode.Panel -> {
                into.add(node.id to area)
            }

            is SplitNode.VerticalSplit -> {
                collectPaneRects(node.left, PanelBounds(area.x, area.y, halfWidth, area.height), into)
                collectPaneRects(node.right, PanelBounds(area.x + halfWidth, area.y, halfWidth, area.height), into)
            }

            is SplitNode.HorizontalSplit -> {
                collectPaneRects(node.top, PanelBounds(area.x, area.y, area.width, halfHeight), into)
                collectPaneRects(node.bottom, PanelBounds(area.x, area.y + halfHeight, area.width, halfHeight), into)
            }
        }
    }

    private fun inventoryWorkspaceId(windowId: String) = _currentWorkspaceId ?: "unsaved-window-$windowId"

    private fun defaultInventoryWorkspaceName(
        workspaceId: String,
        windowId: String,
    ): String =
        when (workspaceId) {
            "last-session" -> "Last Session"
            "unsaved-window-$windowId" -> "Current Window"
            else -> "Space $workspaceId"
        }

    fun collectAllActiveFluckTabs(windowId: String = "unknown"): List<ActiveTab> {
        val result = mutableListOf<ActiveTab>()
        val seenTabIds = mutableSetOf<String>()

        // The visible tree exists even before a Space has been assigned.
        // Use a window-local inventory identity without creating a saved workspace.
        run {
            val workspaceId = inventoryWorkspaceId(windowId)
            // Get the actual workspace name from preserved states or use a default
            val workspaceName =
                preservedWorkspaceStates[workspaceId]?.workspaceName
                    ?: when (workspaceId) {
                        "last-session" -> "Last Session"
                        else -> "Current Space"
                    }

            val panels = getAllPanels()
            val splitPositions = splitPositionsFor(panels)
            panels.forEach { panel ->
                panel.tabsComponent.tabsState.value.tabs.forEach { tab ->
                    if (!seenTabIds.contains(tab.id) && (tab is FluckTabInfo || tab.typeId.typeId == "fluck")) {
                        result.add(
                            ActiveTab(
                                tabInfo = tab,
                                workspaceId = workspaceId,
                                workspaceName = workspaceName,
                                panelId = panel.id,
                                windowId = windowId,
                                splitPosition = splitPositions[panel.id],
                            ),
                        )
                        seenTabIds.add(tab.id)
                    }
                }
            }
        }

        // Collect from preserved states (only if not already in current state)
        preservedWorkspaceStates.forEach { (workspaceId, state) ->
            if (workspaceId != _currentWorkspaceId) {
                collectFluckTabsFromNode(
                    state.rootNode,
                    WorkspaceTabContext(
                        workspaceId,
                        state.workspaceName,
                        windowId,
                        splitPositionsForNode(state.rootNode),
                    ),
                    result,
                    seenTabIds,
                )
            }
        }

        return result
    }

    /**
     * Cleanup preserved state for a deleted workspace
     */
    fun cleanupDeletedWorkspace(workspaceId: String) {
        preservedWorkspaceStates.remove(workspaceId)
    }

    /**
     * Cleanup preserved states for workspaces that no longer exist
     */
    fun cleanupDeletedWorkspaces(existingWorkspaceIds: Set<String>) {
        val idsToRemove =
            preservedWorkspaceStates.keys.filter { workspaceId ->
                // Keep special workspaces like "last-session" and only remove user workspaces
                !existingWorkspaceIds.contains(workspaceId) && workspaceId != "last-session"
            }

        idsToRemove.forEach { workspaceId ->
            preservedWorkspaceStates.remove(workspaceId)
        }
    }

    /**
     * Lists all open tabs in this window's current and preserved workspaces.
     *
     * "Active" means running, not selected or visible. Search, Top of Mind, background-tab
     * metadata lookup and pop-out return all need unselected tabs to remain discoverable.
     * This inventory is not a visibility signal for browser hibernation.
     *
     * Panel IDs are scoped to their workspace and can repeat across workspaces. [selectTabInPanel]
     * resolves against the current tree only; a preserved tab's panel ID must not be used there
     * without first restoring its workspace.
     */
    fun collectAllActiveTabs(
        workspaceManager: ai.rever.boss.components.workspaces.WorkspaceManager? = null,
        windowId: String = "unknown",
    ): List<ActiveTab> {
        val result = mutableListOf<ActiveTab>()
        val seenTabIds = mutableSetOf<String>()
        val seenConfigIds = mutableSetOf<String>()

        // Helper function to get proper workspace name
        fun getWorkspaceName(workspaceId: String): String =
            workspaceManager
                ?.workspaces
                ?.value
                ?.find { it.id == workspaceId }
                ?.name
                ?: preservedWorkspaceStates[workspaceId]?.workspaceName
                ?: defaultInventoryWorkspaceName(workspaceId, windowId)

        // Include visible tabs in a window that has not yet been assigned a Space.
        run {
            val workspaceId = inventoryWorkspaceId(windowId)
            val currentTabs = mutableListOf<ActiveTab>()

            val panels = getAllPanels()
            val splitPositions = splitPositionsFor(panels)
            val currentActivePanelId = _activePanelId.value
            panels.forEach { panel ->
                val isPanelActive = panel.id == currentActivePanelId
                val selectedTabId =
                    panel.tabsComponent.tabsState.value.activeTab
                        ?.id
                panel.tabsComponent.tabsState.value.tabs.forEach { tab ->
                    if (!seenTabIds.contains(tab.id)) {
                        currentTabs.add(
                            ActiveTab(
                                tabInfo = tab,
                                workspaceId = workspaceId,
                                workspaceName = getWorkspaceName(workspaceId),
                                panelId = panel.id,
                                windowId = windowId,
                                splitPosition = splitPositions[panel.id],
                                isSelected = tab.id == selectedTabId,
                                isPanelActive = isPanelActive,
                            ),
                        )
                        seenTabIds.add(tab.id)
                    }
                }
            }

            // Only add current workspace if it has tabs
            if (currentTabs.isNotEmpty()) {
                result.addAll(currentTabs)
                seenConfigIds.add(workspaceId)
            }
        }

        // Collect from preserved states (only if not already added)
        preservedWorkspaceStates.forEach { (workspaceId, state) ->
            if (!seenConfigIds.contains(workspaceId)) {
                collectAllTabsFromNode(
                    state.rootNode,
                    WorkspaceTabContext(
                        workspaceId,
                        getWorkspaceName(workspaceId),
                        windowId,
                        splitPositionsForNode(state.rootNode),
                    ),
                    result,
                    seenTabIds,
                )
                if (result.any { it.workspaceId == workspaceId }) {
                    seenConfigIds.add(workspaceId)
                }
            }
        }

        return result
    }

    private fun collectFluckTabsFromNode(
        node: SplitNode,
        context: WorkspaceTabContext,
        result: MutableList<ActiveTab>,
        seenTabIds: MutableSet<String>,
    ) {
        when (node) {
            is SplitNode.Panel -> {
                val selectedTabId =
                    node.tabsComponent.tabsState.value.activeTab
                        ?.id
                node.tabsComponent.tabsState.value.tabs.forEach { tab ->
                    if (!seenTabIds.contains(tab.id) && (tab is FluckTabInfo || tab.typeId.typeId == "fluck")) {
                        result.add(
                            ActiveTab(
                                tabInfo = tab,
                                workspaceId = context.workspaceId,
                                workspaceName = context.workspaceName,
                                panelId = node.id,
                                windowId = context.windowId,
                                splitPosition = context.splitPositions[node.id],
                                isSelected = tab.id == selectedTabId,
                                isPanelActive = false,
                            ),
                        )
                        seenTabIds.add(tab.id)
                    }
                }
            }

            is SplitNode.VerticalSplit -> {
                collectFluckTabsFromNode(node.left, context, result, seenTabIds)
                collectFluckTabsFromNode(node.right, context, result, seenTabIds)
            }

            is SplitNode.HorizontalSplit -> {
                collectFluckTabsFromNode(node.top, context, result, seenTabIds)
                collectFluckTabsFromNode(node.bottom, context, result, seenTabIds)
            }
        }
    }

    private fun collectAllTabsFromNode(
        node: SplitNode,
        context: WorkspaceTabContext,
        result: MutableList<ActiveTab>,
        seenTabIds: MutableSet<String>,
    ) {
        when (node) {
            is SplitNode.Panel -> {
                val selectedTabId =
                    node.tabsComponent.tabsState.value.activeTab
                        ?.id
                node.tabsComponent.tabsState.value.tabs.forEach { tab ->
                    if (!seenTabIds.contains(tab.id)) {
                        result.add(
                            ActiveTab(
                                tabInfo = tab,
                                workspaceId = context.workspaceId,
                                workspaceName = context.workspaceName,
                                panelId = node.id,
                                windowId = context.windowId,
                                splitPosition = context.splitPositions[node.id],
                                isSelected = tab.id == selectedTabId,
                                isPanelActive = false,
                            ),
                        )
                        seenTabIds.add(tab.id)
                    }
                }
            }

            is SplitNode.VerticalSplit -> {
                collectAllTabsFromNode(node.left, context, result, seenTabIds)
                collectAllTabsFromNode(node.right, context, result, seenTabIds)
            }

            is SplitNode.HorizontalSplit -> {
                collectAllTabsFromNode(node.top, context, result, seenTabIds)
                collectAllTabsFromNode(node.bottom, context, result, seenTabIds)
            }
        }
    }
}

@Composable
fun rememberSplitViewState(
    tabRegistry: TabRegistry,
    windowId: String,
    initialTabsComponent: BossTabsComponent? = null,
): SplitViewState = remember { SplitViewState(tabRegistry, windowId, initialTabsComponent) }

/**
 * The window's main area: the split tree, and - in LEFT tab bar position - the one vertical tab
 * bar that lists every pane's tabs.
 *
 * The bar is drawn HERE rather than inside each panel, and that is the whole of the single-bar
 * change. A panel still owns its own tabs; what it no longer owns is a bar to draw them in, so
 * splitting adds a group to one bar instead of a second bar beside the first.
 *
 * TOP position is untouched: each panel keeps drawing its own strip, because a horizontal strip
 * has no room to render groups and TOP is the default.
 */
@Composable
@Suppress("LongMethod") // Keep the cohesive dialog/window composition in one scope.
fun SplitViewPanel(
    splitViewState: SplitViewState,
    modifier: Modifier = Modifier,
    tabDragComponent: TabDraggableComponent? = null,
    onTabDropResult: (TabDropResult) -> Unit = {},
    /** Window chrome for the foot of the vertical bar. Ignored in TOP position, which has none. */
    verticalBarFooter: @Composable () -> Unit = {},
    /**
     * Window chrome for BELOW the split map, at the very foot of the FULL vertical bar - Settings,
     * Search, Sign Out and the tools launcher when nothing else is left to hold them.
     *
     * Ignored in TOP position, which has no vertical bar: there the same actions go to the top bar
     * if it is up, an open plugin panel's foot if one is open, and a floating cluster otherwise.
     * See `focusQuickActionsPlacement`.
     */
    verticalBarBelowMap: @Composable () -> Unit = {},
    /**
     * The same chrome for when the bar is down to its RAIL, at the very foot of that.
     *
     * A separate slot because the rail and the hover drawer are on screen together, so one slot
     * handed to both drew the actions twice - see `WindowVerticalTabBar.belowTabs`.
     */
    verticalBarRailActions: @Composable () -> Unit = {},
    /**
     * Clearance above the vertical bar.
     *
     * macOS draws its traffic lights over the top-left of the content when the window sets
     * `fullWindowContent`, and with no title row and no left icon strip this bar is what is
     * under them. Only this column is inset - the rest of the window starts at the top, which
     * is the whole point of not reserving a full-width row. See `macTrafficLightInset`.
     */
    verticalBarTopInset: Dp = 0.dp,
    /**
     * Reports whether the hover-revealed bar is on screen.
     *
     * The window needs it because it decides where the host's actions go: a collapsed bar puts
     * them at the foot of its rail, and a revealed drawer IS a full bar, so while it is up they
     * move from the rail's bottom into the bar's foot. Only this composable knows: the reveal
     * state machine lives here. See `verticalBarHost`.
     */
    onDrawerVisibleChange: (Boolean) -> Unit = {},
    onSidebarRevealProgressChange: (Float) -> Unit = {},
    /**
     * Reports whether the bar in the layout is the slim rail.
     *
     * Not the same question as the `tabBarCollapsed` preference, which is what the window used to
     * ask: a bar also rails itself when there is no room for a full one, and only this composable
     * has measured the width. The window needs the MEASURED answer because it picks which of the
     * bar's two layouts hosts the host's actions - a row under the split map, or a column at the
     * bottom of the rail - and the preference alone cannot tell a self-railed narrow window from
     * an expanded one. While it believed the preference, a narrow window sent them to a foot that
     * was not being drawn and they rendered nowhere at all.
     */
    onBarRailedChange: (Boolean) -> Unit = {},
    /** A header toggle replaces the collapsed rail when supplied. Scoped to this window. */
    sidebarToggleRequests: Flow<Unit>? = null,
    onSidebarLeadingChange: (Float) -> Unit = {},
    sidebarExtendsIntoTitleBar: Boolean = true,
) {
    val density = LocalDensity.current

    // The main area's own width, measured rather than taken from a BoxWithConstraints - see
    // BossMainPanel for what a SubcomposeLayout around this tree costs. It is the WINDOW's width
    // now, not a panel's, which is the point: whether there is room for a full bar is a question
    // about the window, and judging it per panel is what collapsed both bars the moment anyone
    // split the window.
    var contentWidthPx by remember { mutableIntStateOf(0) }

    // Which edge, how wide, rail or not. See TabBarLayout.
    val bar = rememberTabBarLayout(contentWidthPx)

    // The rail/drawer state machine and its timing. See TabBarRevealState.
    val reveal =
        rememberTabBarRevealState(
            railShown = bar.railShown,
            narrow = bar.narrow,
            hoverExpand = bar.hoverExpand,
        )
    // This area's rectangle in dp relative to the window's content pane, for the drawer's
    // heavyweight overlay window. Null until measured, and the drawer draws nothing while it is.
    var contentRegion by remember { mutableStateOf<IntRect?>(null) }

    TrackTabBarRevealPointer(
        state = reveal,
        enabled = edgeRevealTracking(bar.railShown, bar.hoverExpand, LocalWindowFullscreen.current),
        region = contentRegion,
        sidebarWidth = if (sidebarToggleRequests != null) sidebarFrameWidth(bar.width) else bar.width + tabBarRailWidth,
    )

    // In an effect, not during composition: the window turns this into a placement decision that
    // feeds back into what this composable is given, and writing it inline would be a state write
    // during composition of the thing that reads it.
    HandleSidebarToggleRequests(sidebarToggleRequests, bar, reveal)
    val sidebarMotion = rememberSidebarRevealMotion(reveal, bar.railShown, sidebarToggleRequests != null)
    val revealProgress = sidebarMotion.progress
    val drawerVisible = sidebarMotion.visible
    androidx.compose.runtime.SideEffect {
        onDrawerVisibleChange(bar.vertical && bar.railShown && drawerVisible)
        onSidebarRevealProgressChange(revealProgress)
    }

    // Same reasoning, same shape: reported in an effect because the window turns it into a
    // placement decision that feeds back into what this composable is handed.
    LaunchedEffect(bar.vertical, bar.railShown) { onBarRailedChange(bar.vertical && bar.railShown) }

    Box(
        modifier =
            modifier
                .fillMaxSize()
                .onSizeChanged { size -> contentWidthPx = size.width }
                .onGloballyPositioned { coordinates ->
                    contentRegion = sidebarRegion(coordinates, density.density, onSidebarLeadingChange)
                }
                // Dropping a file on the main panel opens it, routed by extension exactly as a
                // click in the sidebar would be. Attached here rather than per-panel so the
                // whole main area is a target, and it accepts the plain OS file flavour, so a
                // drag out of Finder works the same as one out of a BOSS sidebar.
                .bossFileDropTarget { paths ->
                    paths.forEach { splitViewState.openFileInActivePanel(it, it.extractFileName()) }
                },
    ) {
        val splitTree = rememberSplitTree(splitViewState, tabDragComponent, onTabDropResult, bar.vertical)

        if (bar.vertical) {
            WindowBarRow(
                splitViewState = splitViewState,
                bar = if (sidebarToggleRequests != null && drawerVisible) bar.copy(railShown = false) else bar,
                reveal = reveal,
                tabDragComponent = tabDragComponent,
                onTabDropResult = onTabDropResult,
                footer = verticalBarFooter,
                belowMap = verticalBarBelowMap,
                belowTabs = verticalBarRailActions,
                topInset = verticalBarTopInset,
                hideCollapsedRail = sidebarToggleRequests != null,
                overlaySidebar = sidebarMotion.overlay,
                revealProgress = revealProgress,
                extendsIntoTitleBar = sidebarExtendsIntoTitleBar,
                splitTree = splitTree,
            )
        } else {
            splitTree(Modifier.fillMaxSize())
        }

        if (bar.vertical && bar.railShown) {
            RevealedBar(
                splitViewState = splitViewState,
                bar = bar,
                reveal = reveal,
                contentRegion = contentRegion,
                railWidth = if (sidebarToggleRequests != null) 0.dp else tabBarRailWidth,
                revealing = drawerVisible,
                topInset = verticalBarTopInset,
                footer = verticalBarFooter,
                belowMap = verticalBarBelowMap,
            )
        }
    }
}

/**
 * The window's panes: all of them in their split, or one of them filling the area.
 *
 * A zoomed pane is rendered DIRECTLY rather than through the split tree. The tree is left exactly
 * as it was, so exiting restores the arrangement with nothing having to remember it.
 */
@Composable
private fun SplitOrZoomedPane(
    splitViewState: SplitViewState,
    tabDragComponent: TabDraggableComponent?,
    onTabDropResult: (TabDropResult) -> Unit,
    showPanelTabBar: Boolean,
) {
    val zoomed = splitViewState.zoomedPanelId?.let { splitViewState.getPanel(it) }
    if (zoomed == null) {
        RenderSplitNode(
            node = splitViewState.rootNode,
            splitViewState = splitViewState,
            tabDragComponent = tabDragComponent,
            onTabDropResult = onTabDropResult,
            showPanelTabBar = showPanelTabBar,
        )
        return
    }

    key(zoomed.id) {
        zoomed.tabsComponent.BossMainPanel(
            splitViewState = splitViewState,
            currentPanelId = zoomed.id,
            tabDragComponent = tabDragComponent,
            onTabDropResult = onTabDropResult,
            showTabBar = showPanelTabBar,
        )
    }
}

/**
 * The window bar beside the split tree.
 *
 * The bar's own hoverable wrapper lives here rather than inside the bar, because what it enables
 * is the rail's hover reveal - a decision the reveal state owns and the bar does not.
 */
@Composable
@Suppress("LongMethod") // Keep the bar, resize overlay, and split tree in one layout scope.
private fun WindowBarRow(
    splitViewState: SplitViewState,
    bar: TabBarLayout,
    reveal: TabBarRevealState,
    tabDragComponent: TabDraggableComponent?,
    onTabDropResult: (TabDropResult) -> Unit,
    footer: @Composable () -> Unit,
    belowMap: @Composable () -> Unit,
    /** The rail's own copy of that chrome. See `WindowVerticalTabBar.belowTabs`. */
    belowTabs: @Composable () -> Unit,
    /** Clearance above the bar, for the macOS traffic lights. See [SplitViewPanel]. */
    topInset: Dp,
    hideCollapsedRail: Boolean,
    overlaySidebar: Boolean,
    revealProgress: Float,
    extendsIntoTitleBar: Boolean,
    splitTree: @Composable (Modifier) -> Unit,
) {
    val listState = rememberLazyListState()
    // A collapse removes the resize handle before its settings write may finish.
    val barWidthScope = rememberCoroutineScope()
    val expansion = rememberTabGroupExpansion()
    val groups =
        rememberWindowTabGroups(
            splitViewState = splitViewState,
            listState = listState,
            expansion = expansion,
            tabDragComponent = tabDragComponent.takeUnless { overlaySidebar },
            onTabDropResult = onTabDropResult,
            onTabActivated = if (overlaySidebar) ({ reveal.dismiss(pointerInSidebar = true) }) else null,
            onTransientInteraction = reveal::setBusy,
        )

    // The width being dragged, or null when nobody is dragging. Local for the length of the
    // gesture and written to settings once, on release - see VerticalTabBarResizeHandle for why
    // persisting each frame is the wrong shape.
    var draggedWidth by remember { mutableStateOf<Float?>(null) }
    val barWidth = draggedWidth?.dp ?: bar.width

    Row(modifier = Modifier.fillMaxSize()) {
        // The bar and its resize band share one Box: the band is an OVERLAY on the bar's trailing
        // edge rather than a strip beside it, so it costs no layout width. A strip cost 6dp where
        // the divider had cost 1, which read as a margin down the bar's right edge.
        if (!hideCollapsedRail || !bar.railShown) {
            Box(
                modifier =
                    integratedSidebarLayout(
                        bar,
                        reveal,
                        topInset,
                        hideCollapsedRail,
                        extendsIntoTitleBar,
                        overlaySidebar,
                        revealProgress,
                    ),
            ) {
                SidebarContentHost(overlaySidebar, barWidth, reveal, extendsIntoTitleBar, revealProgress) {
                    WindowVerticalTabBar(
                        groups = groups,
                        listState = listState,
                        expansion = expansion,
                        width = barWidth,
                        collapsed = bar.railShown,
                        surfacePainted = hideCollapsedRail && !bar.railShown,
                        onToggleCollapse = integratedSidebarToggle(bar, reveal).takeUnless { hideCollapsedRail },
                        tabDragComponent = tabDragComponent.takeUnless { overlaySidebar },
                        registerBounds = !overlaySidebar,
                        footer = footer,
                        belowMap = belowMap,
                        belowTabs = belowTabs,
                        zoomed = splitViewState.zoomedPanelId != null,
                        onExitZoom = splitViewState::exitZoom,
                    )
                }
                SidebarResizeHandle(
                    enabled = !bar.railShown && !overlaySidebar,
                    currentWidth = barWidth,
                    reveal = reveal,
                    onPreview = { draggedWidth = it },
                    onSave = { settings ->
                        barWidthScope.launch { WindowAppearanceSettingsManager.updateSettings(settings) }
                    },
                )
            }
            if (!hideCollapsedRail) VDivider()
        }
        splitTree(
            Modifier
                .weight(1f)
                .fillMaxHeight()
                .then(mainPanelSidebarClip(overlaySidebar, sidebarFrameWidth(barWidth, revealProgress))),
        )
    }
}

@Composable
private fun BoxScope.SidebarResizeHandle(
    enabled: Boolean,
    currentWidth: Dp,
    reveal: TabBarRevealState,
    onPreview: (Float?) -> Unit,
    onSave: (WindowAppearanceSettings) -> Unit,
) {
    VerticalTabBarResizeHandle(
        enabled = enabled,
        currentWidth = currentWidth.value,
        onPreview = { onPreview(it) },
        onCancel = { onPreview(null) },
        onCommit = { width ->
            val resized = sidebarResizeResult(WindowAppearanceSettingsManager.currentSettings.value, width)
            if (resized.tabBarCollapsed) reveal.dismiss(pointerInSidebar = true)
            onPreview(null)
            onSave(resized)
        },
    )
}

/**
 * The split tree as a slot, so the two layouts below can each place it where they want it.
 *
 * A `remember`, not a fresh lambda each pass: the vertical layout hands it to `WindowBarRow`,
 * which is not skippable, and a new lambda identity every recomposition would recompose the whole
 * bar alongside the tree it wraps.
 */
@Composable
private fun rememberSplitTree(
    splitViewState: SplitViewState,
    tabDragComponent: TabDraggableComponent?,
    onTabDropResult: (TabDropResult) -> Unit,
    barIsVertical: Boolean,
): @Composable (Modifier) -> Unit =
    remember(splitViewState, tabDragComponent, onTabDropResult, barIsVertical) {
        { treeModifier ->
            Box(modifier = treeModifier) {
                SplitOrZoomedPane(
                    splitViewState = splitViewState,
                    tabDragComponent = tabDragComponent,
                    onTabDropResult = onTabDropResult,
                    // A panel draws its own bar only when this one is not drawing it for them.
                    showPanelTabBar = !barIsVertical,
                )
            }
        }
    }

/**
 * The hover-revealed bar, with everything the pinned one carries.
 *
 * Split out of [SplitViewPanel], which is at detekt's length ceiling. Both slots are passed
 * because while this is open it is the only bar on screen - the in-flow one is down to its rail -
 * so anything missing here is missing outright, not merely missing from a preview.
 */
@Composable
@Suppress("LongParameterList")
private fun BoxScope.RevealedBar(
    splitViewState: SplitViewState,
    bar: TabBarLayout,
    reveal: TabBarRevealState,
    contentRegion: IntRect?,
    railWidth: Dp,
    revealing: Boolean,
    topInset: Dp,
    footer: @Composable () -> Unit,
    belowMap: @Composable () -> Unit,
) {
    HiddenSidebarHoverEdge(
        reveal,
        enabled = railWidth == 0.dp && bar.hoverExpand,
        revealing = revealing,
    )
    if (railWidth == 0.dp) return // Header sidebar is part of the main window, including hover reveals.
    WindowRevealedTabBarDrawer(
        splitViewState = splitViewState,
        bar = bar,
        reveal = reveal,
        // Started BELOW the traffic-light clearance rather than padded inside it. The drawer is
        // its own always-on-top window, so the lights are behind it whatever it pads - the only
        // way to leave them visible is to not cover them. The region is already in dp.
        contentRegion = contentRegion.below(topInset),
        railWidth = railWidth,
        footer = footer,
        belowMap = belowMap,
        onPin = rememberPinDrawerAction(reveal, bar),
    )
}

/**
 * The region with its top moved down by [inset].
 *
 * Used to start the hover drawer BELOW the macOS traffic lights. The drawer is its own
 * always-on-top window, so the lights are behind it whatever it pads - the only way to leave them
 * visible is to not cover them. The region is already in dp, which is what [inset] is.
 */
private fun IntRect?.below(inset: Dp): IntRect? {
    val region = this ?: return null
    val dp = inset.value.roundToInt()
    return if (dp <= 0) region else region.copy(top = region.top + dp)
}

@Composable
private fun RenderSplitNode(
    node: SplitNode,
    splitViewState: SplitViewState,
    tabDragComponent: TabDraggableComponent? = null,
    onTabDropResult: (TabDropResult) -> Unit = {},
    showPanelTabBar: Boolean = true,
) {
    when (node) {
        is SplitNode.Panel -> {
            // key() preserves panel composition identity when split tree restructures
            key(node.id) {
                // Cleanup panel bounds when panel is removed from composition
                // This prevents memory leaks in tabDragComponent's bound maps
                DisposableEffect(node.id, tabDragComponent) {
                    onDispose {
                        splitViewState.clearPanelBounds(node.id)
                        splitViewState.releaseFocusRequester(node.id)
                        tabDragComponent?.unregisterPanel(node.id)
                    }
                }

                // Monitor this specific panel's tab count
                val tabsState = node.tabsComponent.tabsState.subscribeAsState()
                LaunchedEffect(node.id, tabsState.value.tabs.size) {
                    if (tabsState.value.tabs.isEmpty()) {
                        // Small delay to ensure state is fully updated
                        delay(50)
                        splitViewState.checkAndCloseEmptyPanels()
                    }
                }

                // Whether a drag is in flight at all, and whose tab it is. Both change twice in
                // a whole drag, unlike the drop TARGET - which now carries an insertion index and
                // so changes every time the pointer crosses a row. That is read inside
                // PanelDropZoneOverlay, behind derivedStateOf, rather than here: reading it in
                // this body would recompose one pane's entire subtree, its tab content included,
                // at pointer rate.
                val isDragging = tabDragComponent?.isDragging == true
                val draggingTab = tabDragComponent?.draggingTab

                // Capture panel position for spatial navigation and drop zones
                Box(
                    modifier =
                        Modifier
                            .fillMaxSize()
                            .onGloballyPositioned { coordinates ->
                                val bounds = coordinates.boundsInRoot()
                                splitViewState.updatePanelBounds(
                                    panelId = node.id,
                                    bounds =
                                        PanelBounds(
                                            x = bounds.left,
                                            y = bounds.top,
                                            width = bounds.width,
                                            height = bounds.height,
                                        ),
                                )
                                // Register panel drop zones for drag system
                                if (tabDragComponent != null) {
                                    val windowBounds = coordinates.boundsInWindow()
                                    tabDragComponent.registerPanelDropZones(node.id, windowBounds)
                                }
                            },
                ) {
                    node.tabsComponent.BossMainPanel(
                        splitViewState = splitViewState,
                        currentPanelId = node.id,
                        tabDragComponent = tabDragComponent,
                        onTabDropResult = onTabDropResult,
                        showTabBar = showPanelTabBar,
                    )

                    // The source panel can also split at its edges; preview every valid target.
                    if (isDragging && draggingTab != null) {
                        PanelDropZoneOverlay(
                            panelId = node.id,
                            tabDragComponent = tabDragComponent,
                            // The zones themselves start after a vertical tab bar that covers
                            // this panel's leading edge (see PanelDropZones.fromBounds), so the
                            // highlight has to as well - a left-split band painted over the bar
                            // would advertise a drop that means something else entirely.
                            //
                            // Measured off the ZONES rather than off a bar, which is the only
                            // reading that cannot disagree with them: a window-level bar is
                            // registered against every panel and covers none of them, so a
                            // width taken from it would inset every highlight by a bar that is
                            // nowhere near the panel.
                            leadingInset =
                                tabDragComponent.panelDropZones[node.id]
                                    ?.let { zones ->
                                        with(LocalDensity.current) {
                                            (zones.leftZone.left - zones.panelBounds.left).toDp()
                                        }
                                    }?.coerceAtLeast(0.dp)
                                    ?: 0.dp,
                        )
                    }
                }
            }
        }

        is SplitNode.VerticalSplit -> {
            BossResizablePanel(
                modifier = Modifier.fillMaxSize(),
                panel = Panel.right,
                isPanelVisible = true,
                isMainVisible = true,
                isRelative = true,
                defaultWeight = 1f,
                mainContent = {
                    RenderSplitNode(
                        node = node.left,
                        splitViewState = splitViewState,
                        tabDragComponent = tabDragComponent,
                        onTabDropResult = onTabDropResult,
                        showPanelTabBar = showPanelTabBar,
                    )
                },
                sideContent = {
                    RenderSplitNode(
                        node = node.right,
                        splitViewState = splitViewState,
                        tabDragComponent = tabDragComponent,
                        onTabDropResult = onTabDropResult,
                        showPanelTabBar = showPanelTabBar,
                    )
                },
            )
        }

        is SplitNode.HorizontalSplit -> {
            BossResizablePanel(
                modifier = Modifier.fillMaxSize(),
                panel = Panel.bottom,
                isPanelVisible = true,
                isMainVisible = true,
                isRelative = true,
                defaultWeight = 1f,
                mainContent = {
                    RenderSplitNode(
                        node = node.top,
                        splitViewState = splitViewState,
                        tabDragComponent = tabDragComponent,
                        onTabDropResult = onTabDropResult,
                        showPanelTabBar = showPanelTabBar,
                    )
                },
                sideContent = {
                    RenderSplitNode(
                        node = node.bottom,
                        splitViewState = splitViewState,
                        tabDragComponent = tabDragComponent,
                        onTabDropResult = onTabDropResult,
                        showPanelTabBar = showPanelTabBar,
                    )
                },
            )
        }
    }
}

/** Header clicks reveal a floating sidebar without expanding the in-flow column. */
@Composable
private fun HandleSidebarToggleRequests(
    sidebarToggleRequests: Flow<Unit>?,
    bar: TabBarLayout,
    reveal: TabBarRevealState,
) {
    val toggleSidebar by rememberUpdatedState(rememberToggleCollapseAction(bar, reveal))
    val currentBar by rememberUpdatedState(bar)
    LaunchedEffect(sidebarToggleRequests) {
        sidebarToggleRequests?.collect {
            if (currentBar.vertical) {
                if (reveal.drawerVisible) {
                    reveal.dismiss(pointerInSidebar = false)
                } else if (currentBar.railShown) {
                    reveal.openDrawer()
                } else {
                    toggleSidebar()
                }
            }
        }
    }
}
