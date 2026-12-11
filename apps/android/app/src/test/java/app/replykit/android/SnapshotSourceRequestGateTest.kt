package app.replykit.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SnapshotSourceRequestGateTest {
    @Test fun eachNewPromptSupersedesAnOlderOneWithoutConsumingTheNewTicket() {
        val gate = SourceRequestGate(lifetimeMillis = 120_000)
        val previous = gate.prepare(now = 10)
        val current = gate.prepare(now = 10)

        assertFalse(gate.claim(previous, now = 11))
        assertTrue(gate.claim(current, now = 11))
        assertFalse(gate.claim(current, now = 12))
    }

    @Test fun replacementOrClearRejectsAResultEvenBeforeThePromptExpires() {
        val gate = SourceRequestGate(lifetimeMillis = 120_000)
        val pending = gate.prepare(now = 10)
        gate.clear()

        assertFalse(gate.claim(pending, now = 12))
        assertTrue(gate.claim(gate.prepare(now = 13), now = 14))
    }

    @Test fun aNewPromptKeepsItsOwnDeadlineAfterThePreviousOneExpires() {
        val gate = SourceRequestGate(lifetimeMillis = 120_000)
        val previous = gate.prepare(now = 10)
        val next = gate.prepare(now = 115_000)

        assertFalse(gate.claim(previous, now = 126_000))
        assertTrue(gate.claim(next, now = 126_000))
    }

    @Test fun aLateApprovalCannotStartCaptureAfterTheDeadline() {
        val gate = SourceRequestGate(lifetimeMillis = 120_000)
        assertTrue(gate.claim(gate.prepare(now = 10), now = 120_009))
        assertFalse(gate.claim(gate.prepare(now = 20), now = 120_020))
    }
}
