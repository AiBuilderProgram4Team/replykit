package app.replykit.android

import android.graphics.Bitmap
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID

internal object SnapshotWorkspace {
    enum class TranscriptSource { SCREENSHOT, MANUAL }

    sealed interface State {
        data object Idle : State
        data class Loading(val id: UUID, val capture: Boolean) : State
        data class Preview(val id: UUID, val image: Bitmap) : State
        data class Recognizing(val id: UUID) : State
        data class Transcript(
            val id: UUID,
            val text: String,
            val source: TranscriptSource,
            val revision: Long = 0,
            val confirmed: Boolean = false,
        ) : State {
            fun edit(value: String): Transcript {
                val updated = value.take(16_384)
                return if (updated == text) this else copy(text = updated, revision = revision + 1, confirmed = false)
            }

            fun approve(expectedRevision: Long): Transcript? =
                if (revision == expectedRevision && ConfirmedExcerpt.from(text) != null) copy(confirmed = true) else null

            fun canCopy(expectedRevision: Long): Boolean = confirmed && revision == expectedRevision
        }
        data class Failure(val reason: Int) : State
    }

    private const val LIFETIME_MILLIS = 120_000L
    private val sourceRequests = SourceRequestGate(LIFETIME_MILLIS)
    private val handler = Handler(Looper.getMainLooper())
    private val pending = MutableStateFlow<State>(State.Idle)
    private var expiresAt: Long? = null
    val state = pending.asStateFlow()
    private val expire = Runnable { clearContent() }

    fun prepareSourceRequest(): SourceRequestGate.Ticket {
        expireIfNeeded()
        return sourceRequests.prepare(SystemClock.elapsedRealtime())
    }

    fun claimSourceRequest(ticket: SourceRequestGate.Ticket): Boolean {
        expireIfNeeded()
        return sourceRequests.claim(ticket, SystemClock.elapsedRealtime())
    }

    fun begin(capture: Boolean): UUID {
        clear()
        return UUID.randomUUID().also { pending.value = State.Loading(it, capture) }
    }

    fun isWaiting(id: UUID) = (pending.value as? State.Loading)?.id == id

    fun preview(id: UUID, bitmap: Bitmap) {
        if (!isWaiting(id)) return
        startExpiry()
        pending.value = State.Preview(id, bitmap)
    }

    fun beginManualText(text: String = "") {
        clear()
        startExpiry()
        pending.value = State.Transcript(UUID.randomUUID(), text, TranscriptSource.MANUAL)
    }

    private fun startExpiry() {
        expiresAt = SystemClock.elapsedRealtime() + LIFETIME_MILLIS
        handler.postDelayed(expire, LIFETIME_MILLIS)
    }

    fun failure(id: UUID, reason: Int) {
        if (isWaiting(id)) pending.value = State.Failure(reason)
    }

    fun captureDenied() {
        when (pending.value) {
            State.Idle, is State.Failure -> pending.value = State.Failure(R.string.capture_denied)
            else -> Unit
        }
    }

    fun recognize(preview: State.Preview): Boolean {
        expireIfNeeded()
        if ((pending.value as? State.Preview)?.id != preview.id) return false
        pending.value = State.Recognizing(preview.id)
        return true
    }

    fun recognitionResult(id: UUID, text: String) {
        expireIfNeeded()
        if ((pending.value as? State.Recognizing)?.id != id) return
        pending.value = if (text.isBlank()) State.Failure(R.string.no_text)
            else State.Transcript(id, text, TranscriptSource.SCREENSHOT)
    }

    fun editTranscript(id: UUID, text: String) {
        val transcript = currentTranscript(id) ?: return
        pending.value = transcript.edit(text)
    }

    fun confirmTranscript(id: UUID, revision: Long): Boolean {
        val approved = currentTranscript(id)?.approve(revision) ?: return false
        pending.value = approved
        return true
    }

    fun canCopyTranscript(id: UUID, revision: Long): Boolean =
        currentTranscript(id)?.canCopy(revision) == true

    private fun currentTranscript(id: UUID): State.Transcript? {
        expireIfNeeded()
        return (pending.value as? State.Transcript)?.takeIf { it.id == id }
    }

    fun expireIfNeeded() {
        if (expiresAt?.let { SystemClock.elapsedRealtime() >= it } == true) clearContent()
    }

    fun clear() {
        sourceRequests.clear()
        clearContent()
    }

    private fun clearContent() {
        handler.removeCallbacks(expire)
        expiresAt = null
        pending.value = State.Idle
    }
}
