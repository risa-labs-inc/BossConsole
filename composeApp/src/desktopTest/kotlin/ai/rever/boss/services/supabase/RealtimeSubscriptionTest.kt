package ai.rever.boss.services.supabase

import io.github.jan.supabase.annotations.SupabaseInternal
import io.github.jan.supabase.createSupabaseClient
import io.github.jan.supabase.realtime.Realtime
import io.github.jan.supabase.realtime.RealtimeChannel
import io.github.jan.supabase.realtime.RealtimeMessage
import io.github.jan.supabase.realtime.RealtimeProtocolVersion
import io.github.jan.supabase.realtime.channel
import io.github.jan.supabase.realtime.realtime
import io.github.jan.supabase.realtime.websocket.RealtimeWebsocket
import io.github.jan.supabase.realtime.websocket.RealtimeWebsocketFactory
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.time.Duration.Companion.seconds

@OptIn(SupabaseInternal::class)
class RealtimeSubscriptionTest {
    @Test
    fun `disconnect during token lookup aborts the join and allows retry`(): Unit =
        runBlocking {
            val sockets = TestSockets()
            var firstAttempt = true
            val client =
                createSupabaseClient("https://realtime-test.invalid", "test-key") {
                    install(Realtime) {
                        websocketFactory = sockets
                        accessToken = {
                            // 3.8.0 read the cleared socket to generate the join ref after this callback.
                            if (firstAttempt) {
                                firstAttempt = false
                                realtime.disconnect()
                            }
                            null
                        }
                    }
                }
            try {
                withTimeout(5.seconds) {
                    val channel = client.channel("retry-test")
                    channel.subscribe()
                    assertEquals(RealtimeChannel.Status.UNSUBSCRIBED, channel.status.value)
                    assertEquals(0, sockets.sent)

                    channel.subscribe()
                    assertEquals(1, sockets.sent)
                }
            } finally {
                client.close()
            }
        }

    private class TestSockets : RealtimeWebsocketFactory {
        var sent = 0

        override suspend fun create(url: String): RealtimeWebsocket =
            object : RealtimeWebsocket {
                override val hasIncomingMessages = true

                override fun makeRef() = "1"

                override suspend fun receive(): Nothing = awaitCancellation()

                override suspend fun blockUntilDisconnect(): Nothing = awaitCancellation()

                override fun disconnect() = Unit

                override suspend fun send(data: ByteArray) = error("Unexpected binary frame")

                override suspend fun send(
                    message: RealtimeMessage,
                    vsn: RealtimeProtocolVersion,
                ) {
                    sent++
                }
            }
    }
}
