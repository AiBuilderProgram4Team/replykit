package app.replykit.android

import android.icu.lang.UCharacter
import android.icu.text.BreakIterator
import org.json.JSONArray
import org.json.JSONObject
import java.text.Normalizer
import java.util.Locale
import java.util.UUID

internal data class FollowUpTurn(val question: String, val answer: String)

internal object ConfirmedWorkspaceFollowUp {
    private const val MAX_EXCERPT_BYTES = 2_048
    private const val MAX_QUESTION_BYTES = 480
    private const val MAX_PRIOR_QUESTION_BYTES = 280
    private const val MAX_PRIOR_ANSWER_BYTES = 480
    private const val MAX_PROVIDER_BYTES = 4_096
    private const val PROVIDER_ENVELOPE_BYTES = 1_014
    private const val CONTENT_BUDGET = MAX_PROVIDER_BYTES - PROVIDER_ENVELOPE_BYTES
    private val whitespace = Regex("[\\p{Z}\\s]+")
    private val EMPTY_CONTENT_BYTES = """{"excerpt":"","question":"","history":[]}""".escapedBytes()
    private val EMPTY_TURN_BYTES = """{"question":"","answer":""}""".escapedBytes()
    private val quotes = mapOf('"' to '"', '\'' to '\'', '“' to '”', '‘' to '’', '「' to '」', '『' to '』')

    fun request(id: UUID, workspaceId: UUID, excerpt: String, question: String, previous: FollowUpTurn?): String {
        require(id.version() == 4 && workspaceId.version() == 4 && id.variant() == 2 && workspaceId.variant() == 2)
        val baseBytes = requireNotNull(acceptedBaseBytes(excerpt, question))

        val history = JSONArray()
        val prior = previous?.bounded()
        if (prior != null && baseBytes + EMPTY_TURN_BYTES + prior.question.doubleEscapedBytes() +
            prior.answer.doubleEscapedBytes() <= CONTENT_BUDGET
        ) {
            history.put(JSONObject().put("question", prior.question).put("answer", prior.answer))
        }
        return JSONObject()
            .put("request_id", id.toString())
            .put("workspace_id", workspaceId.toString())
            .put("excerpt", excerpt)
            .put("question", question)
            .put("history", history)
            .toString()
    }

    fun allows(excerpt: String, question: String): Boolean = acceptedBaseBytes(excerpt, question) != null

    private fun acceptedBaseBytes(excerpt: String, question: String): Int? {
        if (!excerpt.isAccepted(MAX_EXCERPT_BYTES) || !question.isAccepted(MAX_QUESTION_BYTES)) return null
        return (EMPTY_CONTENT_BYTES + excerpt.doubleEscapedBytes() + question.doubleEscapedBytes())
            .takeIf { it <= CONTENT_BUDGET }
    }

    fun answer(raw: String, id: UUID, question: String): String {
        val response = readFixtureObject(raw)
        response.requireFields("request_id", "mode", "answer")
        require(response.get("request_id") == id.toString() && response.get("mode") == "live")
        val answer = response.text("answer", allowLayout = true)
        val questionKey = question.normalized()
        if ((questionKey.endsWith('?') || questionKey.codePointCount(0, questionKey.length) >= 8) &&
            questionKey == answer.normalized()
        ) throw FollowUpUnanswered()
        return answer
    }

    private fun String.normalized(): String {
        val folded = UCharacter.foldCase(Normalizer.normalize(this, Normalizer.Form.NFKC), true)
        val collapsed = folded.replace(whitespace, " ").trim()
        return if (collapsed.length >= 2 && quotes[collapsed.first()] == collapsed.last()) {
            collapsed.substring(1, collapsed.length - 1).trim()
        } else collapsed
    }

    private fun FollowUpTurn.bounded(): FollowUpTurn? {
        val question = question.graphemePrefix(MAX_PRIOR_QUESTION_BYTES)
        val answer = answer.graphemePrefix(MAX_PRIOR_ANSWER_BYTES)
        return if (question.isAccepted(MAX_PRIOR_QUESTION_BYTES) && answer.isAccepted(MAX_PRIOR_ANSWER_BYTES)) {
            FollowUpTurn(question, answer)
        } else null
    }

    private fun String.graphemePrefix(limit: Int): String {
        val iterator = BreakIterator.getCharacterInstance(Locale.ROOT)
        iterator.setText(this)
        var cursor = iterator.first()
        var end = iterator.next()
        var remaining = limit
        while (end != BreakIterator.DONE) {
            val bytes = substring(cursor, end).toByteArray().size
            if (bytes > remaining) break
            remaining -= bytes
            cursor = end
            end = iterator.next()
        }
        return substring(0, cursor)
    }

    private fun String.isAccepted(limit: Int): Boolean =
        isNotBlank() && none { it.isISOControl() && it !in "\t\r\n" } &&
            runCatching { escapedBytes() <= limit }.getOrDefault(false)

    private fun String.escapedBytes(): Int =
        encodeToByteArray(throwOnInvalidSequence = true).size + count { it in "\"\\\t\r\n" }

    private fun String.doubleEscapedBytes(): Int =
        escapedBytes() + 2 * count { it == '"' || it == '\\' } + count { it in "\t\r\n" }
}
