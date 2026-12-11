package app.replykit.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

class TranscriptDraftRevisionTest {
    private fun transcript(text: String) =
        SnapshotWorkspace.State.Transcript(UUID.randomUUID(), text, SnapshotWorkspace.TranscriptSource.MANUAL)

    @Test fun confirmingAndCopyingRequireTheSameContentRevisionEvenIfTheWordsComeBack() {
        val original = transcript("Original words")
        val confirmed = checkNotNull(original.approve(original.revision))
        assertTrue(confirmed.canCopy(original.revision))

        val draft = confirmed.edit("An unsaved edit").edit("Original words")
        assertEquals(original.id, draft.id)
        assertEquals(original.text, draft.text)
        assertFalse(draft.canCopy(original.revision))
        assertNull(draft.approve(original.revision))
        assertTrue(checkNotNull(draft.approve(draft.revision)).canCopy(draft.revision))
    }

    @Test fun multipleEditsReachTheMostRecentCompleteDraftAndKeepValidation() {
        val current = transcript("").edit("Write").edit("Write again").edit("Write again today")
        assertEquals("Write again today", current.text)
        assertNull(current.edit("  ").let { it.approve(it.revision) })
        assertNull(current.edit("字".repeat(800)).let { it.approve(it.revision) })
    }
}
