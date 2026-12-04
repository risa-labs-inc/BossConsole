package ai.rever.boss.plugin.browser

import com.teamdev.jxbrowser.engine.UserDataDirectoryAlreadyInUseException
import java.net.InetAddress
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path

internal class BrowserProfileInUseException(
    cause: Throwable,
) : IllegalStateException(
        "Your browser profile is still in use. BOSS has kept your existing browser profile. " +
            "Close the other BOSS browser process, wait for it to finish, then choose Retry Engine.",
        cause,
    )

/** A profile lock must never turn persistent browsing into an unannounced disposable session. */
internal object BrowserProfileRecovery {
    fun <T> open(
        profile: Path,
        recoverLock: (Path) -> Boolean = ::removeStaleLock,
        create: (Path) -> T,
    ): T {
        Files.createDirectories(profile)
        try {
            return create(profile)
        } catch (locked: UserDataDirectoryAlreadyInUseException) {
            if (!recoverLock(profile)) throw BrowserProfileInUseException(locked)
        }

        return try {
            create(profile)
        } catch (locked: UserDataDirectoryAlreadyInUseException) {
            throw BrowserProfileInUseException(locked)
        }
    }

    fun removeStaleLock(profile: Path): Boolean =
        runCatching {
            removeStaleLock(profile, InetAddress.getLocalHost().hostName) { pid ->
                ProcessHandle.of(pid).map(ProcessHandle::isAlive).orElse(false)
            }
        }.getOrDefault(false)

    /**
     * Chromium owns regular locks and locks from unknown machines. Age and executable names
     * do not prove a lock is stale. In particular a live native Chromium owner is not Java.
     * Symlink targets are inspected, never followed; only singleton artifacts are removed.
     */
    internal fun removeStaleLock(
        profile: Path,
        hostName: String,
        isAlive: (Long) -> Boolean,
    ): Boolean =
        runCatching {
            if (!Files.isDirectory(profile, NOFOLLOW_LINKS)) return@runCatching false
            val lock = profile.resolve("SingletonLock")
            if (!Files.isSymbolicLink(lock)) return@runCatching false
            val target = Files.readSymbolicLink(lock)
            val owner = target.toString()
            if (target.nameCount != 1 || target.isAbsolute || owner.substringBeforeLast('-') != hostName) {
                return@runCatching false
            }
            val pid = owner.substringAfterLast('-').toLongOrNull() ?: return@runCatching false
            if (pid <= 0 || isAlive(pid)) return@runCatching false

            for (name in listOf("SingletonSocket", "SingletonCookie", "SingletonLock")) {
                // A lock replaced during inspection belongs to a new owner. Leave it alone.
                if (!Files.isSymbolicLink(lock) || Files.readSymbolicLink(lock) != target || isAlive(pid)) {
                    return@runCatching false
                }
                Files.deleteIfExists(profile.resolve(name))
            }
            true
        }.getOrDefault(false)
}
