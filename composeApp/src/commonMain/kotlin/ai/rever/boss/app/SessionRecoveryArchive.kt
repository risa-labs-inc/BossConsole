package ai.rever.boss.app

import ai.rever.boss.components.workspaces.LAST_SESSION_ID
import ai.rever.boss.components.workspaces.LAST_SESSION_SET_FILE
import ai.rever.boss.components.workspaces.LEGACY_LAST_SESSION_FILE
import ai.rever.boss.components.workspaces.WorkspaceFileManager
import ai.rever.boss.components.workspaces.WorkspaceFileManagerCommon
import ai.rever.boss.utils.logging.BossLogger
import ai.rever.boss.utils.logging.LogCategory
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardOpenOption.WRITE
import java.nio.file.attribute.PosixFilePermissions
import java.util.UUID

/** Preserve original bytes, including unknown fields, before resuming writes after an incomplete restore. */
internal class SessionRecoveryArchive(
    private val directory: Path = Path.of(WorkspaceFileManager().getDefaultWorkspaceDirectory()),
) {
    private val logger = BossLogger.forComponent("SessionRecoveryArchive")

    /** Null means the originals must remain protected. Never remove an original or an earlier archive. */
    @Suppress("TooGenericExceptionCaught")
    fun preserve(): String? =
        try {
            val root = directory.toRealPath()
            val sources =
                listOf(
                    LAST_SESSION_SET_FILE,
                    LEGACY_LAST_SESSION_FILE,
                    WorkspaceFileManagerCommon.fileNameForId(LAST_SESSION_ID),
                ).map(root::resolve).filter { Files.exists(it, NOFOLLOW_LINKS) }
            require(sources.isNotEmpty()) { "No original recovery files remain to preserve" }
            require(sources.all { Files.isRegularFile(it, NOFOLLOW_LINKS) }) { "Recovery source is not a regular file" }

            val archives = root.resolve("session-recovery")
            if (!Files.exists(archives, NOFOLLOW_LINKS)) createPrivateDirectory(archives)
            require(Files.isDirectory(archives, NOFOLLOW_LINKS)) { "Recovery archive location is not a directory" }
            val id = UUID.randomUUID().toString()
            val pending = archives.resolve("pending-$id")
            createPrivateDirectory(pending)
            for (source in sources) {
                val target = pending.resolve(source.fileName)
                Files.copy(source, target, NOFOLLOW_LINKS)
                require(Files.isRegularFile(target, NOFOLLOW_LINKS)) { "Recovery source changed during preservation" }
                if (Files.getFileStore(target).supportsFileAttributeView("posix")) {
                    Files.setPosixFilePermissions(target, PosixFilePermissions.fromString("rw-------"))
                }
                FileChannel.open(target, WRITE).use { it.force(true) }
                check(Files.mismatch(source, target) == -1L) { "Recovery source changed during preservation" }
            }
            val complete = archives.resolve("restore-$id")
            Files.move(pending, complete, ATOMIC_MOVE)
            complete.toString()
        } catch (e: Exception) {
            // Do not log document content or decoder messages. A partial archive remains for inspection.
            logger.warn(
                LogCategory.WORKSPACE,
                "Could not preserve the original session; recovery writes remain disabled",
                mapOf("failure" to e.javaClass.simpleName),
            )
            null
        }

    private fun createPrivateDirectory(path: Path) {
        if (Files.getFileStore(path.parent).supportsFileAttributeView("posix")) {
            Files.createDirectory(
                path,
                PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rwx------")),
            )
        } else {
            Files.createDirectory(path)
        }
    }
}
