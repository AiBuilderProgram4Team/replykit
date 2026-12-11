package app.replykit.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

class AndroidBoundaryTest {
    @Test fun captureAcceptsExactlyOneFrameWithinTheAuthorizedWindow() {
        val capture = SnapshotGate(readyAt = 300, deadline = 900)
        assertFalse(capture.claimFrame(299))
        assertTrue(capture.claimFrame(300))
        assertFalse(capture.claimFrame(301))
    }

    @Test fun revocationAndDeadlinePreventCapture() {
        val revoked = SnapshotGate(300, 900)
        revoked.revoke()
        assertFalse(revoked.claimFrame(400))
        assertFalse(SnapshotGate(300, 900).claimFrame(900))
    }

    @Test fun confirmationPreservesOnlyValidBoundedText() {
        assertEquals("三點？\n在大門。", ConfirmedExcerpt.from(" 三點？\n在大門。 ")?.text)
        assertNull(ConfirmedExcerpt.from("x\u0000y"))
        assertNull(ConfirmedExcerpt.from(" \n "))
        assertNull(ConfirmedExcerpt.from("測".repeat(683)))
        assertEquals("測".repeat(682), ConfirmedExcerpt.from("測".repeat(682))?.text)
    }

    @Test fun singleLineEnterDoesNotDispatchToTheHost() {
        assertEquals(null, KeyboardEntry.newLine(multiline = false))
        assertEquals("\n", KeyboardEntry.newLine(multiline = true))
    }

    @Test fun rgbaRowsMayOmitThePaddingAfterTheLastPixel() {
        val buffer = ByteBuffer.wrap(ByteArray(20) { it.toByte() })
        val packed = FrameRows.pack(buffer, width = 2, height = 2, stride = 12, pixelStride = 4)
        val bytes = ByteArray(16)
        packed?.get(bytes)
        assertEquals((0..7).toList() + (12..19).toList(), bytes.map { it.toInt() })
        assertNull(FrameRows.pack(ByteBuffer.allocate(19), width = 2, height = 2, stride = 12, pixelStride = 4))
    }
}
