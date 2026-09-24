package ai.rever.boss.components.workspaces

import ai.rever.boss.plugin.ui.BossThemeController
import ai.rever.boss.plugin.ui.BossThemes
import ai.rever.boss.utils.logging.BossLogger
import ai.rever.boss.utils.logging.LogCategory
import ai.rever.boss.utils.logging.decodeFailure
import androidx.compose.ui.graphics.Color
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import kotlin.time.Clock

/**
 * Manages layout workspaces with file-based storage.
 *
 * `fileManager` is a test seam: pass a manager pointed at a directory the test controls.
 * The app passes nothing, which resolves against the user's real documents location.
 */
class WorkspaceManager(
    private val fileManager: WorkspaceFileManager = WorkspaceFileManager(),
) {
    private val logger = BossLogger.forComponent("WorkspaceManager")
    private val _currentWorkspace = MutableStateFlow<LayoutWorkspace?>(null)
    val currentWorkspace: StateFlow<LayoutWorkspace?> = _currentWorkspace.asStateFlow()

    private val _workspaces = MutableStateFlow<List<LayoutWorkspace>>(emptyList())
    val workspaces: StateFlow<List<LayoutWorkspace>> = _workspaces.asStateFlow()

    /**
     * Every workspace each open window is RUNNING, by window id.
     *
     * A set per window, not a single id, because a window runs several workspaces at once.
     * Switching does not tear the old one down - `SplitViewState.preserveCurrentState` keeps its
     * whole split tree, live tab components and all - so a workspace you have switched away from
     * is still going, and its tabs still appear in `collectAllTabs`.
     *
     * [currentWorkspace] answers none of this. It is one value on a manager every window shares:
     * with two windows on different workspaces it names whichever loaded last, and it never knew
     * about the ones running behind the one on screen.
     */
    private val _windowWorkspaces = MutableStateFlow<Map<String, Set<String>>>(emptyMap())
    val windowWorkspaces: StateFlow<Map<String, Set<String>>> = _windowWorkspaces.asStateFlow()

    /** Every workspace running anywhere, across every open window. */
    val liveWorkspaceIds: Set<String> get() =
        _windowWorkspaces.value.values
            .flatten()
            .toSet()

    /**
     * Record every workspace [windowId] is running.
     *
     * Called by the window itself, which is the only thing that knows - the live set lives in
     * that window's SplitViewState. There is no single place inside this manager to hook:
     * `loadWorkspace` is reached from restore, from menu actions, from plugins and from the
     * workspace button, and only some of those know which window they are acting for.
     */
    fun setWindowWorkspaces(
        windowId: String,
        workspaceIds: Set<String>,
    ) {
        _windowWorkspaces.value =
            if (workspaceIds.isEmpty()) {
                _windowWorkspaces.value - windowId
            } else {
                _windowWorkspaces.value + (windowId to workspaceIds)
            }
    }

    /** Forget a window, on close. Without this its workspace stays marked active for ever. */
    fun releaseWindow(windowId: String) {
        _windowWorkspaces.value = _windowWorkspaces.value - windowId
        // And its unsaved marks, for the same reason: a closed window's dirt is not anybody's to
        // save, and a reused window id would inherit it.
        _unsavedWorkspaces.value = _unsavedWorkspaces.value - windowId
    }

    /**
     * Ids of the Spaces whose live layout differs from what is on disk, by window.
     *
     * **Per window, and that is not optional.** Two windows run different Spaces and each one's
     * layout is its own; one flat set would light the Save button in a window that has nothing to
     * save the moment the other window was edited. The window is the only party that can answer at
     * all - the live layout lives in its `SplitViewState` - so it reports, exactly as
     * [setWindowWorkspaces] has it report which Spaces it is running.
     *
     * A `StateFlow`, so the vertical bar's Save affordance can watch it. This replaces
     * `TabTreeState.modifiedWorkspaces`, which was written from three places and READ FROM NONE -
     * there was no dirty state in the app, only the bookkeeping for one.
     */
    private val _unsavedWorkspaces = MutableStateFlow<Map<String, Set<String>>>(emptyMap())

    /** Every Space with unsaved changes, in every window. See [isWorkspaceUnsavedIn]. */
    val unsavedWorkspaces: StateFlow<Map<String, Set<String>>> = _unsavedWorkspaces.asStateFlow()

    /**
     * Record whether [windowId]'s copy of [workspaceId] has changes that are not on disk.
     *
     * Called from the window's own layout watcher, which extracts the live layout already. The
     * decision itself is [isUnsaved], which is pure and tested; this only stores it.
     */
    fun setWorkspaceUnsaved(
        windowId: String,
        workspaceId: String,
        unsaved: Boolean,
    ) {
        val current = _unsavedWorkspaces.value[windowId].orEmpty()
        val updated = if (unsaved) current + workspaceId else current - workspaceId
        if (updated == current) return
        _unsavedWorkspaces.value =
            if (updated.isEmpty()) {
                _unsavedWorkspaces.value - windowId
            } else {
                _unsavedWorkspaces.value + (windowId to updated)
            }
    }

    /** Whether [windowId] holds unsaved changes to [workspaceId]. */
    fun isWorkspaceUnsavedIn(
        windowId: String,
        workspaceId: String,
    ): Boolean = workspaceId in _unsavedWorkspaces.value[windowId].orEmpty()

    /**
     * The Space with [workspaceId] as it exists ON DISK, or null if nothing there answers to it.
     *
     * [workspaces] is the honest answer to that question and [currentWorkspace] is not:
     * `updateCurrentWorkspace` writes the live layout into it BEFORE the save is attempted, so
     * comparing against it would read clean the instant an auto-save was queued rather than when
     * the bytes landed. This list is only replaced once `fileManager` has returned a path.
     */
    fun savedCopyOf(workspaceId: String): LayoutWorkspace? = _workspaces.value.firstOrNull { it.id == workspaceId }

    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())

    /** Picker list; recovery records remain available internally even when the slot is hidden. */
    val visibleWorkspaces: StateFlow<List<LayoutWorkspace>> =
        combine(workspaces, WorkspaceSettingsManager.currentSettings) { spaces, settings ->
            visibleSessionSpaces(spaces, settings.enableLastSessionSpace)
                .filterNot { it.id in PredefinedWorkspaces.allIds || isRecoverySnapshot(it) }
        }.stateIn(scope, SharingStarted.Eagerly, emptyList())

    /**
     * Serializes every workspace MUTATION - save, import, rename, delete and the session-record
     * write - so each one commits its disk file and its registry rows as ONE indivisible step.
     *
     * **The bug this closes.** Mutations were fire-and-forget coroutines whose disk I/O ran on
     * the multi-threaded IO pool: a delete issued alongside a save or rename of the same Space
     * could remove the file while the save's write was in flight, and each then updated the
     * registry on its own - ending with a Space the picker still lists whose file is gone, or a
     * file on disk no registry row points at that comes back as a "deleted" Space after the next
     * launch. One lock held across both halves makes every interleaving apply the mutations in
     * issue order and atomically, so the registry and the directory can never disagree.
     *
     * One lock for everything, not a per-path lock: the registry is a single list every operation
     * rewrites, so mutations must be serialized against each other to be atomic at all, and the
     * rate is a handful of user-paced actions a session. [saveLastSessionBlocking] deliberately
     * does NOT take it: its callers are on the shutdown path, where suspending on a lock against
     * a dispatcher that may never run again is a deadlock, and the LastSessionCoordinator already
     * claims the session write for one window.
     */
    internal val mutations = Mutex()

    /**
     * Whether the startup scan has published. Until it has, a delete that lands records its id in
     * [idsDeletedBeforeScanPublish]: the scan may already have read that Space's file, and without
     * the record the publish would list the Space again beside a file that is gone. See
     * `mergeScanIntoCurrent`.
     */
    private var startupScanPublished = false

    /** Ids deleted under [mutations] while the startup scan was still reading. */
    private val idsDeletedBeforeScanPublish = mutableSetOf<String>()

    /**
     * The file each Space was LOADED from, by id, for the ones whose path predates
     * [WorkspaceFileManagerCommon.fileNameForId].
     *
     * A new Space is written to `<id>.json` and needs no entry. A Space read out of
     * `Code_Review.json` keeps saving into `Code_Review.json`, so **an upgrade rewrites and renames
     * nothing on disk** - the same in-memory-migration discipline `mergeSavedWorkspaces` uses, and
     * for the same reason: a launch that half-wrote would be worse than any naming.
     *
     * Populated by the load scan, which already reads every file's id out of its contents.
     */
    private val loadedFileNames = mutableMapOf<String, String>()

    /** Where [workspace] should be written: the file it came from, or `<id>.json`. */
    private fun fileNameFor(workspace: LayoutWorkspace): String =
        loadedFileNames[workspace.id] ?: WorkspaceFileManagerCommon.fileNameForId(workspace.id)

    // Callback for when a workspace is deleted
    private var onWorkspaceDeleted: ((String) -> Unit)? = null

    /**
     * Which theme each Space has been given, by workspace id - the OVERRIDES only.
     *
     * A Space that names none is not absent from the feature, it is riding a default:
     * [TEMPLATE_SPACE_THEMES] for one of the eight layouts BOSS ships, and the Settings choice for
     * everything else. [spaceThemeId] is what resolves the three; nothing should read this map
     * without it.
     */
    private val _spaceThemes = MutableStateFlow<Map<String, String>>(emptyMap())
    val spaceThemes: StateFlow<Map<String, String>> = _spaceThemes.asStateFlow()

    /**
     * Whether anything has assigned a Space theme since this manager was built.
     *
     * The disk read is a SEED, and a seed must not land on top of a decision. [loadSpaceThemes] is
     * asynchronous, so a `setSpaceTheme` made while it is still in flight - the template
     * inheritance in `WorkspaceTemplate` does exactly that, in the first moments of a manager's
     * life - was overwritten by whatever the file happened to say, silently and only sometimes.
     * Merging the two instead would fix a set and break a CLEAR, since a cleared key is absent
     * from both maps and the file would put it back.
     */
    private var spaceThemesAssigned = false

    /**
     * The colour each Space is wearing, by workspace id, for `ActiveTabsProvider.workspaceAccents`.
     *
     * Keyed over every Space the app knows - the eight shipped layouts and everything saved
     * ([workspaces] already holds both), plus whatever is running and whatever has an override -
     * because the panels that read this are listing Spaces they are not in. The union is taken
     * rather than [workspaces] alone so a Space running from a file that has since been deleted
     * still has a colour while it is on screen.
     *
     * Derived from all three inputs, so it moves when a Space is re-themed AND when the Settings
     * baseline changes: every Space with no theme of its own is riding that baseline, so a Settings
     * pick has to repaint all of them.
     */
    val spaceAccents: StateFlow<Map<String, Color>> =
        combine(
            _workspaces,
            _windowWorkspaces,
            _spaceThemes,
            SettingsThemeBaseline.themeId,
        ) { spaces, windows, overrides, baseline ->
            (spaces.map { it.id } + windows.values.flatten() + overrides.keys)
                .filter { it.isNotEmpty() }
                .distinct()
                .associateWith { BossThemes.byId(spaceThemeId(it, overrides, baseline)).colors.signal }
        }.stateIn(scope, SharingStarted.Eagerly, emptyMap())

    /** The theme [workspaceId] should be showing, resolved through [spaceThemeId]. */
    fun themeIdFor(workspaceId: String): String {
        val overrides = _spaceThemes.value
        return spaceThemeId(workspaceId, overrides, SettingsThemeBaseline.themeId.value)
    }

    /**
     * Give [workspaceId] a theme of its own, or hand it back to its default when [themeId] is null.
     *
     * **`BossThemeController.select` and nothing else.** `AppThemeSettingsManager.select` would
     * write the id into `app-theme-settings.json`, and after two Space switches the baseline the
     * user chose in Settings would be gone - along with the answer for every Space that names no
     * theme. A Space theme is an override LAYERED OVER that choice, which is why the two writes
     * land in different files.
     */
    fun setSpaceTheme(
        workspaceId: String,
        themeId: String?,
    ) {
        val updated = withSpaceTheme(_spaceThemes.value, workspaceId, themeId, SettingsThemeBaseline.themeId.value)
        // Marked even when nothing moves, because "the answer is already what you asked for" is
        // still a decision the seed must not overwrite.
        spaceThemesAssigned = true
        if (updated == _spaceThemes.value) return
        _spaceThemes.value = updated
        // Only when it is the Space on screen: re-theming a Space you are not in must not re-skin
        // the app out from under you.
        if (_currentWorkspace.value?.id == workspaceId) applySpaceTheme(workspaceId)
        scope.launch {
            val written =
                withContext(Dispatchers.IO) {
                    fileManager.writeDocumentBlocking(SPACE_THEMES_FILE, spaceThemesDocument(updated))
                }
            if (!written) {
                logger.warn(
                    LogCategory.WORKSPACE,
                    "Space theme write failed",
                    mapOf("workspace" to workspaceId, "themes" to updated.size.toString()),
                )
            }
        }
    }

    /** Put the app on [workspaceId]'s theme. A no-op for an id whose answer is already showing. */
    private fun applySpaceTheme(workspaceId: String) {
        BossThemeController.select(themeIdFor(workspaceId))
    }

    private fun loadSpaceThemes() {
        scope.launch {
            val json = fileManager.loadDocument(SPACE_THEMES_FILE)
            val assignments = spaceThemesFrom(json)
            if (json != null && assignments.isEmpty()) {
                // There were bytes and they said nothing: a broken record, or one naming only
                // themes this build has retired. An empty map is never written (see
                // `spaceThemesDocument`), so there is no innocent case this shouts about.
                logger.warn(LogCategory.WORKSPACE, "Space themes record could not be read")
            }
            // The seed lands only on a store nobody has written to yet. See [spaceThemesAssigned].
            if (!spaceThemesAssigned) _spaceThemes.value = assignments
            // Re-resolve whatever is already on screen. This read is asynchronous and the session
            // restore does not wait for it, so a Space entered first would be sitting on the
            // Settings theme rather than its own until the next switch.
            _currentWorkspace.value?.let { applySpaceTheme(it.id) }
        }
    }

    init {
        // Load workspaces from both predefined and saved files
        loadAllWorkspaces()
        loadSpaceThemes()
    }

    private fun loadAllWorkspaces() {
        scope.launch {
            val saved = mutableListOf<LayoutWorkspace>()

            // Load saved workspaces from disk
            try {
                val savedWorkspaces =
                    withContext(Dispatchers.IO) {
                        fileManager.listWorkspaces()
                    }
                savedWorkspaces.forEach { fileInfo ->
                    // The reserved record files live in this directory and are not Spaces - the
                    // session-set store and the Space-theme store. The scan is "every *.json",
                    // so without this each is deserialized as a Space on every launch, fails,
                    // and logs a warning for ever. The list lives in WorkspaceFileManagerCommon,
                    // shared with the write-side guard, which extends it with the session-record
                    // spellings it must refuse too, so the two cannot drift apart (#926).
                    if (WorkspaceFileManagerCommon.isReservedDocumentFileName(fileInfo.fileName)) return@forEach
                    val workspace =
                        withContext(Dispatchers.IO) {
                            fileManager.loadWorkspace(fileInfo.fileName)
                        }
                    workspace?.let {
                        // Ensure workspace has an ID
                        val withId = it.withStableId()
                        if (fileInfo.fileName == ".json") {
                            // A legacy id-less build wrote the literal file ".json" - and that
                            // file IS a real Space (the last id-less import, the one that
                            // survived the overwrite). Adopt it: save the Space under its own
                            // <id>.json and remove the nameless file so it is not re-adopted
                            // every launch. Never write it back AS ".json".
                            val adoptedName = WorkspaceFileManagerCommon.fileNameForId(withId.id)
                            if (fileManager.saveWorkspace(withId, adoptedName) != null) {
                                runCatching { fileManager.deleteWorkspace(".json") }
                            } else {
                                logger.warn(
                                    LogCategory.WORKSPACE,
                                    "Could not adopt a legacy nameless workspace file - it will be retried next launch",
                                )
                            }
                            saved.add(withId)
                            loadedFileNames[withId.id] = adoptedName
                            return@forEach
                        }
                        if (withId !== it) {
                            // A file carrying no id minted a fresh one on EVERY launch, so the
                            // Space's identity - session-set membership, preserved-state keys -
                            // never matched across a relaunch. Write the minted id back into the
                            // file it came from, once, and the next load reads a stable id. The
                            // serializer re-emits the model, so a hand-maintained file loses its
                            // formatting and unknown keys: BOSS takes ownership of the file on
                            // first launch. If the write fails the next launch would mint yet
                            // another id - the original bug, silently - so say so.
                            if (fileManager.saveWorkspace(withId, fileInfo.fileName) == null) {
                                logger.warn(
                                    LogCategory.WORKSPACE,
                                    "Could not persist a minted workspace id - it will be re-minted next launch",
                                    mapOf("fileName" to fileInfo.fileName),
                                )
                            }
                        }
                        saved.add(withId)
                        // Remember the file it came from, so a legacy path keeps being this
                        // Space's file. A file already named `<id>.json` records the same answer
                        // `fileNameFor` would derive, so the entry is harmless either way.
                        loadedFileNames[withId.id] = fileInfo.fileName
                    }
                }
            } catch (e: Exception) {
                // Log error but continue with predefined workspaces
                logger.warn(LogCategory.WORKSPACE, "Error loading workspaces", error = e)
            }

            // Merged by ID, never by name. A saved file called "Codex" used to be DROPPED here in
            // favour of the shipped layout of that name, and so did a save made while the current
            // Space was a built-in - which is the Save button not working. See
            // `mergeSavedWorkspaces`, which also says what becomes of a legacy file whose id IS a
            // built-in's.
            // And the scan's answer is merged INTO the registry under the lock, not written over
            // it: a save, delete or MCP register admitted while the scan was reading disk is the
            // newer decision and must survive the seed. See `mergeScanIntoCurrent`, which also
            // says what becomes of a Space deleted mid-scan.
            publishScanIntoRegistry(saved)
        }
    }

    /**
     * The startup scan's publish: its answer lands under the mutation lock, merged INTO a
     * registry that mutations may already have moved rather than written over it. See
     * `mergeScanIntoCurrent` for what each kind of racer contributes; the publish flag and the
     * recorded deletes it reads are the [WorkspaceManager] side of that contract.
     */
    private suspend fun publishScanIntoRegistry(saved: List<LayoutWorkspace>) {
        mutations.withLock {
            startupScanPublished = true
            val deletedSinceScanStarted = idsDeletedBeforeScanPublish.toHashSet()
            idsDeletedBeforeScanPublish.clear()
            _workspaces.value =
                mergeScanIntoCurrent(
                    _workspaces.value,
                    mergeSavedWorkspaces(PredefinedWorkspaces.allWorkspaces, saved),
                    deletedSinceScanStarted,
                ).let { spaces ->
                    if (spaces.any { it.id == DefaultSpace.ID }) spaces else listOf(DefaultSpace.planetBerul) + spaces
                }
        }
    }

    /**
     * Load a workspace - ENTER this Space, which is also what re-skins the app.
     *
     * **The one door.** Every way into a Space goes through here: the Space button and its menu,
     * the picker, the switch path, a deep link, the CLI, a plugin's `WorkspaceDataProvider`, the
     * fresh-start default and both session restores. Hanging the theme off this rather than off a
     * collector on [currentWorkspace] is what keeps a rename or a save - which also write that
     * flow - from being read as entering somewhere.
     *
     * With two windows on different Spaces the last switch wins, because there is one
     * `BossThemeController` for the process and one app to skin. That is accepted, and it is the
     * same thing [currentWorkspace] itself has always done.
     */
    fun loadWorkspace(workspace: LayoutWorkspace) {
        _currentWorkspace.value = workspace
        applySpaceTheme(workspace.id)
        if (workspace.id !in PredefinedWorkspaces.allIds && !isRecoverySnapshot(workspace)) {
            scope.launch {
                val settings = WorkspaceSettingsManager.currentSettings.value
                val recent = listOf(workspace.id) + settings.recentSpaceIds.filterNot { it == workspace.id }
                WorkspaceSettingsManager.updateSettings(settings.copy(recentSpaceIds = recent))
            }
        }
    }

    /** Persist a new empty Space before offering it for switching. */
    suspend fun createSpace(name: String): LayoutWorkspace? {
        val space =
            DefaultSpace.planetBerul.copy(
                id = LayoutWorkspace.generateId(),
                name = uniqueWorkspaceName(name.trim().ifBlank { "New Space" }, savedSpaceNames(_workspaces.value)),
                timestamp = Clock.System.now().toEpochMilliseconds(),
                layout =
                    ai.rever.boss.plugin.workspace.SplitConfig.SinglePanel(
                        PanelConfig(id = "panel-${LayoutWorkspace.generateId()}", tabs = emptyList()),
                    ),
            )
        val fileName = fileNameFor(space)
        withContext(Dispatchers.IO) { fileManager.saveWorkspace(space, fileName) } ?: return null
        loadedFileNames[space.id] = fileName
        _workspaces.value = _workspaces.value + space
        return space
    }

    /**
     * Save current workspace to disk
     */
    fun saveCurrentWorkspace(name: String? = null): LayoutWorkspace? = saveCurrentWorkspace(name, onSaved = {})

    internal fun saveCurrentWorkspace(
        name: String?,
        onSaved: (LayoutWorkspace) -> Unit,
        onFailed: (String) -> Unit = {},
    ): LayoutWorkspace? {
        val current = _currentWorkspace.value ?: return null
        val now = Clock.System.now().toEpochMilliseconds()
        val savedWorkspace =
            if (isSpaceSlot(current.id)) {
                // Saving while the current Space is a SLOT - a shipped layout, or the `last-session`
                // autosave record - creates the user's own copy rather than writing over the slot:
                // a new id, and a name that collides with nothing and is never "Last Session".
                // Writing the slot's own id and name is what the old behaviour did, and the file it
                // produced was silently dropped on the next launch. See `savedCopyOfSlot`.
                savedCopyOfSlot(
                    current = current,
                    id = LayoutWorkspace.generateId(),
                    now = now,
                    // Only other SPACES, so saving out of the shipped Claude Code gives a Space
                    // called "Claude Code" rather than "Claude Code 2". See `savedSpaceNames`.
                    takenNames = savedSpaceNames(_workspaces.value),
                    requestedName = name,
                )
            } else {
                current.copy(
                    id = current.id.ifBlank { mintWorkspaceId() },
                    // A typed name goes through `uniqueWorkspaceName` too, which it used to
                    // bypass entirely - the one path that could still put two identical rows in
                    // the list. Its own name is never "taken" by itself, so re-saving a Space
                    // under the name it already has is not numbered.
                    name =
                        name?.let {
                            uniqueWorkspaceName(it, savedSpaceNames(_workspaces.value) - current.name)
                        } ?: current.name,
                    timestamp = now,
                )
            }

        scope.launch {
            mutations.withLock {
                // Save to disk (on IO thread)
                val fileName = fileNameFor(savedWorkspace)
                val filePath =
                    withContext(Dispatchers.IO) {
                        fileManager.saveWorkspace(savedWorkspace, fileName)
                    }
                // Disk first, registry second, and only when the disk write answered: a save
                // that failed must not leave a row in the picker for a file that does not exist.
                if (filePath == null) return@withLock
                loadedFileNames[savedWorkspace.id] = fileName
                // Update workspaces list (on Main thread), keyed by ID for the reason
                // `mergeSavedWorkspaces` is: by NAME, saving a Space of the user's that happens to
                // be called "Codex" replaced the SHIPPED Codex in this list, so the Templates
                // section lost a tile for the rest of the session. By name a RENAME also appended a
                // second entry rather than updating the one it renamed, since the new name matched
                // nothing.
                val workspaces = _workspaces.value.toMutableList()
                val existingIndex = workspaces.indexOfFirst { it.id == savedWorkspace.id }

                if (existingIndex >= 0) {
                    workspaces[existingIndex] = savedWorkspace
                } else {
                    workspaces.add(savedWorkspace)
                }

                _workspaces.value = workspaces
                _currentWorkspace.value = savedWorkspace
                onSaved(savedWorkspace)
            } else {
                // `fileManager` already logged the write error; the caller must still hear the
                // save FAILED, because the unsaved mark is derived from the list above - without
                // a message the user gets a Space button that stays lit and no explanation.
                logger.warn(
                    LogCategory.WORKSPACE,
                    "Space save did not land on disk; reporting the failure to the caller",
                    mapOf("workspace" to savedWorkspace.name, "id" to savedWorkspace.id),
                )
                onFailed(savedWorkspace.name)
            }
        }

        return savedWorkspace
    }

    /**
     * Write [record] as the Last Session file on the calling thread, and return whether it landed.
     * [noteLastSessionRecordWritten] then refreshes the list entry, on the manager's dispatcher,
     * unless the caller was cancelled meanwhile: the window is going away then, and the file is
     * already on disk.
     *
     * The layout watcher's record write, blocking so it can sit beside the set's inside
     * `LastSessionCoordinator.writeInSession`, under the lock the shutdown write takes (see
     * `writeInSessionRecovery`). Deliberately does NOT
     * touch [currentWorkspace]: while the user is working in a named Space that is the Space they
     * are in, and stamping it "Last Session" would rename it under them. The caller sets it, from
     * `LayoutWatcherWrite.current`, which is the live layout under the identity it already has.
     */
    fun writeLastSessionRecordBlocking(record: LayoutWorkspace): Boolean {
        if (fileManager.saveWorkspaceBlocking(record, fileNameFor(record)) != null) return true
        logger.warn(LogCategory.WORKSPACE, "Last Session record write failed")
        return false
    }

    /**
     * Refresh the list entry for a [record] [writeLastSessionRecordBlocking] has just written.
     *
     * The list entry IS refreshed, because [savedCopyOf] reads that list to answer "what is on
     * disk" and the unsaved flag is derived from the answer - an entry left stale would say the
     * Last Session record needs saving when it had just been written.
     */
    fun noteLastSessionRecordWritten(record: LayoutWorkspace) {
        loadedFileNames[record.id] = fileNameFor(record)
        _workspaces.value =
            _workspaces.value.toMutableList().also { workspaces ->
                // By ID. By NAME this wrote over whatever row happened to be called "Last
                // Session", which after the merge stopped keying on names can be a Space of the
                // user's that is merely CALLED that.
                val existingIndex = workspaces.indexOfFirst { it.id == record.id }
                if (existingIndex >= 0) workspaces[existingIndex] = record else workspaces.add(record)
            }
    }

    /**
     * Persist [layout] as the "Last Session" workspace, blocking until the file
     * has been written, and return whether the write succeeded.
     *
     * For the shutdown path only. [saveCurrentWorkspace] is fire-and-forget on a
     * `Dispatchers.Main` scope, which cannot be trusted while the app is closing:
     * the coroutine is queued behind the teardown that scheduled it, so the
     * process can exit before the write ever starts — the layout users report as
     * "disappeared". This writes on the calling thread instead, so returning
     * means the session is on disk.
     */
    fun saveLastSessionBlocking(layout: LayoutWorkspace): Boolean {
        val lastSession =
            asLastSession(layout).copy(
                timestamp = Clock.System.now().toEpochMilliseconds(),
            )
        val fileName = fileNameFor(lastSession)
        val filePath = fileManager.saveWorkspaceBlocking(lastSession, fileName)
        if (filePath == null) {
            logger.warn(LogCategory.WORKSPACE, "Last Session save failed", mapOf("workspace" to lastSession.name))
            return false
        }
        loadedFileNames[lastSession.id] = fileName
        _currentWorkspace.value = lastSession
        _workspaces.value =
            _workspaces.value.toMutableList().also { workspaces ->
                // By ID, for the reason `noteLastSessionRecordWritten` states.
                val existingIndex = workspaces.indexOfFirst { it.id == lastSession.id }
                if (existingIndex >= 0) workspaces[existingIndex] = lastSession else workspaces.add(lastSession)
            }
        return true
    }

    /**
     * Persist [set] as the multi-Space session record, blocking until the bytes are down, and
     * return whether the write succeeded. A null [set] DELETES the record.
     *
     * The shutdown path's other half, beside [saveLastSessionBlocking], and blocking for the same
     * reason: a coroutine queued on `Dispatchers.Main` while the app is closing may never run.
     * Both are called under `LastSessionCoordinator`'s single claim, so the two files are written
     * together by one window and cannot disagree about which session they describe. During the
     * session the same window keeps both current, with this and [writeLastSessionRecordBlocking]
     * under `LastSessionCoordinator.writeInSession`, so a hard kill finds a set as fresh as the
     * record rather than the one the previous clean shutdown left.
     *
     * The delete is not tidiness. Restore reads the set in preference to `Last_Session.json`, so a
     * set left behind by a three-Space session would reopen two Spaces after a session that had
     * closed them.
     */
    fun saveLastSessionSetBlocking(set: LastSessionSet?): Boolean {
        val written =
            fileManager.writeDocumentBlocking(
                LAST_SESSION_SET_FILE,
                set?.let { LastSessionSetSerializer.serialize(it) },
            )
        if (!written) {
            logger.warn(
                LogCategory.WORKSPACE,
                "Last Session set write failed",
                mapOf("spaces" to (set?.spaces?.size ?: 0).toString(), "removing" to (set == null).toString()),
            )
        }
        return written
    }

    /**
     * The multi-Space session record on disk, or null when there is none or it cannot be read.
     *
     * Null is the ordinary answer, not an error: an installed build upgrading into this has only
     * `Last_Session.json`. New builds write a set even for a single Space to retain its id. A file that
     * cannot be parsed is also null, so a truncated or hand-broken record falls back to the
     * single-Space restore rather than failing the launch.
     */
    suspend fun loadLastSessionSet(): LastSessionSet? {
        val json = fileManager.loadDocument(LAST_SESSION_SET_FILE) ?: return null
        return try {
            LastSessionSetSerializer.deserialize(json)
        } catch (e: SerializationException) {
            // Saved session documents can contain tab URLs, project paths and terminal commands.
            // kotlinx includes the input document in its decoder message, so keep only location
            // and exception-type diagnostics.
            logger.warn(LogCategory.WORKSPACE, "Last Session set could not be read", decodeFailure(e))
            null
        } catch (e: Exception) {
            logger.warn(LogCategory.WORKSPACE, "Last Session set could not be read", error = e)
            null
        }
    }

    /**
     * Reset to default workspace
     */
    fun resetToDefault() {
        _currentWorkspace.value = null
    }

    /**
     * Export workspace to JSON
     */
    fun exportWorkspace(workspace: LayoutWorkspace): String = WorkspaceSerializer.serialize(workspace)

    /**
     * Import workspace from JSON
     */
    fun importWorkspace(jsonString: String): LayoutWorkspace? =
        try {
            // A hand-written or agent-authored file commonly carries no id. Blank used to save
            // as the literal file ".json", which every id-less import then shared - the second
            // destroyed the first. The minted id is written back with the Space below, so it
            // stays stable across launches instead of being re-minted on every load.
            val raw = WorkspaceSerializer.deserialize(jsonString)
            val withSafeId = raw.withImportableId()
            if (raw.id != withSafeId.id) {
                logger.info(
                    LogCategory.WORKSPACE,
                    "Re-minted imported workspace id to avoid collisions or reserved record overwrite",
                    mapOf("previousId" to raw.id, "newId" to withSafeId.id),
                )
            }
            val uniqueName = uniqueWorkspaceName(withSafeId.name, savedSpaceNames(_workspaces.value))
            val workspace = if (uniqueName != withSafeId.name) withSafeId.copy(name = uniqueName) else withSafeId

            // The reserved-store gate the MCP create path applies to a caller-chosen id (#926,
            // #964), evaluated on the name the save will write (#1627). withImportableId re-mints
            // an id whose own fileNameForId lands on a reserved record, but fileNameFor can
            // instead answer a name the load scan recorded into loadedFileNames - a name the
            // identity rule never consulted - so the check runs on the actual write target.
            // Refusal mirrors the MCP answer: before anything is created or applied, so the
            // import reports failure whole rather than registering a Space that never persisted.
            val fileName = fileNameFor(workspace)
            val reserved = reservedWorkspaceStoreFileName(fileName)
            if (reserved != null) {
                logger.warn(
                    LogCategory.WORKSPACE,
                    "Refusing to import a workspace onto the reserved store file '$reserved'",
                    mapOf("workspaceId" to workspace.id, "fileName" to fileName),
                )
                null
            } else {
                // Save the imported workspace to disk
                scope.launch {
                    withContext(Dispatchers.IO) {
                        fileManager.saveWorkspace(workspace, fileName)
                    }
                    loadedFileNames[workspace.id] = fileName

                    // Update workspaces list (on Main thread), by ID. By NAME an import whose name
                    // matched anything already listed wrote the file and then declined to add the row,
                    // so the user pressed Open from File and saw nothing happen at all.
                    val workspaces = _workspaces.value.toMutableList()
                    val existingIndex = workspaces.indexOfFirst { it.id == workspace.id }
                    if (existingIndex >= 0) workspaces[existingIndex] = workspace else workspaces.add(workspace)
                    _workspaces.value = workspaces
                }

                workspace
            }
        } catch (e: SerializationException) {
            // Import JSON has the same private layout data as an on-disk Space. Do not route the
            // caller-provided document back into logs through the decoder exception.
            logger.warn(LogCategory.WORKSPACE, "Failed to import workspace from JSON", decodeFailure(e))
            null
        } catch (e: Exception) {
            logger.warn(LogCategory.WORKSPACE, "Failed to import workspace from JSON", error = e)
            null
        }

    /**
     * Registers [workspace] in the in-memory picker list without touching disk.
     *
     * For callers that persist the workspace file through their own
     * [WorkspaceFileManager] - the MCP `create_workspace` tool writes through the provider's
     * file manager, the same door `close_workspace` deletes through, and in tests that is a
     * directory the manager's own file manager does not see - but still want the Space visible
     * in the picker for this session. [importWorkspace] would double-write the file.
     */
    fun registerWorkspace(workspace: LayoutWorkspace): LayoutWorkspace {
        // Same door as import: an id registered blank would key this list under "" and later
        // save as ".json". Mint before the workspace enters the list - and hand the registered
        // Space back, since a minted id exists only inside this list until the caller persists
        // it through its own file manager.
        val registered = workspace.withStableId()
        // Under the same lock as every other registry mutation: an MCP create racing a
        // delete or rename would otherwise read a stale list and write it back over the change.
        // The mint and the returned Space stay synchronous - the caller persists the file
        // through its own file manager and needs the id now - but the list update itself goes
        // through the lock, so it cannot overwrite a concurrent mutation.
        scope.launch {
            mutations.withLock {
                val workspaces = _workspaces.value.toMutableList()
                val existingIndex = workspaces.indexOfFirst { it.id == registered.id }
                if (existingIndex >= 0) workspaces[existingIndex] = registered else workspaces.add(registered)
                _workspaces.value = workspaces
            }
        }
        return registered
    }

    /**
     * Set callback for when a workspace is deleted
     */
    fun setOnWorkspaceDeleted(callback: (String) -> Unit) {
        onWorkspaceDeleted = callback
    }

    /**
     * Delete the Space named [name].
     *
     * **Resolves the name to ONE Space and then works by id.** Two rows can share a name now that
     * the merge keys on ids, and by name this filtered BOTH out of the list while deleting one
     * file and firing `onWorkspaceDeleted` once - so the second Space vanished from every list
     * while its tabs were never torn down and its file stayed on disk. The name form is kept
     * because it is the plugin api's shape (`WorkspaceDataProvider.deleteWorkspace(name)`); a
     * caller that knows which one it means should use [deleteWorkspaceById].
     */
    fun deleteWorkspace(name: String) {
        val workspace = _workspaces.value.find { it.name == name } ?: return
        deleteWorkspaceById(workspace.id)
    }

    /** Delete the Space with [workspaceId]. Refuses a shipped layout, which has no file to delete. */
    fun deleteWorkspaceById(workspaceId: String) {
        scope.launch {
            mutations.withLock {
                // Re-resolved UNDER the lock: a save or rename admitted ahead of this delete has
                // changed the registry since this was issued, and the delete must act on the Space
                // as it is now - or on nothing, if another delete already removed it.
                val workspace = _workspaces.value.find { it.id == workspaceId } ?: return@withLock
                // By ID, not by name: a Space merely CALLED "Codex" is the user's and is deletable,
                // where the shipped Codex is not. By name the veto refused both.
                if (!isUserOwnedSpace(workspaceId)) return@withLock

                val deleted =
                    withContext(Dispatchers.IO) {
                        fileManager.deleteWorkspace(fileNameFor(workspace))
                    }
                if (deleted) {
                    // Update state on Main thread
                    _workspaces.value = _workspaces.value.filter { it.id != workspaceId }
                    loadedFileNames.remove(workspaceId)
                    // Recorded until the startup scan publishes: that scan may have read this
                    // Space's file before the delete removed it, and must not list it again.
                    if (!startupScanPublished) idsDeletedBeforeScanPublish.add(workspaceId)

                    // Notify that workspace was deleted (this will cleanup tabs)
                    onWorkspaceDeleted?.invoke(workspaceId)

                    // If current workspace was deleted, reset
                    if (_currentWorkspace.value?.id == workspaceId) {
                        resetToDefault()
                    }
                }
            }
        }
    }

    /**
     * Rename a workspace
     */
    fun renameWorkspace(
        oldName: String,
        newName: String,
    ) {
        val workspace = _workspaces.value.find { it.name == oldName } ?: return
        renameWorkspaceById(workspace.id, newName)
    }

    /**
     * Rename the Space with [workspaceId].
     *
     * **A rename no longer moves a file.** The path comes from the id, so writing the renamed Space
     * to the same file IS the rename - where the name-derived path needed a write-then-delete pair
     * that left the old file behind whenever the write failed. It also means a legacy file keeps
     * its path under a new display name, which is what stops an upgrade renaming anything on disk.
     */
    fun renameWorkspaceById(
        workspaceId: String,
        newName: String,
    ) {
        scope.launch {
            mutations.withLock {
                // Resolved UNDER the lock, not at issue time: two renames onto one name used to
                // both inspect a registry in which neither had landed, both pass the taken check,
                // and both commit - two Spaces wearing one name. Serialized, the second admission
                // sees the first rename's row and refuses.
                val existing = _workspaces.value.find { it.id == workspaceId } ?: return@withLock
                // By ID: a Space merely CALLED "Codex" is renameable where the shipped Codex is not.
                if (!isUserOwnedSpace(workspaceId)) return@withLock
                val taken = _workspaces.value.any { it.id != workspaceId && it.name == newName }
                if (taken) {
                    logger.debug(
                        LogCategory.WORKSPACE,
                        "Workspace with name already exists",
                        mapOf("name" to newName),
                    )
                }
                // Nothing to do for a name another Space holds, an empty name, or the name it
                // already has.
                val nameIsNew = newName.isNotEmpty() && newName != existing.name
                if (taken || !nameIsNew) return@withLock

                val renamedWorkspace =
                    existing.copy(
                        name = newName,
                        timestamp = Clock.System.now().toEpochMilliseconds(),
                    )

                val fileName = fileNameFor(renamedWorkspace)
                val success =
                    withContext(Dispatchers.IO) {
                        fileManager.saveWorkspace(renamedWorkspace, fileName) != null
                    }

                if (success) {
                    loadedFileNames[workspaceId] = fileName
                    // Update state on Main thread
                    _workspaces.value =
                        _workspaces.value.map {
                            if (it.id == workspaceId) renamedWorkspace else it
                        }

                    // If current workspace was renamed, update it
                    if (_currentWorkspace.value?.id == workspaceId) {
                        _currentWorkspace.value = renamedWorkspace
                    }
                }
            }
        }
    }

    /**
     * Update current workspace with new layout
     */
    fun updateCurrentWorkspace(newWorkspace: LayoutWorkspace) {
        _currentWorkspace.value = newWorkspace
    }

    /**
     * Get the workspace directory path
     */
    fun getWorkspaceDirectory(): String = fileManager.getDefaultWorkspaceDirectory()
}

// Global instance
val workspaceManager = WorkspaceManager()
