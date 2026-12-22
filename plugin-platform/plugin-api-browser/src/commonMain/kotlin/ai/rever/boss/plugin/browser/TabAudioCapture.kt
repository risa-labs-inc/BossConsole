package ai.rever.boss.plugin.browser

/**
 * The sound of one browser tab, being recorded for the plugin that opened it.
 *
 * Obtained from [BrowserService.startTabAudioCapture]. The host captures exactly the browser it
 * was asked for: never the microphone, another tab or the computer's own sound. While a capture is
 * active the host shows that it is recording and gives the user a way to stop it.
 *
 * Audio stays in memory. The host writes none of it to disk and logs none of it, and it forgets a
 * second as soon as [read] acknowledges it. What happens to the bytes after that is the plugin's
 * responsibility: tell the people being recorded first, send the audio only where they were told
 * it goes, and delete it when it has served its purpose.
 *
 * The capture ends by itself when the browser is disposed, the plugin is unloaded, the user stops
 * it, or nobody has called [read] for a minute. It does not end when the browser loads another
 * page. After the user stopped it, that browser cannot be recorded again.
 *
 * So that a page nobody has clicked is allowed to play its sound, the host may give it the
 * equivalent of one harmless key press.
 */
interface TabAudioCapture {
    /** False once the capture has ended, for whatever reason. It never becomes true again. */
    val isActive: Boolean

    /**
     * The complete seconds after [afterSecond], oldest first, and forgets every second up to and
     * including it. Pass -1 on the first call and the last [TabAudioBlock.second] received after
     * that. One call returns a limited number of blocks, so call again until it returns none.
     *
     * [finish] stops listening and also makes the second being filled available, padded with
     * silence. Seconds not yet read stay readable until [close].
     *
     * Reading too slowly loses the oldest seconds rather than growing without bound: a jump in
     * [TabAudioBlock.second] is a gap in the recording.
     *
     * @return null when the capture has ended and nothing more can be read
     */
    suspend fun read(
        afterSecond: Int,
        finish: Boolean = false,
    ): TabAudioChunk?

    /** Stops listening and drops everything not read yet. Safe to call twice, from any thread. */
    fun close()
}

/**
 * What one [TabAudioCapture.read] returned.
 *
 * @property startedAtEpochMs when second 0 began, by the host's clock
 * @property tracks how many audio tracks are being recorded: 1 while the tab can be heard, else 0
 * @property blocks consecutive seconds, oldest first
 */
class TabAudioChunk(
    val startedAtEpochMs: Long,
    val tracks: Int,
    val blocks: List<TabAudioBlock>,
) {
    /** Sizes only: a chunk that reaches a log must not carry anybody's voice with it. */
    override fun toString(): String = "TabAudioChunk(blocks=${blocks.size})"
}

/**
 * One second of sound.
 *
 * @property second which second of the capture this is, counted from 0
 * @property pcm signed 16-bit little-endian mono PCM at [TAB_AUDIO_SAMPLE_RATE], or empty when the
 *   whole second was silent
 */
class TabAudioBlock(
    val second: Int,
    val pcm: ByteArray,
) {
    /** Sizes only, for the reason [TabAudioChunk.toString] gives. */
    override fun toString(): String = "TabAudioBlock(second=$second, bytes=${pcm.size})"
}

/** Samples per second of [TabAudioBlock.pcm]. */
const val TAB_AUDIO_SAMPLE_RATE: Int = 16_000
