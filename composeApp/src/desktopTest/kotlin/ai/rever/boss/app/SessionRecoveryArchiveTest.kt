package ai.rever.boss.app

import ai.rever.boss.components.workspaces.LAST_SESSION_SET_FILE
import ai.rever.boss.components.workspaces.LEGACY_LAST_SESSION_FILE
import ai.rever.boss.components.workspaces.LastSessionSet
import ai.rever.boss.components.workspaces.LayoutWorkspace
import ai.rever.boss.plugin.workspace.PanelConfig
import ai.rever.boss.plugin.workspace.SplitConfig
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.nio.file.Files
import java.nio.file.Path
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SessionRecoveryArchiveTest {
    @TempDir
    lateinit var directory: Path

    private val original = """{"spaces":[{"unknownFutureField":"keep exactly"}]}"""

    private fun seed() {
        Files.writeString(directory.resolve(LAST_SESSION_SET_FILE), original)
        Files.writeString(directory.resolve(LEGACY_LAST_SESSION_FILE), "unparseable but recoverable original")
        Files.writeString(directory.resolve("last-session.json"), "new spelling original")
    }

    @Test
    fun `original bytes survive new checkpoints and process exit after a refused restore`() {
        seed()
        val fresh =
            LayoutWorkspace(
                id = "new",
                name = "new",
                description = "synthetic",
                layout = SplitConfig.SinglePanel(PanelConfig("p", emptyList())),
            )
        var archive: String? = null

        fun write(
            name: String,
            contents: String,
        ): Boolean {
            Files.writeString(directory.resolve(name), contents)
            return true
        }
        val coordinator =
            LastSessionCoordinator(
                save = { write(LEGACY_LAST_SESSION_FILE, "new at exit") },
                saveSet = { write(LAST_SESSION_SET_FILE, "new set") },
                saveRecord = { write(LEGACY_LAST_SESSION_FILE, "new during session") },
            )
        coordinator.register("primary", true, canSave = { archive != null }) { fresh }
        assertFalse(coordinator.writeInSession("primary", fresh, null))

        archive = SessionRecoveryArchive(directory).preserve()
        val preserved = Path.of(assertNotNull(archive))
        assertEquals(original, Files.readString(preserved.resolve(LAST_SESSION_SET_FILE)))
        assertTrue(coordinator.writeInSession("primary", fresh, LastSessionSet("new", listOf(fresh))))
        assertEquals("new set", Files.readString(directory.resolve(LAST_SESSION_SET_FILE)))
        assertTrue(coordinator.saveOnProcessExit())
        assertEquals("new at exit", Files.readString(directory.resolve(LEGACY_LAST_SESSION_FILE)))
        assertEquals(original, Files.readString(preserved.resolve(LAST_SESSION_SET_FILE)))
        assertEquals(
            "unparseable but recoverable original",
            Files.readString(preserved.resolve(LEGACY_LAST_SESSION_FILE)),
        )
        assertEquals("new spelling original", Files.readString(preserved.resolve("last-session.json")))
    }

    @Test
    fun `failure to archive never authorizes overwriting original records`() {
        seed()
        Files.writeString(directory.resolve("session-recovery"), "obstructing file")
        val archive = SessionRecoveryArchive(directory).preserve()
        assertNull(archive)
        val coordinator = LastSessionCoordinator(save = { error("must not overwrite") })
        coordinator.register("primary", true, canSave = { archive != null }) {
            LayoutWorkspace(
                id = "new",
                name = "new",
                description = "synthetic",
                layout = SplitConfig.SinglePanel(PanelConfig("p", emptyList())),
            )
        }
        assertFalse(coordinator.saveOnProcessExit())
        assertFalse(coordinator.onWindowDisposed("primary"))
        assertEquals(original, Files.readString(directory.resolve(LAST_SESSION_SET_FILE)))
    }

    @Test
    fun `repeated refusals create separate archives rather than replacing an earlier original`() {
        seed()
        val first = Path.of(assertNotNull(SessionRecoveryArchive(directory).preserve()))
        Files.writeString(directory.resolve(LAST_SESSION_SET_FILE), "later refused session")
        val second = Path.of(assertNotNull(SessionRecoveryArchive(directory).preserve()))
        assertNotEquals(first, second)
        assertEquals(original, Files.readString(first.resolve(LAST_SESSION_SET_FILE)))
        assertEquals("later refused session", Files.readString(second.resolve(LAST_SESSION_SET_FILE)))
    }

    @Test
    fun `a non-regular recovery source is refused without modifying other originals`() {
        seed()
        Files.delete(directory.resolve(LAST_SESSION_SET_FILE))
        Files.createDirectory(directory.resolve(LAST_SESSION_SET_FILE))
        assertNull(SessionRecoveryArchive(directory).preserve())
        assertEquals(
            "unparseable but recoverable original",
            Files.readString(directory.resolve(LEGACY_LAST_SESSION_FILE)),
        )
    }
}
