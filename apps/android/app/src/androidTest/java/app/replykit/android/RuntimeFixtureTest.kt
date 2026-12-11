package app.replykit.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class RuntimeFixtureTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext

    private fun exchange(): String = app.assets.open("runtime-execute.json").bufferedReader().use { it.readText() }

    private fun response(exchange: String): JSONObject = JSONObject(exchange).getJSONObject("result")
        .put("model_revision", "synthetic-gateway-v1")

    @Test fun acceptsOnlyStructuredBoundFixtureReplies() {
        val source = exchange()
        val fixture = RuntimeFixture.from(source)
        assertEquals("Can we start the practice at 3?", fixture.excerpt)
        val replies = fixture.replies(response(source).toString())
        assertEquals(listOf("Confirm directly", "Confirm and ask where to meet"), replies.map { it.strategy })
        assertEquals("Yes, 3 works for me.", replies.first().text)

        for ((key, value) in mapOf(
            "request_id" to "other-request", "conversation_id" to "other-contact", "session_id" to "other-session",
            "context_version" to 5, "draft_version" to "2", "expires_at" to "2026-01-01T12:04:01Z",
            "status" to "abstain", "model_revision" to "other-model",
        )) {
            assertThrows(IllegalArgumentException::class.java) { fixture.replies(response(source).put(key, value).toString()) }
        }
    }

    @Test fun rejectsUnscopedEvidenceAndAmbiguousJson() {
        val source = exchange()
        val fixture = RuntimeFixture.from(source)
        val outside = response(source)
        outside.getJSONArray("candidates").getJSONObject(0).getJSONArray("evidence_refs").put("other-room")
        assertThrows(IllegalArgumentException::class.java) { fixture.replies(outside.toString()) }
        val duplicate = response(source).toString().replaceFirst("{", """{"session_id":"wrong",""")
        assertThrows(IllegalArgumentException::class.java) { fixture.replies(duplicate) }
        val invalid = response(source).put("extra", true)
        assertThrows(IllegalArgumentException::class.java) { fixture.replies(invalid.toString()) }
    }

    @Test fun credentialCanOnlySelectALiteralLoopbackPort() {
        val token = "x".repeat(32)
        val route = RuntimeFixture.route(9_201, token)
        assertEquals("http://127.0.0.1:9201/v1/execute", route.toString())
        for (port in listOf(0, -1, 65_536)) assertThrows(IllegalArgumentException::class.java) { RuntimeFixture.route(port, token) }
        assertThrows(IllegalArgumentException::class.java) { RuntimeFixture.route(9_201, "bad-header\r\n") }
    }
}
