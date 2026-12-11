package app.replykit.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets.UTF_8
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class ManagedWorkspaceGatewayTest {
    private val token = "x".repeat(32)
    private val requestId = UUID.fromString("3a0b4d4b-23b2-4426-82cb-52a68588ed66")

    @Test fun sendsOnlyTheFixedPracticeExcerptAndDecodesAllWorkspaceSections() = runBlocking {
        openLoopback().use { listener ->
            val received = async(Dispatchers.IO) {
                listener.accept().use { socket ->
                    socket.soTimeout = 3_000
                    val reader = socket.getInputStream().bufferedReader(UTF_8)
                    assertEquals("POST /v1/managed/workspace HTTP/1.1", reader.readLine())
                    val headers = reader.lineSequence().takeWhile { it.isNotEmpty() }
                        .associate { it.substringBefore(':').lowercase() to it.substringAfter(':').trim() }
                    assertEquals("Bearer $token", headers["authorization"])
                    assertEquals("application/json", headers["content-type"])
                    val body = CharArray(checkNotNull(headers["content-length"]).toInt())
                    var offset = 0
                    while (offset < body.size) {
                        val count = reader.read(body, offset, body.size - offset)
                        check(count > 0)
                        offset += count
                    }
                    val request = JSONObject(String(body))
                    assertEquals(setOf("request_id", "excerpt", "fixture_only"), request.keys().asSequence().toSet())
                    assertEquals("MEET AT THREE?", request.getString("excerpt"))
                    assertEquals(true, request.get("fixture_only"))
                    val identifier = UUID.fromString(request.getString("request_id"))
                    assertEquals(4, identifier.version())
                    val response = responseFor(identifier).toString().toByteArray(UTF_8)
                    val header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" +
                        "Content-Length: ${response.size}\r\nConnection: close\r\n\r\n"
                    socket.getOutputStream().apply {
                        write(header.toByteArray(UTF_8))
                        write(response)
                        flush()
                    }
                    identifier
                }
            }

            val result = ManagedWorkspaceGateway.fixture(listener.localPort, token).generatePractice()
            assertEquals(received.await(), result.requestId)
            assertEquals(listOf("Confirm directly", "Ask the day"), result.candidates.map { it.strategy })
            assertEquals("The sender proposes three.", result.understanding.summary)
            assertEquals("The date is unclear.", result.understanding.uncertainty)
            assertEquals("Which day and where?", result.draft.text)
            assertEquals("Checks the missing details.", result.draft.note)
            assertEquals("What should I check?", result.followUp.question)
            assertEquals("Ask for the day and place.", result.followUp.answer)
        }
    }

    @Test fun rejectsMismatchedIdentifiersLiveShapesDuplicateKeysAndOversizedFields() {
        val wrongMode = responseFor(requestId).put("mode", "live").toString()
        val wrongId = responseFor(UUID.randomUUID()).toString()
        val wrongScope = responseFor(requestId).put("image_excerpt", "Unknown text").toString()
        val duplicateKey = responseFor(requestId).toString().replaceFirst("{", """{"mode":"live",""")
        val wrongCandidate = responseFor(requestId).apply {
            getJSONArray("candidates").getJSONObject(0).put("possible_reaction", "May ask for the date.")
        }.toString()
        val repeatedText = responseFor(requestId).apply {
            val candidates = getJSONArray("candidates")
            candidates.getJSONObject(1).put("text", candidates.getJSONObject(0).getString("text").uppercase())
        }.toString()
        val oversized = responseFor(requestId).apply {
            getJSONObject("understanding").put("summary", "字".repeat(600))
        }.toString()
        for (raw in listOf(wrongMode, wrongId, wrongScope, duplicateKey, wrongCandidate, repeatedText, oversized)) {
            assertThrows(IllegalArgumentException::class.java) {
                ManagedWorkspaceGateway.parsePractice(raw, requestId)
            }
        }
        assertThrows(IllegalArgumentException::class.java) { ManagedWorkspaceGateway.fixture(0, token) }
        assertThrows(IllegalArgumentException::class.java) { ManagedWorkspaceGateway.fixture(8_766, "short") }
    }

    @Test fun cancelsAnInFlightWorkspaceWithoutWaitingForThePeer() = runBlocking {
        openLoopback().use { listener ->
            val call = async { ManagedWorkspaceGateway.fixture(listener.localPort, token).generatePractice() }
            val peer = withContext(Dispatchers.IO) { listener.accept() }
            peer.use {
                withTimeout(1_000) { call.cancelAndJoin() }
                assertTrue(call.isCancelled)
            }
        }
    }

    private fun openLoopback(): ServerSocket =
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).apply { soTimeout = 3_000 }

    private fun responseFor(id: UUID): JSONObject = JSONObject(
        """
        {
          "request_id": "$id",
          "mode": "fixture",
          "candidates": [
            {"strategy": "Confirm directly", "text": "Three works.", "tradeoff": "Could need a date."},
            {"strategy": "Ask the day", "text": "Which day?", "tradeoff": "Adds a question."}
          ],
          "understanding": {"summary": "The sender proposes three.", "uncertainty": "The date is unclear."},
          "draft": {"text": "Which day and where?", "note": "Checks the missing details."},
          "follow_up": {"question": "What should I check?", "answer": "Ask for the day and place."}
        }
        """.trimIndent(),
    )
}
