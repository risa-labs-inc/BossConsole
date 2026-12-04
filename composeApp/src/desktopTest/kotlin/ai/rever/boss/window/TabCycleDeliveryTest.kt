package ai.rever.boss.window

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class TabCycleDeliveryTest {
    @Test
    fun `a full step buffer cannot drop or reorder cycle completions across windows`(): Unit =
        runBlocking {
            val firstWindow = "delivery-first"
            val secondWindow = "delivery-second"
            val gate = CompletableDeferred<Unit>()
            val drained = CompletableDeferred<Unit>()
            val secondCycleComplete = CompletableDeferred<Unit>()
            val events = mutableListOf<Pair<String, MenuActionsHandler.TabSwitchAction>>()
            val collector =
                launch(start = CoroutineStart.UNDISPATCHED) {
                    MenuActionsHandler.tabSwitchEvents.collect {
                        if (events.isEmpty()) gate.await()
                        events.add(it)
                        if (it == (firstWindow to COMMIT) && drained.isCompleted) secondCycleComplete.complete(Unit)
                        if (it == (secondWindow to MenuActionsHandler.TabSwitchAction.CANCEL)) drained.complete(Unit)
                    }
                }
            try {
                // Stop the collector on its first item, then overflow the ten-item step buffer.
                MenuActionsHandler.triggerNextTab(firstWindow)
                repeat(30) { MenuActionsHandler.triggerNextTab(firstWindow) }
                MenuActionsHandler.triggerCommitTabCycle(firstWindow)
                repeat(30) { MenuActionsHandler.triggerNextTab(secondWindow) }
                MenuActionsHandler.triggerCancelTabCycle(secondWindow)
                assertTrue(events.isEmpty())
                gate.complete(Unit)
                withTimeout(5_000) { drained.await() }
                val completions = events.filter { it.second in setOf(COMMIT, CANCEL) }
                assertEquals(listOf(firstWindow to COMMIT, secondWindow to CANCEL), completions)
                assertEquals(secondWindow to CANCEL, events.last())
                assertTrue(events.takeWhile { it.second != COMMIT }.all { it.first == firstWindow })
                // Once the stalled burst drains, an old completion must not leak into a new cycle.
                MenuActionsHandler.triggerNextTab(firstWindow)
                MenuActionsHandler.triggerCommitTabCycle(firstWindow)
                withTimeout(5_000) { secondCycleComplete.await() }
                assertEquals(
                    listOf(firstWindow to MenuActionsHandler.TabSwitchAction.NEXT, firstWindow to COMMIT),
                    events.takeLast(2),
                )
            } finally {
                gate.complete(Unit)
                collector.cancelAndJoin()
            }
        }

    private companion object {
        val COMMIT = MenuActionsHandler.TabSwitchAction.COMMIT
        val CANCEL = MenuActionsHandler.TabSwitchAction.CANCEL
    }
}
