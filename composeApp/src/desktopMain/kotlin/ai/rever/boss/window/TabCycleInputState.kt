package ai.rever.boss.window

import java.awt.event.KeyEvent

/** Physical modifier ownership for the MRU preview. Accessed only on the AWT event thread. */
internal class TabCycleInputState {
    var windowId: String? = null
        private set
    private var modifierKeyCode = -1

    fun arm(
        windowId: String,
        modifierKeyCode: Int,
    ) {
        this.windowId = windowId
        this.modifierKeyCode = modifierKeyCode
    }

    /** Returns true only when Escape belongs to the held cycle and must be consumed. */
    fun onKeyPressed(
        event: KeyEvent,
        eventWindowId: String?,
    ): Boolean =
        when {
            event.id != KeyEvent.KEY_PRESSED -> {
                false
            }

            event.keyCode == KeyEvent.VK_ESCAPE && eventWindowId != null -> {
                val ownedCycle = windowId == eventWindowId
                if (ownedCycle) clear()
                // Clear a HUD even if a delayed UI collector has not yet handled its release.
                // An ordinary Escape still reaches the focused component when no cycle is held.
                MenuActionsHandler.triggerCancelTabCycle(eventWindowId)
                ownedCycle
            }

            else -> {
                if (windowId != null && !modifierDown(event)) {
                    // A native component may lose key-up. The next key's fresh modifier mask ends
                    // that hold without swallowing the character the user is now typing.
                    finish()
                }
                false
            }
        }

    fun onModifierReleased(keyCode: Int) {
        if (keyCode == modifierKeyCode) finish()
    }

    fun finish() {
        val owner = windowId
        clear()
        if (owner != null) MenuActionsHandler.triggerCommitTabCycle(owner)
    }

    private fun clear() {
        modifierKeyCode = -1
        windowId = null
    }

    private fun modifierDown(event: KeyEvent): Boolean =
        when (modifierKeyCode) {
            KeyEvent.VK_META -> event.isMetaDown
            KeyEvent.VK_CONTROL -> event.isControlDown
            else -> false
        }
}
