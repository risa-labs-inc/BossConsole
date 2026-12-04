package ai.rever.boss.plugin.browser

import com.teamdev.jxbrowser.engine.UserDataDirectoryAlreadyInUseException
import org.junit.jupiter.api.Assumptions.assumeTrue
import org.junit.jupiter.api.io.TempDir
import java.nio.file.Files
import java.nio.file.Path
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertSame
import kotlin.test.assertTrue

class BrowserProfileRecoveryTest {
    @TempDir
    lateinit var root: Path

    @Test
    fun `locked profile reports recovery without opening a fresh profile`() {
        val profile = profile("browser-profile-work")
        val attempts = mutableListOf<Path>()
        val error =
            assertFailsWith<BrowserProfileInUseException> {
                BrowserProfileRecovery.open(profile, recoverLock = { false }) {
                    attempts.add(it)
                    throw UserDataDirectoryAlreadyInUseException(it)
                }
            }
        assertEquals(listOf(profile), attempts)
        assertTrue(error.message.orEmpty().contains("Retry Engine"))
        assertEquals("saved session", Files.readString(profile.resolve("session")))
        assertEquals(1L, Files.list(root).use { it.count() })
    }

    @Test
    fun `recovered lock retries the original profile and preserves sibling recovery data`() {
        val profile = profile("browser-profile-work")
        val legacy = profile("browser-profile-1234567890123")
        val attempts = mutableListOf<Path>()
        val result =
            BrowserProfileRecovery.open(profile, recoverLock = { true }) {
                attempts.add(it)
                if (attempts.size == 1) throw UserDataDirectoryAlreadyInUseException(it)
                "engine"
            }
        assertEquals("engine", result)
        assertEquals(listOf(profile, profile), attempts)
        assertEquals("saved session", Files.readString(legacy.resolve("session")))
        assertEquals("saved session", Files.readString(profile.resolve("session")))
    }

    @Test
    fun `retry that remains locked stops without another profile or unbounded retries`() {
        val profile = profile("browser-profile")
        var attempts = 0
        assertFailsWith<BrowserProfileInUseException> {
            BrowserProfileRecovery.open(profile, recoverLock = { true }) {
                attempts++
                throw UserDataDirectoryAlreadyInUseException(it)
            }
        }
        assertEquals(2, attempts)
        assertEquals(1L, Files.list(root).use { it.count() })
    }

    @Test
    fun `non-lock failures are propagated without deleting or changing profiles`() {
        val profile = profile("browser-profile")
        val failure = IllegalArgumentException("synthetic engine failure")
        val actual =
            assertFailsWith<IllegalArgumentException> {
                BrowserProfileRecovery.open(profile, recoverLock = { error("not a lock failure") }) { throw failure }
            }
        assertSame(failure, actual)
        assertEquals("saved session", Files.readString(profile.resolve("session")))
    }

    @Test
    fun `dangling singleton symlink with dead same-host owner can recover`() {
        val profile = profile("browser-profile")
        symlink(profile.resolve("SingletonLock"), Path.of("test-host-123"))
        Files.writeString(profile.resolve("SingletonCookie"), "synthetic")
        val outside = Files.writeString(root.resolve("outside"), "untouched")
        symlink(profile.resolve("SingletonSocket"), outside)

        assertTrue(BrowserProfileRecovery.removeStaleLock(profile, "test-host") { false })
        assertFalse(Files.isSymbolicLink(profile.resolve("SingletonLock")))
        assertFalse(Files.exists(profile.resolve("SingletonCookie")))
        assertEquals("untouched", Files.readString(outside))
        assertEquals("saved session", Files.readString(profile.resolve("session")))
    }

    @Test
    fun `live native owner is preserved regardless of executable name`() {
        val profile = profile("browser-profile")
        symlink(profile.resolve("SingletonLock"), Path.of("test-host-123"))
        assertFalse(BrowserProfileRecovery.removeStaleLock(profile, "test-host") { true })
        assertTrue(Files.isSymbolicLink(profile.resolve("SingletonLock")))
    }

    @Test
    fun `unknown and foreign owners are never inferred stale`() {
        for ((index, target) in listOf("foreign-host-123", "test-host-invalid", "test-host-0").withIndex()) {
            val profile = profile("browser-profile-$index")
            symlink(profile.resolve("SingletonLock"), Path.of(target))
            assertFalse(BrowserProfileRecovery.removeStaleLock(profile, "test-host") { false })
            assertTrue(Files.isSymbolicLink(profile.resolve("SingletonLock")))
        }
    }

    @Test
    fun `regular locks are not inferred stale from age`() {
        val profile = profile("browser-profile-regular")
        val lock = Files.writeString(profile.resolve("SingletonLock"), "unowned")
        lock.toFile().setLastModified(1)
        assertFalse(BrowserProfileRecovery.removeStaleLock(profile, "test-host") { false })
        assertEquals("unowned", Files.readString(lock))
    }

    @Test
    fun `uncertain process inspection keeps locks and sessions intact`() {
        val profile = profile("browser-profile")
        symlink(profile.resolve("SingletonLock"), Path.of("test-host-123"))
        assertFalse(BrowserProfileRecovery.removeStaleLock(profile, "test-host") { throw SecurityException() })
        assertTrue(Files.isSymbolicLink(profile.resolve("SingletonLock")))
        assertEquals("saved session", Files.readString(profile.resolve("session")))
    }

    @Test
    fun `owner changing during inspection preserves replacement lock`() {
        val profile = profile("browser-profile")
        val lock = profile.resolve("SingletonLock")
        symlink(lock, Path.of("test-host-123"))
        var inspections = 0
        assertFalse(
            BrowserProfileRecovery.removeStaleLock(profile, "test-host") {
                if (++inspections == 1) {
                    Files.delete(lock)
                    Files.createSymbolicLink(lock, Path.of("test-host-456"))
                }
                false
            },
        )
        assertEquals(Path.of("test-host-456"), Files.readSymbolicLink(lock))
    }

    private fun profile(name: String): Path =
        Files.createDirectory(root.resolve(name)).also { Files.writeString(it.resolve("session"), "saved session") }

    private fun symlink(
        link: Path,
        target: Path,
    ) {
        val failure = runCatching { Files.createSymbolicLink(link, target) }.exceptionOrNull()
        assumeTrue(failure == null, "Symbolic links unavailable on this host")
    }
}
