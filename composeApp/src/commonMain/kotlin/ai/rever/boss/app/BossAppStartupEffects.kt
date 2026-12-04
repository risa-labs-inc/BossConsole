package ai.rever.boss.app

import ai.rever.boss.components.plugin.DefaultPlugin
import ai.rever.boss.components.plugin.PluginUpdateRegistry
import ai.rever.boss.components.plugin.currentPluginHealth
import ai.rever.boss.components.plugin.tab_types.fluck.FluckTabInfo
import ai.rever.boss.components.plugin.tab_types.registerPanelHostTab
import ai.rever.boss.components.registery.PanelComponentStoreRegistry
import ai.rever.boss.components.window_panel.RegisterSplitViewState
import ai.rever.boss.components.window_panel.SplitNode
import ai.rever.boss.components.window_panel.SplitViewState
import ai.rever.boss.components.window_panel.SplitViewStateRegistry
import ai.rever.boss.components.wizard.plugin.PluginWizardIntegration
import ai.rever.boss.components.workspaces.LAST_SESSION_ID
import ai.rever.boss.components.workspaces.LAST_SESSION_NAME
import ai.rever.boss.components.workspaces.LastSessionSet
import ai.rever.boss.components.workspaces.LayoutWorkspace
import ai.rever.boss.components.workspaces.ProjectSelectionWorkspace
import ai.rever.boss.components.workspaces.WorkspaceSettingsManager
import ai.rever.boss.components.workspaces.applyWorkspace
import ai.rever.boss.components.workspaces.extractCurrentWorkspace
import ai.rever.boss.components.workspaces.extractRunningWorkspaces
import ai.rever.boss.components.workspaces.isRestorable
import ai.rever.boss.components.workspaces.isUnsaved
import ai.rever.boss.components.workspaces.layoutWatcherWrite
import ai.rever.boss.components.workspaces.requiresProject
import ai.rever.boss.components.workspaces.resolveOnProjectSelection
import ai.rever.boss.components.workspaces.sessionSetOf
import ai.rever.boss.components.workspaces.tabListChanges
import ai.rever.boss.components.workspaces.workspaceManager
import ai.rever.boss.consumePendingInitialProject
import ai.rever.boss.consumePendingInitialTab
import ai.rever.boss.health.WorkspaceHealthSources
import ai.rever.boss.performance.PerformanceState
import ai.rever.boss.plugin.api.Panel.Companion.bottom
import ai.rever.boss.plugin.api.Panel.Companion.left
import ai.rever.boss.plugin.api.Panel.Companion.right
import ai.rever.boss.plugin.api.Panel.Companion.top
import ai.rever.boss.plugin.tab.codeeditor.EditorTabInfo
import ai.rever.boss.plugin.tab.terminal.TerminalTabInfo
import ai.rever.boss.project.DefaultWorkingDirectory
import ai.rever.boss.services.TerminalHandlerService
import ai.rever.boss.services.auth.CoreAuthService
import ai.rever.boss.services.auth.UserDataStorage
import ai.rever.boss.services.bookmarks.BookmarkAPIAccess
import ai.rever.boss.services.terminal.TerminalAPIAccess
import ai.rever.boss.startup.StartupSettingsManager
import ai.rever.boss.updater.UpdateCoordinator
import ai.rever.boss.utils.CLIInstaller
import ai.rever.boss.utils.CLIVersionManager
import ai.rever.boss.utils.WindowFocusManager
import ai.rever.boss.utils.logging.ComponentLogger
import ai.rever.boss.utils.logging.LogCategory
import ai.rever.boss.window.WindowGitStateRegistry
import ai.rever.boss.window.WindowProjectStateRegistry
import ai.rever.boss.window.WindowRunnerStateRegistry
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.snapshotFlow
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.time.Clock

/**
 * Startup and lifecycle effects for one BossApp window: registry registration,
 * pending tab/project consumption, [DefaultPlugin] lifecycle, workspace
 * restoration + handler readiness, the plugin install wizard, updater and CLI
 * bootstraps, performance providers, and workspace auto-save.
 */
@Composable
internal fun BossAppStartupEffects(state: BossAppState) {
    val windowId = state.windowId
    val isFirstWindow = state.isFirstWindow
    val logger = state.logger
    val splitViewState = state.splitViewState
    val windowProjectState = state.windowProjectState

    // Log once when BossApp first composes
    LaunchedEffect(Unit) {
        logger.info(
            LogCategory.SYSTEM,
            "BossApp initialized",
            mapOf(
                "windowId" to windowId,
                "isFirstWindow" to isFirstWindow.toString(),
            ),
        )
    }

    // Register the host-internal "panel host" tab type so a sidebar plugin can be
    // opened as a main tab (header "Open as Tab" / drag-out). Idempotent. Also let the
    // header drag-out resolve the same per-panel split zones the tab drag uses.
    LaunchedEffect(state.tabRegistry) {
        state.tabRegistry.registerPanelHostTab(state.panelComponentStore, state.draggablePanelComponent)
        state.draggablePanelComponent.panelDropZonesProvider = { state.tabDragComponent.panelDropZones }
    }

    // Cancel the split state's deferred-open scope when the state itself goes.
    //
    // Keyed on `splitViewState` ALONE, deliberately. Neighbouring effects are keyed on
    // more than the split state (the plugin effect below is keyed on seven values), and
    // riding along on one of those would cancel the scope of a state that is still live,
    // after which every deferred open in that window silently did nothing for the rest of
    // the session, with no error anywhere.
    DisposableEffect(splitViewState) {
        onDispose { splitViewState.dispose() }
    }

    // Register this window's state in the global registry for multi-window features.
    // RegisterSplitViewState pairs the register with its unregister on the same keys, so
    // the entry's lifetime is exactly this window's composition lifetime - an onDispose in
    // a distant multi-keyed effect could strand a live window or leak a dead one. Declared
    // after the state-dispose effect so teardown still unregisters before the state dies:
    // Compose forgets sibling effects in reverse order.
    RegisterSplitViewState(windowId, splitViewState)

    // Register this window's panel component store so the plugin reload path can
    // reset open sidebar panel slots across all windows (see PanelComponentStoreRegistry).
    // DisposableEffect (not LaunchedEffect like the registries below): a store
    // leaked past its window would keep pinning unloaded plugin classloaders —
    // the very leak #856 is about — so unregistration is tied to composition
    // teardown as well as the explicit window-close cleanup.
    DisposableEffect(state.panelComponentStore, windowId) {
        PanelComponentStoreRegistry.register(windowId, state.panelComponentStore)
        onDispose {
            PanelComponentStoreRegistry.unregister(windowId)
            state.panelComponentStore.dispose()
        }
    }

    // App-level window lifecycle, in one place and keyed only on windowId.
    //
    // Registers how to extract this window's layout so whoever ends up writing
    // "Last Session" (the last window disposing, or the shutdown hook for the
    // exits that never dispose - macOS Cmd+Q, quitForUpdate, SIGTERM) can read it,
    // and hands the layout write to LastSessionCoordinator, which allows exactly
    // one writer per session (#19).
    //
    // Deliberately NOT hung off the seven-key DefaultPlugin effect: a key change
    // there would re-run onDispose and, in a single-window app, perform a
    // mid-session app-level write.
    DisposableEffect(windowId) {
        // The extractor only needs the directory's name to compare against, never for it to
        // exist, so this is nominalPath(). Resolved here rather than inside the callback
        // because the callback can run on the shutdown-hook thread.
        val defaultWorkingDirectory = DefaultWorkingDirectory.nominalPath()
        LastSessionCoordinator.instance.register(
            windowId = windowId,
            isFirstWindow = isFirstWindow,
            canSave = { state.canCheckpointSession },
            // Every Space this window is running, and which one is showing - so a restart brings
            // the whole window back rather than the one Space that happened to be on screen.
            // Even one Space needs a set to preserve its id; see `sessionSetOf`.
            extractSet = {
                liveSessionSet(splitViewState, windowProjectState.selectedProject.value.path, defaultWorkingDirectory)
            },
        ) {
            // Invoked at teardown, possibly from the shutdown-hook thread, so read
            // live state here rather than closing over a recomposition snapshot.
            extractCurrentWorkspace(
                splitViewState,
                windowProjectState.selectedProject.value.path,
                defaultWorkingDirectory = defaultWorkingDirectory,
            )
        }
        onDispose {
            LastSessionCoordinator.instance.onWindowDisposed(windowId)
        }
    }

    // Cancel any active drag when window loses focus (prevents stuck ghost)
    LaunchedEffect(state.tabDragComponent, windowId) {
        WindowFocusManager.activeWindowFlow.collect { focusedWindowId ->
            // If this window lost focus and there's an active drag, cancel it
            if (focusedWindowId != windowId && state.tabDragComponent.isDragging) {
                state.tabDragComponent.cancelDrag()
            }
        }
    }

    // Consume any pending initial tab for this window (from "Open in New Window" context menu)
    LaunchedEffect(windowId, splitViewState) {
        val pendingTab = consumePendingInitialTab(windowId)
        if (pendingTab != null) {
            // Add the tab to the active panel (first panel by default)
            val activePanel = splitViewState.getAllPanels().firstOrNull()
            if (activePanel != null) {
                val index = activePanel.tabsComponent.addTab(pendingTab)
                if (index >= 0) {
                    activePanel.tabsComponent.selectTab(index)
                }
            }
        }
    }

    // Consume any pending initial project for this window (from "Open in New Window" context menu)
    LaunchedEffect(windowId, windowProjectState) {
        val pendingProject = consumePendingInitialProject(windowId)
        if (pendingProject != null) {
            // Opening a project in a NEW window is itself the answer to "where": the window's
            // own fresh Space. So the project-selection effect must not ask for a layout on top.
            state.answeredProjectPath = pendingProject.path
            windowProjectState.selectProject(pendingProject)
        }
    }

    // "Open this project" from anywhere outside BossAppDialogs - the top bar, Home, the Open
    // Project list - lands on this window's one "where should it open?" dialog.
    LaunchedEffect(windowId) {
        ProjectOpenRequests.requestsFor(windowId).collect { project ->
            requestProjectOpen(state, state.windowProjectState, project)
        }
    }

    // Collect window-specific project state reactively (used by multiple effects below)
    val selectedProject by windowProjectState.selectedProject.collectAsState()

    // Register resource count providers for performance monitoring
    // Use DisposableEffect to clean up on disposal and prevent memory leaks
    DisposableEffect(splitViewState, state.draggablePanelComponent) {
        // Cache for getAllPanels() to avoid repeated tree traversals
        // The count providers are called within milliseconds of each other every 5 seconds
        // Using synchronized block for thread-safe access from provider lambdas
        val cacheLock = Any()
        var cachedPanels: List<SplitNode.Panel>? = null
        var cacheTimestamp = 0L
        val cacheTtlMs = 500L // Cache valid for 500ms (well within 5s collection interval)

        fun getCachedPanels(): List<SplitNode.Panel> {
            synchronized(cacheLock) {
                val now = System.currentTimeMillis()
                val cached = cachedPanels
                if (cached == null || now - cacheTimestamp > cacheTtlMs) {
                    val newPanels = splitViewState.getAllPanels()
                    cachedPanels = newPanels
                    cacheTimestamp = now
                    return newPanels
                }
                return cached
            }
        }

        PerformanceState.registerResourceProviders(
            browserTabs = {
                getCachedPanels().sumOf { panel ->
                    panel.tabsComponent.tabsState.value.tabs
                        .count { it is FluckTabInfo }
                }
            },
            terminals = {
                getCachedPanels().sumOf { panel ->
                    panel.tabsComponent.tabsState.value.tabs
                        .count { it is TerminalTabInfo }
                }
            },
            editorTabs = {
                getCachedPanels().sumOf { panel ->
                    panel.tabsComponent.tabsState.value.tabs
                        .count { it is EditorTabInfo }
                }
            },
            panels = {
                // Count visible panels from the draggable panel component
                listOf(
                    bottom,
                    left.top,
                    left.bottom,
                    right.top,
                    right.bottom,
                ).count { panel -> state.draggablePanelComponent.isVisible(panel) }
            },
            windows = {
                SplitViewStateRegistry.states.value.size
            },
        )

        onDispose {
            PerformanceState.clearResourceProviders()
        }
    }

    // Request focus when auth session resolves (event-driven, no delays)
    val isSessionResolved by CoreAuthService.isSessionResolved.collectAsState()

    LaunchedEffect(isSessionResolved) {
        if (isSessionResolved) {
            state.focusRequester.requestFocus()
        }
    }

    // Set up workspace deletion callback to cleanup tabs
    LaunchedEffect(workspaceManager, splitViewState) {
        workspaceManager.setOnWorkspaceDeleted { deletedWorkspaceId ->
            // Clean up preserved states for the deleted workspace
            splitViewState.cleanupDeletedWorkspace(deletedWorkspaceId)
        }
    }

    // Decide what a newly selected project does to this window's layout: apply the
    // configured workspace, ask which one, or leave it alone.
    LaunchedEffect(selectedProject.path) {
        val path = selectedProject.path
        if (path.isEmpty()) return@LaunchedEffect

        // A project the restore selected is not a project the user just picked: Last Session
        // carries its own layout, and both branches below would discard it - the apply by
        // clearing panels, the prompt by covering it with a question nobody asked. Nor is one a
        // person placed through "where should this open?", which already decided the layout.
        // Both marks are consumed together, so re-opening the same project later still counts as
        // a choice. See gateProjectSelection.
        val gate = gateProjectSelection(path, state.restoredProjectPath, state.answeredProjectPath)
        state.restoredProjectPath = gate.restoredProjectPath
        state.answeredProjectPath = gate.answeredProjectPath
        if (!gate.handle) return@LaunchedEffect

        when (val choice = WorkspaceSettingsManager.currentSettings.value.resolveOnProjectSelection()) {
            // Named rather than folded into an else, so adding a fourth mode has to
            // decide what it does here instead of silently doing nothing.
            is ProjectSelectionWorkspace.None -> {
            }

            is ProjectSelectionWorkspace.Ask -> {
                // The prompt names the project so it reads as a consequence of what was
                // just done, rather than an unexplained dialog at startup.
                state.pendingWorkspacePrompt = SpacePrompt(selectedProject, placeOnPick = false)
            }

            is ProjectSelectionWorkspace.Apply -> {
                // A workspace that needs no project has nothing to re-derive from a new one, so
                // re-applying it would only clearAllPanels over whatever the user has open. That
                // is new since the fresh-start apply: a browser-only install comes up ON the
                // browser workspace, browses somewhere, and selecting a project would have
                // discarded the page. Project-shaped workspaces still re-apply, which is the
                // point of this effect - their tabs are built from {projectPath}.
                val alreadyApplied =
                    !choice.workspace.requiresProject() &&
                        workspaceManager.currentWorkspace.value?.id == choice.workspace.id
                if (!alreadyApplied) {
                    // Apply first: a refused apply keeps what is on screen, and entering the
                    // Space in the manager anyway would have it claiming a workspace that was
                    // never applied.
                    if (applyWorkspace(choice.workspace, splitViewState, windowProjectState)) {
                        workspaceManager.loadWorkspace(choice.workspace)
                    }
                }
            }
        }
    }

    // DefaultPlugin lifecycle: created per window, exposes the plugin system to the
    // host (bookmarks/terminal/editor API access), disposed with the composition.
    DisposableEffect(
        state.panelRegistry,
        state.tabRegistry,
        windowProjectState,
        state.windowGitState,
        windowId,
        workspaceManager,
        splitViewState,
    ) {
        val plugin =
            DefaultPlugin(
                panelRegistry = state.panelRegistry,
                tabRegistry = state.tabRegistry,
                windowProjectState = windowProjectState,
                windowGitState = state.windowGitState,
                _windowId = windowId,
                workspaceManager = workspaceManager,
                splitViewState = splitViewState,
            )
        state.currentDefaultPlugin = plugin
        state.draggablePanelComponent.update()

        // Teach crash attribution about plugins that have no UI on screen.
        //
        // Attribution used to consider only plugins with a *mounted* error
        // boundary, so a plugin with nothing on screen could not be blamed for a
        // crash it plainly caused - and an unattributable StackOverflowError
        // escalates to ending the app. That is how a self-recursive method in
        // terminal-tab took BOSS down from one click, with every surviving stack
        // frame naming it. Read lazily, on the crash path only.
        ai.rever.boss.plugin.sandbox.ui.KnownPlugins
            .install { plugin.dynamicPluginManager.pluginStates.value.keys }

        // Initialize BookmarkAPIAccess so UI code can access bookmarks via the plugin system
        BookmarkAPIAccess.initialize(plugin)

        // Initialize TerminalAPIAccess so host code can access terminal via the plugin system
        TerminalAPIAccess.initialize(plugin)

        // Initialize EditorAPIAccess so host code can access editor settings via the plugin system
        ai.rever.boss.services.editor.EditorAPIAccess
            .initialize(plugin)

        // Let `boss status` and `boss doctor` report this window's plugin health. DefaultPlugin's
        // init already created the manager, so a health query reads it and creates nothing.
        val pluginHealthSource = { currentPluginHealth(plugin.dynamicPluginManager) }
        WorkspaceHealthSources.registerPlugins(windowId, pluginHealthSource)

        onDispose {
            // Unregister first, before the plugin is disposed, so a health query never reads a disposed manager.
            WorkspaceHealthSources.unregisterPlugins(windowId, pluginHealthSource)

            // NOTE: Browser disposal moved to main.kt onCloseRequest handler
            // Browsers must be disposed BEFORE Compose disposal begins, not during it
            // See main.kt onCloseRequest for the disposeAllBrowsersBlocking() call

            // NOTE: the "Last Session" write is NOT here. It is app-level, not
            // per-window (#19), and lives in the windowId-keyed lifecycle effect
            // above via LastSessionCoordinator.
            // Keep these calls in the SAME disposal callback. Compose forgets sibling
            // effects in reverse order, so the earlier store effect runs after this one.
            // Panels must release resources before this window's plugin classloaders close,
            // during window teardown. Store disposal is idempotent.
            state.panelComponentStore.dispose()
            // Cleanup plugin coroutines. dispose() returns immediately - the teardown runs on
            // the plugin's own background scope and must not be joined here: this is the UI
            // thread, and blocking it is exactly the stall it exists to prevent.
            plugin.dispose()
            // NOTE: the updater is NOT torn down here. It is process-wide; the
            // first window to close used to cancel periodic checks and in-flight
            // downloads for every window still open (#19, #37). This window's
            // handle is released by rememberBossAppState, which also acquired it,
            // and app-level teardown is UpdateCoordinator.shutdown() in main.kt.

            // Unregister this window's state from the global registries.
            // SplitViewStateRegistry is not here: RegisterSplitViewState owns that pair on
            // the (windowId, splitViewState) keys, so an unrelated key change above cannot
            // drop a live window and a throw above cannot leak a dead one.
            WindowProjectStateRegistry.unregister(windowId)
            WindowRunnerStateRegistry.unregister(windowId)
            WindowGitStateRegistry.unregister(windowId)
        }
    }

    // AI provider settings are owned by the secret-manager plugin and loaded when its
    // panel is first rendered, so there is nothing to read at startup here.

    // Check if plugin install wizard should be shown (only for first window)
    // Depend on pluginWizardRetryCount to prevent race conditions - retry logic is explicit
    LaunchedEffect(isFirstWindow, state.currentDefaultPlugin, state.pluginWizardRetryCount) {
        val defaultPlugin = state.currentDefaultPlugin

        // Early exit: Check retry limit FIRST to prevent race conditions
        if (state.pluginWizardRetryCount >= 3) {
            logger.error(LogCategory.SYSTEM, "Plugin wizard fetch failed after 3 attempts, giving up")
            return@LaunchedEffect
        }

        // Early exit: Already checked successfully
        if (state.pluginWizardChecked) {
            return@LaunchedEffect
        }

        if (isFirstWindow && defaultPlugin != null) {
            // Get plugin manager (already initialized by this point)
            val pluginManager = defaultPlugin.dynamicPluginManager

            // Check if wizard was already completed
            val wizardCompleted =
                withContext(Dispatchers.IO) {
                    UserDataStorage.isPluginWizardCompleted()
                }

            // Startup plugin loading (persisted pass + external directory scan) is
            // asynchronous, so "no plugins installed" is only meaningful once it
            // finishes — checking mid-load read an empty registry and re-showed the
            // wizard on every restart. First run (!wizardCompleted) shows the wizard
            // regardless, so only the completed case needs to wait.
            if (wizardCompleted) {
                val loadFinished =
                    withTimeoutOrNull(30_000) {
                        defaultPlugin.awaitInitialPluginLoad()
                    }
                if (loadFinished == null) {
                    logger.warn(
                        LogCategory.SYSTEM,
                        "Startup plugin load still running after 30s; skipping wizard check",
                    )
                    state.pluginWizardChecked = true
                    return@LaunchedEffect
                }
            }

            // Check if any plugins are installed (in-memory operation, no IO needed)
            val installedPlugins = pluginManager.getInstalledPlugins()
            val hasNoPlugins = installedPlugins.isEmpty()

            // Show wizard if: (1) first time (wizard not completed) OR (2) no plugins installed
            val shouldShowWizard = !wizardCompleted || hasNoPlugins

            if (shouldShowWizard) {
                // Exponential backoff: 0ms, 500ms, 1000ms, 1500ms (on retries)
                if (state.pluginWizardRetryCount > 0) {
                    val delayMs = state.pluginWizardRetryCount * 500L
                    logger.info(
                        LogCategory.SYSTEM,
                        "Retrying plugin fetch after ${delayMs}ms delay",
                        mapOf(
                            "attempt" to (state.pluginWizardRetryCount + 1).toString(),
                        ),
                    )
                    delay(delayMs)
                }

                try {
                    val plugins =
                        withContext(Dispatchers.IO) {
                            PluginWizardIntegration.getAvailablePlugins()
                        }

                    if (plugins.isNotEmpty()) {
                        state.availablePluginsForWizard = plugins
                        state.showPluginInstallWizard = true
                        state.pluginWizardChecked = true // Set AFTER successfully showing wizard

                        val reason = if (!wizardCompleted) "first_time" else "no_plugins_installed"
                        logger.info(
                            LogCategory.SYSTEM,
                            "Plugin wizard shown",
                            mapOf(
                                "reason" to reason,
                                "availablePlugins" to plugins.size.toString(),
                            ),
                        )
                    } else {
                        // No plugins available to install
                        logger.info(LogCategory.SYSTEM, "No plugins available to install")
                        state.pluginWizardChecked = true // Set to prevent further attempts
                        if (!wizardCompleted) {
                            withContext(Dispatchers.IO) {
                                UserDataStorage.setPluginWizardCompleted(true)
                            }
                        }
                    }
                } catch (e: kotlin.coroutines.cancellation.CancellationException) {
                    throw e // Don't retry on scope cancellation
                } catch (e: Exception) {
                    logger.error(
                        LogCategory.SYSTEM,
                        "Failed to fetch plugins",
                        mapOf(
                            "attempt" to (state.pluginWizardRetryCount + 1).toString(),
                            "maxAttempts" to "3",
                        ),
                        error = e,
                    )
                    // Increment counter to trigger retry via LaunchedEffect dependency
                    state.pluginWizardRetryCount++
                }
            } else {
                logger.info(
                    LogCategory.SYSTEM,
                    "Plugin wizard not needed",
                    mapOf(
                        "wizardCompleted" to wizardCompleted.toString(),
                        "pluginsInstalled" to installedPlugins.size.toString(),
                    ),
                )
                state.pluginWizardChecked = true // Set to prevent further checks
            }
        }
    }

    // Start the app's update machinery. Idempotent and app-scoped: every window
    // asks, only the first one actually starts the periodic loop and the startup
    // check (previously each new window restarted the loop and re-fired a check).
    LaunchedEffect(Unit) {
        startUpdaterForApp(logger)
    }

    // Check and auto-update CLI version on startup
    LaunchedEffect(Unit) {
        launch {
            try {
                if (CLIVersionManager.needsCLIUpdate()) {
                    CLIInstaller.installCLI()
                }
            } catch (e: Exception) {
                // Non-fatal: the bundled CLI keeps working at its current version
                logger.warn(LogCategory.SYSTEM, "CLI auto-update failed", error = e)
            }
        }
    }

    // Load last used workspace on startup
    LaunchedEffect(workspaceManager, splitViewState) {
        // Wait for workspaces to be loaded
        workspaceManager.workspaces
            .onEach { configs ->
                // Clean up orphaned workspace states
                val existingWorkspaceIds = configs.map { it.id }.toSet()
                splitViewState.cleanupDeletedWorkspaces(existingWorkspaceIds)

                // Handle workspace restoration - only process when configs are loaded (non-empty)
                // Empty configs might mean either "loading" or "fresh install" - we use timeout for fresh install
                val canStartRestoration = !isFirstWindow || !state.workspaceRestorationStarted
                if (configs.isNotEmpty() && workspaceManager.currentWorkspace.value == null && canStartRestoration) {
                    // Only load "Last Session" for the first window (app startup)
                    // New windows should start fresh (Issue #129)
                    if (isFirstWindow) {
                        // The multi-Space record first, and the single-Space one only when there
                        // is none. An installed build upgrading into this has only
                        // `Last_Session.json`, so the fallback still preserves older sessions.
                        // Read here rather than up front because this branch is reached at most
                        // once: `loadWorkspace` below sets currentWorkspace, which is the guard
                        // on this whole block.
                        val sessionSet = workspaceManager.loadLastSessionSet()?.takeIf { isRestorable(it) }

                        // The record, BY ID. By name, a Space of the user's called "Last Session"
                        // was restored instead of the record - and the record's own layout, which
                        // is the crash-recovery copy, was never applied.
                        val lastSessionConfig = configs.find { it.id == LAST_SESSION_ID }

                        state.workspaceRestorationStarted = true
                        if (sessionSet != null) {
                            // Before applyWorkspace, for the reason the single-Space path below
                            // states: the effect watching selectedProject.path has to be able to
                            // tell a restore apart from the user picking a project. Every entry
                            // carries the window's project, so the active one's is all of them.
                            state.restoredProjectPath =
                                sessionSet.spaces
                                    .firstOrNull { it.id == sessionSet.activeWorkspaceId }
                                    ?.projectPath
                            val restored = restoreLastSessionSet(sessionSet, splitViewState, windowProjectState)
                            state.sessionRestoreRefused = restored.size != sessionSet.spaces.size
                        } else if (lastSessionConfig != null) {
                            // Ensure it has the correct ID
                            val configWithId = prepareSessionSpace(lastSessionConfig)
                            // Apply the last session workspace FIRST
                            // Before applyWorkspace, which is what selects the recorded
                            // project: the effect watching selectedProject.path has to be
                            // able to tell this apart from the user picking a project.
                            state.restoredProjectPath = configWithId.projectPath
                            // The explicit started flag excludes the fresh-install timeout
                            // while this suspends, without falsely claiming an unapplied Space.
                            try {
                                if (applyWorkspace(configWithId, splitViewState, windowProjectState)) {
                                    workspaceManager.loadWorkspace(configWithId)
                                } else {
                                    state.sessionRestoreRefused = true
                                }
                            } catch (e: kotlinx.coroutines.CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                state.sessionRestoreRefused = true
                                logger.error(
                                    LogCategory.WORKSPACE,
                                    "Last Session restore failed - continuing startup",
                                    error = e,
                                )
                            }
                        } else {
                            // No Last Session: this is the layout a fresh install opens on.
                            // Before markHandlersReady, since applyWorkspace clears panels.
                            applyDefaultWorkspaceOnFreshStart(splitViewState, windowProjectState)
                        }

                        // Mark workspace restoration as complete (for auto-show dialog logic)
                        if (state.sessionRestoreRefused) {
                            state.sessionRecoveryArchivePath =
                                withContext(Dispatchers.IO) { SessionRecoveryArchive().preserve() }
                            SessionRecoveryNotice.publish(state.sessionRecoveryArchivePath)
                        }
                        state.workspaceRestorationComplete = true

                        // CRITICAL: Mark handlers as ready AFTER Last Session loads (or after determining no session exists)
                        // This ensures URLs/terminals/files/workspaces create tabs AFTER workspace is loaded,
                        // not before (which would cause tabs to be destroyed by clearAllPanels)
                        state.markHandlersReady(isSessionResolved)
                    } else {
                        // New window - don't load Last Session, start with empty workspace, but still mark ready
                        state.markHandlersReady(isSessionResolved)
                    }
                }
            }.launchIn(this)
    }

    // Fallback timeout for fresh install (no workspaces on disk at all)
    // This handles the case where workspace manager never emits non-empty configs
    LaunchedEffect(isFirstWindow, isSessionResolved) {
        if (isFirstWindow && !state.workspaceRestorationComplete) {
            // Read timeout from settings (use current value, don't make it a key to avoid restart)
            val timeoutMs = StartupSettingsManager.currentSettings.value.workspaceLoadTimeoutMs
            delay(timeoutMs) // Wait for workspace manager to load from disk
            // A restore can outlast this timeout while waiting for plugin tab types.
            // Let its own completion mark handlers ready before requests create live tabs.
            if (!state.workspaceRestorationComplete && !state.workspaceRestorationStarted) {
                state.workspaceRestorationStarted = true
                // Still not complete after timeout - assume fresh install. Nothing was
                // restored and there are no workspaces on disk, so this is the very first
                // launch: apply the default layout before handlers can create tabs.
                applyDefaultWorkspaceOnFreshStart(splitViewState, windowProjectState)
                state.workspaceRestorationComplete = true
                state.markHandlersReady(isSessionResolved)
            }
        }
    }

    // Give new/unassigned windows a real default Space without rebuilding their live tabs.
    LaunchedEffect(state.workspaceRestorationComplete, splitViewState.currentWorkspaceId) {
        if (state.workspaceRestorationComplete &&
            (
                splitViewState.currentWorkspaceId == null ||
                    splitViewState.currentWorkspaceId?.startsWith("unsaved-window-") == true
            )
        ) {
            val space =
                workspaceManager.savedCopyOf(ai.rever.boss.components.workspaces.DefaultSpace.ID)
                    ?: ai.rever.boss.components.workspaces.DefaultSpace.planetBerul
            splitViewState.rebindCurrentWorkspace(space.id)
            workspaceManager.loadWorkspace(space)
        }
    }

    // Separate effect to handle session resolution AFTER Last Session may have loaded
    // This ensures terminal handler is marked ready even if session resolves late
    LaunchedEffect(isSessionResolved, workspaceManager.currentWorkspace.value) {
        if (isSessionResolved && workspaceManager.currentWorkspace.value != null) {
            // Session is now resolved and workspace has been loaded
            // Mark terminal handler ready if it hasn't been already
            TerminalHandlerService.markReady()
        }
    }

    // One-time plugin update check after plugins load (populates header update badges).
    LaunchedEffect(isFirstWindow, state.currentDefaultPlugin) {
        if (!isFirstWindow) return@LaunchedEffect
        val manager = state.currentDefaultPlugin?.dynamicPluginManager ?: return@LaunchedEffect
        val refs =
            manager.getInstalledPlugins().map {
                ai.rever.boss.components.plugin
                    .InstalledPluginRef(it.manifest.pluginId, it.manifest.displayName, it.manifest.version)
            }
        if (refs.isNotEmpty()) {
            ai.rever.boss.components.plugin.PluginUpdateBridge
                .refreshAll(refs)
        }
    }

    LaunchedEffect(state.currentDefaultPlugin, state.workspaceRestorationComplete) {
        if (state.currentDefaultPlugin != null && state.workspaceRestorationComplete) {
            ai.rever.boss.components.plugin.PluginUpdateBridge
                .startAutomaticUpdates()
        }
    }

    // Keep the badges honest whoever applies an update. The registry used to be
    // cleared only by the host's own update path, so a plugin updated from the
    // Toolbox or from its update toast kept offering a version it was already
    // running. Not gated on isFirstWindow: this outlives the window that started
    // it only if some window is still collecting, and the reconcile is an
    // idempotent filter, so several windows running it costs nothing.
    LaunchedEffect(state.currentDefaultPlugin) {
        val manager = state.currentDefaultPlugin?.dynamicPluginManager ?: return@LaunchedEffect
        manager.pluginStates.collect { states ->
            PluginUpdateRegistry.reconcile(states.mapValues { (_, info) -> info.manifest.version })
        }
    }

    // Monitor for layout changes to mark workspace as dirty and auto-save
    LaunchedEffect(splitViewState, workspaceManager) {
        var lastWorkspaceSnapshot: LayoutWorkspace? = null
        var saveJob: Job? = null

        // nominalPath(), which touches nothing, and hoisted out of the producer anyway. The
        // block below re-runs on the composition thread far more often than "on save": it
        // reads rootNode plus every tab's title, url and working directory, all snapshot
        // state, so a browser updating its title mid-navigation re-runs the whole walk.
        val defaultWorkingDirectory = DefaultWorkingDirectory.nominalPath()

        // The last layout this window extracted, so the unsaved flag can be recomputed when the
        // OTHER half of the comparison moves. Both halves change independently: the live layout
        // when the user does something, and the saved copy when a write lands - and a write lands
        // asynchronously (`saveCurrentWorkspace` returns before the file exists), so a flag set
        // only from the layout side would stay lit after a save until the user touched something
        // else. Recomputing from both is what makes the affordance self-healing rather than
        // needing a "now clear it" call after every save path in the app.
        var latestLayout: LayoutWorkspace? = null

        fun reportUnsaved() {
            val live = latestLayout
            // An empty id is a Space that cannot be keyed - `LayoutWorkspace.id` defaults to ""
            // and `applyWorkspace` mints one only for the copy it applies.
            val workspaceId = workspaceManager.currentWorkspace.value?.id
            if (live == null || workspaceId.isNullOrEmpty()) return
            workspaceManager.setWorkspaceUnsaved(
                windowId = windowId,
                workspaceId = workspaceId,
                unsaved = isUnsaved(live, workspaceManager.savedCopyOf(workspaceId)),
            )
        }

        fun extract() =
            extractCurrentWorkspace(
                splitViewState,
                selectedProject.path,
                defaultWorkingDirectory = defaultWorkingDirectory,
            )

        // Monitor the entire layout structure for changes.
        //
        // TWO sources, because the layout is kept in two kinds of state and one of them is
        // invisible to `snapshotFlow`:
        //
        // - The snapshot half sees everything that is Compose state - the split TREE, each pane's
        //   `_pinnedCount`, and each tab's own title, url and working directory.
        // - `tabListChanges()` sees what the snapshot half cannot: `tabsState` is a Decompose
        //   `Value`, so reading it registers no snapshot read and a tab added, closed, reordered or
        //   moved between panes changed NOTHING this flow was observing. Nothing re-extracted, so
        //   nothing was marked unsaved and nothing reached the Last Session record.
        //
        // Merged rather than folded into one producer, so each half stays the plain observation of
        // its own source. A change visible to both costs one extra extract and no more: the
        // downstream is idempotent, and a duplicate only reschedules the settle delay.
        merge(
            // Observe readiness too: prime the restored baseline when preservation completes,
            // rather than mistaking the user's first later edit for the initial snapshot.
            snapshotFlow { if (state.canCheckpointSession) extract() else null },
            splitViewState.tabListChanges().map { extract() },
        ).onEach { currentLayout ->
            if (currentLayout == null || !state.canCheckpointSession) return@onEach
            latestLayout = currentLayout
            reportUnsaved()

            val loadedConfig = workspaceManager.currentWorkspace.value

            // Prime on the FIRST extract of a loaded Space rather than treating it as a change:
            // the first walk of a Space that was just applied is not something the user did. A
            // window with no Space has nothing to prime against, and its first extract IS the
            // change that makes it "in" Last Session - both behaviours are as they were.
            val changed =
                when {
                    loadedConfig != null && lastWorkspaceSnapshot == null -> false
                    currentLayout != lastWorkspaceSnapshot -> true
                    else -> false
                }
            lastWorkspaceSnapshot = currentLayout
            if (!changed) return@onEach

            // Cancel previous save job if any
            saveJob?.cancel()

            saveJob =
                launch {
                    delay(LAYOUT_SETTLE_MS)
                    if (!state.canCheckpointSession) return@launch

                    // Recovery snapshots only - never the named Space the
                    // user is working in, whose file is written by an explicit save alone. See
                    // `layoutWatcherWrite`, which owns that decision, and note that the manager's
                    // current workspace IS still refreshed: it is the in-memory "Space I am in, as
                    // it looks now", which a plugin's Save reads.
                    val write =
                        layoutWatcherWrite(
                            current = loadedConfig,
                            live = currentLayout,
                            now = Clock.System.now().toEpochMilliseconds(),
                        )
                    updateSessionSpace(write.current, splitViewState)
                    // The in-memory copy tracks the live layout unconditionally; the FILES do
                    // not follow it to empty, so the record can be null. See `layoutWatcherWrite`.
                    write.record?.let { saveSessionRecovery(windowId, it, splitViewState) }
                }
        }.launchIn(this)

        // Reset snapshot when workspace changes
        workspaceManager.currentWorkspace
            .onEach { config ->
                if (config != null && config.id != LAST_SESSION_ID) {
                    // Workspace loaded (but not Last Session), reset tracking
                    lastWorkspaceSnapshot = null
                }
                // Whichever Space is showing now, the answer to "is it unsaved" is about that one.
                reportUnsaved()
            }.launchIn(this)

        // The saved side of the comparison. A successful write replaces the entry in this list -
        // and only a successful one does, which is why `savedCopyOf` reads it rather than
        // `currentWorkspace` - so this is where an auto-save or a press of the save button turns
        // the affordance off.
        workspaceManager.workspaces
            .onEach { reportUnsaved() }
            .launchIn(this)
    }
}

/**
 * How long the layout has to sit still before the watcher writes the Last Session record.
 *
 * The literal 2000 this replaces, named because it is now the ONE cadence in the auto-save (the
 * named-Space write it used to share the delay with is gone) and because a test asserting that a
 * Space stays unsaved "across the watcher's interval" has to be able to say which interval.
 */
private const val LAYOUT_SETTLE_MS = 2000L

/**
 * Every Space this window is running, and which one is showing - so a restart brings the whole
 * window back rather than the one Space that happened to be on screen. Null for a window running
 * fewer than two, which the single-Space record already describes on its own; see `sessionSetOf`.
 * One expression for the shutdown write and the in-session write, so the two cannot drift.
 */
private fun liveSessionSet(
    splitViewState: SplitViewState,
    projectPath: String,
    defaultWorkingDirectory: String,
): LastSessionSet? =
    sessionSetOf(
        spaces =
            extractRunningWorkspaces(
                splitViewState,
                projectPath,
                defaultWorkingDirectory = defaultWorkingDirectory,
                identityFor = { id -> workspaceManager.savedCopyOf(id) },
            ),
        activeWorkspaceId = splitViewState.currentWorkspaceId,
    )

/**
 * Ask the app-level [UpdateCoordinator] to start update checks.
 *
 * App-scoped, not window-scoped: every window calls this, and only the first call
 * starts anything (see [UpdateCoordinator.ensureStarted]).
 */
private suspend fun startUpdaterForApp(logger: ComponentLogger) {
    try {
        UpdateCoordinator.instance.ensureStarted()
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        // Non-fatal: user can still check for updates manually
        logger.warn(LogCategory.SYSTEM, "Update manager startup check failed", error = e)
    }
}
