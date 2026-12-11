package app.replykit.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Test
import org.junit.runner.RunWith
import java.time.Instant
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class ConfirmedWorkspaceSessionTest {
    private val revision = UUID.fromString("952feb76-0c9e-4da8-8a5c-5616d2d4456d")
    private val now = Instant.parse("2026-12-11T12:00:00Z")

    @Test fun acceptsTheOperatorIssuedCertificateAndRejectsInvalidScopeAndLease() {
        val session = ConfirmedWorkspaceSession.fromJson(configuration().toString(), now)
        assertEquals(revision, session.revision)
        assertEquals("https://127.0.0.1:8766", session.origin)

        for ((key, value) in mapOf(
            "mode" to "fixture",
            "inputScope" to "confirmedImage",
            "origin" to "http://127.0.0.1:8766",
            "certificate" to JSONObject.NULL,
            "expiresAt" to "2026-12-11T12:15:01Z",
            "revision" to "bad-id",
        )) {
            assertThrows(IllegalArgumentException::class.java) {
                ConfirmedWorkspaceSession.fromJson(configuration().put(key, value).toString(), now)
            }
        }

        for (origin in listOf("https://192.168.0.12:8766/v1", "https://user@127.0.0.1", "https://127.0.0.1#fragment")) {
            assertThrows(IllegalArgumentException::class.java) {
                ConfirmedWorkspaceSession.fromJson(configuration().put("origin", origin).toString(), now)
            }
        }
        assertThrows(IllegalArgumentException::class.java) {
            ConfirmedWorkspaceSession.fromJson(configuration().toString(), now.plusSeconds(899))
        }
        val malformed = configuration().toString().replaceFirst("{", """{"mode":"fixture",""")
        assertThrows(IllegalArgumentException::class.java) {
            ConfirmedWorkspaceSession.fromJson(malformed, now)
        }
    }

    @Test fun refusesAnUnapprovedExcerptBeforeContactingTheGateway() {
        val current = Instant.now()
        val session = ConfirmedWorkspaceSession.fromJson(
            configuration().put("expiresAt", current.plusSeconds(60).toString()).toString(),
            current,
        )
        var checked = false
        assertThrows(IllegalArgumentException::class.java) {
            runBlocking { session.generateConfirmed("  Test line\nSecond line.\t") { checked = true; false } }
        }
        assertEquals(true, checked)
        checked = false
        assertThrows(IllegalArgumentException::class.java) {
            runBlocking { session.generateConfirmed("字".repeat(700)) { checked = true; true } }
        }
        assertFalse(checked)
    }

    @Test fun acceptsOnlyBoundLiveWorkspaceWithReactionsAndGroundedInterpretations() {
        val valid = liveResult(revision)
        val parsed = ManagedWorkspaceGateway.parseConfirmed(valid.toString(), revision)
        assertEquals(revision, parsed.requestId)
        assertEquals("They may confirm the time.", parsed.candidates.first().possibleReaction)
        assertEquals("They ask about Friday.", parsed.interpretations.single().reading)
        assertEquals("Friday at three?\nWhich location?", parsed.draft.text)

        for (invalid in listOf(
            liveResult(UUID.randomUUID()),
            liveResult(revision).put("mode", "fixture"),
            liveResult(revision).put("image_excerpt", "An unrelated image"),
            liveResult(revision).apply { remove("interpretations") },
            liveResult(revision).apply { getJSONArray("candidates").getJSONObject(0).remove("possible_reaction") },
        )) {
            assertThrows(IllegalArgumentException::class.java) {
                ManagedWorkspaceGateway.parseConfirmed(invalid.toString(), revision)
            }
        }
        assertThrows(IllegalArgumentException::class.java) {
            ManagedWorkspaceGateway.parsePractice(valid.toString(), revision)
        }
    }


    @Test fun sendsTheExactFollowUpAndAtMostOneBoundedPriorTurn() {
        val question = "  SYNTHETIC: 幾點？\n"
        val excerpt = "  先問「星期五」？\r\n\t我想再確認。 "
        val family = "👩‍👩‍👧‍👧"
        val previous = FollowUpTurn(family.repeat(12), "字".repeat(162))
        val workspaceId = UUID.randomUUID()
        val request = JSONObject(ConfirmedWorkspaceFollowUp.request(revision, workspaceId, excerpt, question, previous))

        assertEquals(setOf("request_id", "workspace_id", "excerpt", "question", "history"), request.keys().asSequence().toSet())
        assertEquals(revision.toString(), request.getString("request_id"))
        assertEquals(workspaceId.toString(), request.getString("workspace_id"))
        assertEquals(excerpt, request.getString("excerpt"))
        assertEquals(question, request.getString("question"))
        val history = request.getJSONArray("history")
        assertEquals(1, history.length())
        assertEquals(family.repeat(11), history.getJSONObject(0).getString("question"))
        assertEquals("字".repeat(160), history.getJSONObject(0).getString("answer"))

        val constrained = JSONObject(ConfirmedWorkspaceFollowUp.request(
            revision, workspaceId, "x".repeat(1_980), "y".repeat(400), previous,
        ))
        assertEquals(0, constrained.getJSONArray("history").length())
        assertThrows(IllegalArgumentException::class.java) {
            ConfirmedWorkspaceFollowUp.request(revision, workspaceId, "\\".repeat(1_000), question, null)
        }
        assertThrows(IllegalArgumentException::class.java) {
            ConfirmedWorkspaceFollowUp.request(revision, workspaceId, excerpt, "字".repeat(161), null)
        }
    }

    @Test fun acceptsOnlyABoundLiveAnswerAndWithholdsNormalizedQuestionEchoes() {
        fun response(id: UUID, mode: String, answer: String) = JSONObject()
            .put("request_id", id.toString()).put("mode", mode).put("answer", answer).toString()
        assertEquals(
            "先確認時區。\n再問地點。",
            ConfirmedWorkspaceFollowUp.answer(response(revision, "live", "先確認時區。\n再問地點。"), revision, "Which time?"),
        )
        assertEquals("yes", ConfirmedWorkspaceFollowUp.answer(response(revision, "live", "yes"), revision, "yes"))

        for (raw in listOf(
            response(UUID.randomUUID(), "live", "Different request."),
            response(revision, "fixture", "Synthetic reply."),
            response(revision, "live", "字".repeat(501)),
        )) {
            assertThrows(IllegalArgumentException::class.java) {
                ConfirmedWorkspaceFollowUp.answer(raw, revision, "Which time?")
            }
        }
        assertThrows(FollowUpUnanswered::class.java) {
            ConfirmedWorkspaceFollowUp.answer(response(revision, "live", "“ｗｈｉｃｈ   time？”"), revision, "Which TIME？")
        }
    }

    @Test fun followUpRequiresCurrentApprovalBeforeTheFirstDial() {
        val current = Instant.now()
        val session = ConfirmedWorkspaceSession.fromJson(
            configuration().put("expiresAt", current.plusSeconds(60).toString()).toString(),
            current,
        )
        assertEquals(true, session.allowsFollowUp("SYNTHETIC Friday?", "Which day?"))
        assertFalse(session.allowsFollowUp("SYNTHETIC Friday?", "字".repeat(161)))
        var approvals = 0
        assertThrows(IllegalArgumentException::class.java) {
            runBlocking {
                session.askFollowUp(UUID.randomUUID(), "SYNTHETIC Friday?", "Which day?", null) {
                    approvals += 1
                    false
                }
            }
        }
        assertEquals(1, approvals)
    }

    private fun configuration(): JSONObject = JSONObject()
        .put("origin", "https://127.0.0.1:8766")
        .put("token", "x".repeat(32))
        .put("revision", revision.toString())
        .put("expiresAt", "2026-12-11T12:14:59Z")
        .put("certificate", TEST_PUBLIC_CERT)
        .put("certificateAuthority", JSONObject.NULL)
        .put("mode", "live")
        .put("inputScope", "confirmedExcerpt")

    private fun liveResult(requestId: UUID): JSONObject = JSONObject(
        """
        {
          "request_id": "$requestId",
          "mode": "live",
          "candidates": [
            {"strategy": "Confirm directly", "text": "Friday works.", "tradeoff": "Assumes the time.", "possible_reaction": "They may confirm the time."},
            {"strategy": "Clarify", "text": "Which Friday?", "tradeoff": "Adds a question.", "possible_reaction": "They may provide the date."}
          ],
          "understanding": {"summary": "The sender proposes Friday.", "uncertainty": "The date is unclear."},
          "interpretations": [{"title": "Scheduling", "reading": "They ask about Friday.", "basis": "Friday?", "uncertainty": "No calendar date."}],
          "draft": {"text": "Friday at three?\nWhich location?", "note": "Checks the missing details."},
          "follow_up": {"question": "What should I check?", "answer": "Ask for the date and location."}
        }
        """.trimIndent(),
    )

    private companion object {
        const val TEST_PUBLIC_CERT = "MIIBpDCCAUmgAwIBAgIUMAW5FEy6OV95o1ufVMkH7JEaokUwCgYIKoZIzj0EAwIwJzElMCMGA1UEAwwcUmVwbHlLaXQgZml4dHVyZSBwdWJsaWMgY2VydDAeFw0yNjEyMTExMTQwNDVaFw0zNjEyMDgxMTQwNDVaMCcxJTAjBgNVBAMMHFJlcGx5S2l0IGZpeHR1cmUgcHVibGljIGNlcnQwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASzcLd9SNaqRAjNFHz83ai9sHkdjthcUW/gz342dXQYEZbGplhBT3JdvvGfWN+fP+LwEzbLIFyQ69XkOwzK0mkno1MwUTAdBgNVHQ4EFgQUVgy5UlFyUvm2Or6oZBQvXHC4WJ0wHwYDVR0jBBgwFoAUVgy5UlFyUvm2Or6oZBQvXHC4WJ0wDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNJADBGAiEA2/SiDj5dtDc/3ygG8aNd9Y/9MFWG7TKcuIF6lt6AdeACIQCczm+spEXMKvx2qLT2+t3agt7VAwSpHvNbCIC5y79CdQ=="
    }
}
