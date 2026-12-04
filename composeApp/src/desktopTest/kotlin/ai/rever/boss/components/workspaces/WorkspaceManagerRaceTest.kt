package ai.rever.boss.components.workspaces

import ai.rever.boss.plugin.workspace.PanelConfig
import ai.rever.boss.plugin.workspace.SplitConfig
import ai.rever.boss.plugin.workspace.TabConfig
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * WorkspaceManager's mutation invariants, under concurrent issue.
 *
 * **The contract under test:** a mutation - save, import, rename or delete - commits its disk
 * file and its registry rows as ONE serialized step, so no two can interleave. Before the
 * serialization existed each mutation was a fire-and-forget coroutine doing its disk I/O on the
 * multi-threaded IO pool and updating the registry on its own afterwards, which meant a delete
 * issued alongside a save or rename of the same Space could leave the picker listing a Space
 * whose file was gone, or a file on disk no registry row pointed at - a "deleted" Space that
 * came back on the next launch, or a listed one that silently vanished. An import whose write
 * failed still listed itself. Two renames onto one name both passed the taken check before
 * either landed.
 *
 * Each test issues overlapping mutations back to back - the issuing itself is the race - then
 * waits for every queued mutation to finish and asserts invariants that must hold under EVERY
 * possible interleaving: exactly one row, exactly one file, the two always agreeing.
 *
 * A real [WorkspaceFileManager] on a scratch directory, because the defect lives in the seam
 * between writing and reading, not in either half alone. Main is pinned to an unconfined test
 * dispatcher so a launched mutation runs until its first suspension (the lock, or the IO hop)
 * right at issue time, which is what makes the interleaving adversarial rather than accidental.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class WorkspaceManagerRaceTest {
    private fun layout(vararg titles: String) =
        SplitConfig.SinglePanel(
            PanelConfig(id = "main", tabs = titles.map { TabConfig(type = "terminal", title = it) }),
        )

    private fun space(
        id: String,
        name: String,
    ) = LayoutWorkspace(id = id, name = name, description = "race", layout = layout("one"), timestamp = 1_000)

    /**
     * A manager on a scratch directory. Main is pinned BEFORE construction so the manager's own
     * scope uses it, and the constructor's initial scan is waited out before testing mutations.
     */
    private fun managerOn(directory: File): WorkspaceManager {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        val manager = WorkspaceManager(WorkspaceFileManager(directory.absolutePath))
        runBlocking { withTimeout(10_000) { manager.workspaces.first { it.isNotEmpty() } } }
        return manager
    }

    /**
     * Wait for every mutation issued so far to finish committing: the lock is FIFO, so taking
     * it means everything queued ahead of this point has completed its disk write AND its
     * registry update.
     */
    private fun settle(manager: WorkspaceManager) {
        runBlocking { withTimeout(10_000) { manager.mutations.withLock { } } }
    }

    private fun fileFor(
        directory: File,
        workspaceId: String,
    ) = File(directory, WorkspaceFileManagerCommon.fileNameForId(workspaceId))

    @Test
    fun `two saves of one Space land as one coherent record`() {
        val directory = Files.createTempDirectory("workspace-race").toFile()
        try {
            val manager = managerOn(directory)
            val alpha = space(LayoutWorkspace.generateId(), "Alpha")
            manager.registerWorkspace(alpha)
            manager.loadWorkspace(alpha)
            // The same Space saved twice back to back, the way a double click on Save does it.
            manager.saveCurrentWorkspace(name = "first")
            manager.saveCurrentWorkspace(name = "second")
            settle(manager)

            val row = manager.workspaces.value.single { it.id == alpha.id }
            assertEquals("second", row.name, "the later issued save must win")
            val record = fileFor(directory, alpha.id)
            assertTrue(record.isFile, "the row must have exactly one file behind it")
            assertEquals(row.name, WorkspaceSerializer.deserialize(record.readText()).name)
            assertEquals(
                0,
                directory.listFiles { file -> file.name.endsWith(".tmp") }?.size ?: 0,
                "no torn-write temp file may survive a save",
            )
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `a save racing a delete never leaves the registry and disk disagreeing`() {
        val directory = Files.createTempDirectory("workspace-race").toFile()
        try {
            val manager = managerOn(directory)
            val alpha = space(LayoutWorkspace.generateId(), "Alpha")
            manager.registerWorkspace(alpha)
            manager.loadWorkspace(alpha)
            manager.saveCurrentWorkspace()
            settle(manager) // the Space now exists as a file plus a row

            // Both issued while the other is still in flight: the adversarial window.
            manager.deleteWorkspaceById(alpha.id)
            manager.saveCurrentWorkspace(name = "Kept")
            settle(manager)

            val row = manager.workspaces.value.firstOrNull { it.id == alpha.id }
            val record = fileFor(directory, alpha.id)
            // Whichever mutation was admitted last wins, but BOTH halves of the outcome - the
            // row and the file - must agree on which one that is.
            assertEquals(
                row != null,
                record.isFile,
                "the registry lists the Space exactly when its file is on disk",
            )
            if (row != null) {
                assertEquals(row.name, WorkspaceSerializer.deserialize(record.readText()).name)
            } else {
                assertNull(manager.currentWorkspace.value?.takeIf { it.id == alpha.id })
            }
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `two renames onto one name leave exactly one Space with that name`() {
        val directory = Files.createTempDirectory("workspace-race").toFile()
        try {
            val manager = managerOn(directory)
            val alpha = space("race-alpha", "Alpha")
            val beta = space("race-beta", "Beta")
            manager.registerWorkspace(alpha)
            manager.loadWorkspace(alpha)
            manager.saveCurrentWorkspace()
            manager.registerWorkspace(beta)
            manager.loadWorkspace(beta)
            manager.saveCurrentWorkspace()
            settle(manager) // both exist as a file plus a row

            manager.renameWorkspaceById(alpha.id, "Shared")
            manager.renameWorkspaceById(beta.id, "Shared")
            settle(manager)

            val shared = manager.workspaces.value.filter { isUserOwnedSpace(it.id) && it.name == "Shared" }
            assertEquals(1, shared.size, "one name, one Space: the second rename must see the first")
            val winner = shared.single()
            val loserId = if (winner.id == alpha.id) beta.id else alpha.id
            val loser = manager.workspaces.value.single { it.id == loserId }
            assertEquals(if (loserId == alpha.id) "Alpha" else "Beta", loser.name)
            // Both halves of each rename agree: the winner's file carries its new name, the
            // refused one's carries the name it still has.
            assertEquals("Shared", WorkspaceSerializer.deserialize(fileFor(directory, winner.id).readText()).name)
            assertEquals(loser.name, WorkspaceSerializer.deserialize(fileFor(directory, loserId).readText()).name)
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `an import whose write fails leaves no registry row`() {
        val blocker = Files.createTempFile("workspace-race-blocker", ".json").toFile()
        try {
            // A REGULAR FILE where the workspace directory would be: every write into it fails.
            val manager = managerOn(blocker)
            val alpha = space(LayoutWorkspace.generateId(), "Imported")
            val imported = manager.importWorkspace(WorkspaceSerializer.serialize(alpha))
            assertNotNull(imported, "deserializing the Space is not what this test breaks")
            settle(manager)
            assertNull(
                manager.workspaces.value.firstOrNull { isUserOwnedSpace(it.id) && it.id == alpha.id },
                "a row must not list a Space whose file could not be written: it would silently " +
                    "vanish on the next launch",
            )
        } finally {
            Dispatchers.resetMain()
            blocker.deleteRecursively()
        }
    }

    /** Drive Main while waiting for real file IO, without depending on directory scan speed. */
    private fun settle(
        manager: WorkspaceManager,
        scheduler: TestCoroutineScheduler,
    ) {
        runBlocking {
            withTimeout(10_000) {
                val settled = async(start = CoroutineStart.UNDISPATCHED) { manager.mutations.withLock { } }
                while (!settled.isCompleted) {
                    scheduler.runCurrent()
                    delay(1)
                }
                settled.await()
            }
        }
    }

    @Test
    fun `startup saves wait for legacy filename discovery and cannot resurrect a deleted Space`() {
        val directory = Files.createTempDirectory("workspace-race").toFile()
        try {
            val alpha = space("race-startup-alpha", "Alpha")
            val legacyFile = File(directory, "Legacy_Alpha.json")
            legacyFile.writeText(WorkspaceSerializer.serialize(alpha))
            val scheduler = TestCoroutineScheduler()
            Dispatchers.setMain(StandardTestDispatcher(scheduler))
            val manager = WorkspaceManager(WorkspaceFileManager(directory.absolutePath))
            // Main cannot publish the scan until we drive its scheduler. Even if IO has already
            // finished, the constructor has acquired the lock before any mutation can start.
            assertTrue(manager.mutations.isLocked)
            assertTrue(manager.workspaces.value.isEmpty())
            manager.registerWorkspace(alpha)
            manager.loadWorkspace(alpha)
            manager.saveCurrentWorkspace(name = "Kept")
            val beta = space("race-startup-beta", "Beta")
            manager.registerWorkspace(beta)
            assertTrue(manager.workspaces.value.isEmpty(), "mutations must queue behind the seed")
            settle(manager, scheduler)

            assertEquals("Kept", manager.savedCopyOf(alpha.id)?.name)
            assertEquals("Kept", WorkspaceSerializer.deserialize(legacyFile.readText()).name)
            assertFalse(fileFor(directory, alpha.id).exists(), "startup must not create a duplicate canonical file")
            assertEquals(beta, manager.savedCopyOf(beta.id), "queued MCP registration must survive publication")

            manager.deleteWorkspaceById(alpha.id)
            settle(manager, scheduler)
            assertFalse(legacyFile.exists())
            val reloaded = WorkspaceManager(WorkspaceFileManager(directory.absolutePath))
            settle(reloaded, scheduler)
            assertNull(reloaded.savedCopyOf(alpha.id), "no leftover legacy file may resurrect the deleted Space")
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `startup import resolves its legacy destination after the seed publishes`() {
        val directory = Files.createTempDirectory("workspace-race").toFile()
        try {
            val alpha = space("race-import-alpha", "Alpha")
            val legacyFile = File(directory, "Legacy_Alpha.json")
            legacyFile.writeText(WorkspaceSerializer.serialize(alpha))
            val scheduler = TestCoroutineScheduler()
            Dispatchers.setMain(StandardTestDispatcher(scheduler))
            val manager = WorkspaceManager(WorkspaceFileManager(directory.absolutePath))
            assertTrue(manager.mutations.isLocked)
            val updated = alpha.copy(layout = layout("imported task"))
            assertNotNull(manager.importWorkspace(WorkspaceSerializer.serialize(updated)))
            settle(manager, scheduler)

            assertEquals(updated.layout, WorkspaceSerializer.deserialize(legacyFile.readText()).layout)
            assertFalse(fileFor(directory, alpha.id).exists(), "import must not leave an older legacy duplicate")
            assertEquals(updated.layout, manager.savedCopyOf(alpha.id)?.layout)
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `startup delete then recreate of the same identity survives registry publication`() {
        val directory = Files.createTempDirectory("workspace-race").toFile()
        try {
            val alpha = space("race-recreated-alpha", "Original")
            val legacyFile = File(directory, "Legacy_Alpha.json")
            legacyFile.writeText(WorkspaceSerializer.serialize(alpha))
            val scheduler = TestCoroutineScheduler()
            Dispatchers.setMain(StandardTestDispatcher(scheduler))
            val manager = WorkspaceManager(WorkspaceFileManager(directory.absolutePath))
            assertTrue(manager.mutations.isLocked)
            manager.deleteWorkspaceById(alpha.id)
            val recreated = alpha.copy(name = "Recreated", layout = layout("new task"))
            manager.registerWorkspace(recreated)
            manager.loadWorkspace(recreated)
            manager.saveCurrentWorkspace()
            settle(manager, scheduler)

            assertFalse(legacyFile.exists())
            val stored = WorkspaceSerializer.deserialize(fileFor(directory, alpha.id).readText())
            assertEquals("Recreated", stored.name)
            assertEquals(recreated.layout, stored.layout)
            assertEquals(stored, manager.savedCopyOf(alpha.id))
            val reloaded = WorkspaceManager(WorkspaceFileManager(directory.absolutePath))
            settle(reloaded, scheduler)
            assertEquals(stored, reloaded.savedCopyOf(alpha.id))
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `pending save cannot switch back from another Space`() {
        pendingSavePreservesNewerSelection(returnToOriginal = false)
    }

    @Test
    fun `pending save cannot replace edits after switching away and back`() {
        pendingSavePreservesNewerSelection(returnToOriginal = true)
    }

    private fun pendingSavePreservesNewerSelection(returnToOriginal: Boolean) {
        val directory = Files.createTempDirectory("workspace-save-selection").toFile()
        try {
            val manager = managerOn(directory)
            val alpha = space("selection-alpha", "Alpha")
            val beta = space("selection-beta", "Beta")
            manager.registerWorkspace(alpha)
            manager.registerWorkspace(beta)
            manager.loadWorkspace(alpha)
            runBlocking { manager.mutations.lock() }
            val expected = if (returnToOriginal) alpha.copy(layout = layout("new unsaved work")) else beta
            try {
                manager.saveCurrentWorkspace()
                manager.loadWorkspace(beta)
                if (returnToOriginal) manager.loadWorkspace(expected)
            } finally {
                manager.mutations.unlock()
            }
            settle(manager)
            assertEquals(expected, manager.currentWorkspace.value)
            assertEquals(alpha.layout, WorkspaceSerializer.deserialize(fileFor(directory, alpha.id).readText()).layout)
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `rename preserves unsaved live layout`() {
        val directory = Files.createTempDirectory("workspace-rename-live").toFile()
        try {
            val manager = managerOn(directory)
            val alpha = space("rename-live", "Alpha")
            manager.registerWorkspace(alpha)
            manager.loadWorkspace(alpha)
            manager.saveCurrentWorkspace()
            settle(manager)
            val edited = alpha.copy(layout = layout("new unsaved work"))
            manager.updateCurrentWorkspace(edited)
            manager.renameWorkspaceById(alpha.id, "Renamed")
            settle(manager)
            assertEquals(edited.copy(name = "Renamed"), manager.currentWorkspace.value)
            assertEquals(alpha.layout, WorkspaceSerializer.deserialize(fileFor(directory, alpha.id).readText()).layout)
        } finally {
            Dispatchers.resetMain()
            directory.deleteRecursively()
        }
    }

    @Test
    fun `awaited registration reports success only after the row is published`() =
        runBlocking {
            val directory = Files.createTempDirectory("workspace-register-await").toFile()
            try {
                val manager = managerOn(directory)
                val alpha = space("awaited-register", "Alpha")
                manager.mutations.lock()
                val registration = async(start = CoroutineStart.UNDISPATCHED) { manager.registerWorkspaceAwait(alpha) }
                try {
                    assertFalse(registration.isCompleted)
                    assertNull(manager.savedCopyOf(alpha.id))
                } finally {
                    manager.mutations.unlock()
                }
                assertEquals(alpha, withTimeout(10_000) { registration.await() })
                assertEquals(alpha, manager.savedCopyOf(alpha.id))
            } finally {
                Dispatchers.resetMain()
                directory.deleteRecursively()
            }
        }
}
