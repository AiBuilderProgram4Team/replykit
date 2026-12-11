package app.replykit.android

import java.nio.ByteBuffer

internal class SnapshotGate(private val readyAt: Long, private val deadline: Long) {
    private var available = true

    fun claimFrame(now: Long): Boolean {
        if (!available || now < readyAt || now >= deadline) return false
        available = false
        return true
    }

    fun revoke() { available = false }
}

internal class SourceRequestGate(private val lifetimeMillis: Long) {
    class Ticket internal constructor(val startedAt: Long, val expiresAt: Long)

    private var pending: Ticket? = null

    fun prepare(now: Long): Ticket = Ticket(now, now + lifetimeMillis).also { pending = it }

    fun claim(ticket: Ticket, now: Long): Boolean {
        if (pending !== ticket) return false
        pending = null
        return now in ticket.startedAt until ticket.expiresAt
    }

    fun clear() { pending = null }
}

internal class ConfirmedExcerpt private constructor(val text: String) {
    companion object {
        const val MAX_UTF8_BYTES = 2_048

        fun from(value: String): ConfirmedExcerpt? {
            val text = value.trim()
            if (text.isEmpty() || text.toByteArray().size > MAX_UTF8_BYTES ||
                text.any { it.isISOControl() && it !in "\n\r\t" }
            ) return null
            return ConfirmedExcerpt(text)
        }
    }
}

internal object KeyboardEntry {
    fun newLine(multiline: Boolean): String? = if (multiline) "\n" else null
}

internal object FrameRows {
    fun pack(source: ByteBuffer, width: Int, height: Int, stride: Int, pixelStride: Int): ByteBuffer? {
        if (width !in 1..1440 || height !in 1..1440 || pixelStride != 4) return null
        val pixelsPerRow = width * pixelStride
        if (stride < pixelsPerRow || (height - 1L) * stride + pixelsPerRow > source.remaining()) return null
        val input = source.slice()
        val packed = ByteBuffer.allocateDirect(pixelsPerRow * height)
        for (row in 0 until height) {
            val start = row * stride
            input.limit(start + pixelsPerRow)
            input.position(start)
            packed.put(input)
        }
        packed.flip()
        return packed
    }
}
