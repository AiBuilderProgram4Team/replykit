package app.replykit.android

import android.graphics.Bitmap
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID

internal object SnapshotWorkspace {
    sealed interface State {
        data object Idle : State
        data class Loading(val id: UUID, val capture: Boolean) : State
        data class Preview(val id: UUID, val image: Bitmap) : State
        data class Recognizing(val id: UUID) : State
        data class Transcript(val id: UUID, val text: String) : State
        data class Failure(val reason: Int) : State
    }

    private val handler = Handler(Looper.getMainLooper())
    private val pending = MutableStateFlow<State>(State.Idle)
    private var expiresAt: Long? = null
    val state = pending.asStateFlow()
    private val expire = Runnable { clear() }

    fun begin(capture: Boolean): UUID {
        clear()
        return UUID.randomUUID().also { pending.value = State.Loading(it, capture) }
    }

    fun isWaiting(id: UUID) = (pending.value as? State.Loading)?.id == id

    fun preview(id: UUID, bitmap: Bitmap) {
        if (!isWaiting(id)) return
        expiresAt = SystemClock.elapsedRealtime() + 120_000
        pending.value = State.Preview(id, bitmap)
        handler.postDelayed(expire, 120_000)
    }

    fun failure(id: UUID, reason: Int) {
        if (isWaiting(id)) pending.value = State.Failure(reason)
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
        pending.value = if (text.isBlank()) State.Failure(R.string.no_text) else State.Transcript(id, text)
    }

    fun isCurrentTranscript(id: UUID): Boolean {
        expireIfNeeded()
        return (pending.value as? State.Transcript)?.id == id
    }

    fun expireIfNeeded() {
        if (expiresAt?.let { SystemClock.elapsedRealtime() >= it } == true) clear()
    }

    fun clear() {
        handler.removeCallbacks(expire)
        expiresAt = null
        pending.value = State.Idle
    }
}
