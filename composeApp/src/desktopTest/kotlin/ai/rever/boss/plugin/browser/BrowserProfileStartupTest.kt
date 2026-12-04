package ai.rever.boss.plugin.browser

import ai.rever.boss.plugin.pathutils.BossDirectories
import java.nio.file.Files
import java.nio.file.Path
import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class BrowserProfileStartupTest {
    @Test
    fun `startup preserves selected named and old recovery profiles`() {
        // The composeApp Test task must isolate singleton settings and all filesystem access.
        check(System.getProperty("user.home").contains("test-home"))
        val root = BossDirectories.rootDir.toPath()
        check(root.toAbsolutePath().startsWith(Path.of(System.getProperty("user.home")).toAbsolutePath()))
        Files.createDirectories(root)
        val names = listOf("browser-profile-test-${UUID.randomUUID()}", "browser-profile-${System.nanoTime()}")
        val profiles = names.map { Files.createDirectory(root.resolve(it)) }
        val previousProfile = BrowserSettings.currentProfile
        val done = FluckEngine.javaClass.getDeclaredField("proactiveCleanupDone").apply { isAccessible = true }
        val previousDone = done.getBoolean(FluckEngine)
        try {
            profiles.forEach {
                Files.writeString(it.resolve("synthetic-session"), "preserve")
                assertTrue(it.toFile().setLastModified(1))
            }
            BrowserSettings.availableProfiles.add(names.first())
            BrowserSettings.currentProfile = names.first()
            done.setBoolean(FluckEngine, false)
            FluckEngine.proactiveCleanupOnStartup()
            profiles.forEach { assertEquals("preserve", Files.readString(it.resolve("synthetic-session"))) }
        } finally {
            BrowserSettings.currentProfile = previousProfile
            BrowserSettings.availableProfiles.remove(names.first())
            done.setBoolean(FluckEngine, previousDone)
            profiles.forEach { it.toFile().deleteRecursively() }
        }
    }
}
