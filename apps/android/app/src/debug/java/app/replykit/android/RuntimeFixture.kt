package app.replykit.android

import android.util.JsonReader
import android.util.JsonToken
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.io.StringReader
import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URL
import java.time.Instant
import kotlin.coroutines.EmptyCoroutineContext

internal class RuntimeFixture private constructor(
    private val request: JSONObject,
    private val context: JSONObject,
    val excerpt: String,
    private val evidence: Set<String>,
) {
    data class Reply(val strategy: String, val text: String, val tradeoff: String)

    suspend fun execute(port: Int, token: String): List<Reply> {
        val connection = route(port, token).openConnection(Proxy.NO_PROXY) as HttpURLConnection
        return withTimeoutOrNull(5_000) {
            suspendCancellableCoroutine { reply ->
                reply.invokeOnCancellation {
                    Dispatchers.IO.dispatch(EmptyCoroutineContext, Runnable { connection.disconnect() })
                }
                Dispatchers.IO.dispatch(reply.context, Runnable {
                    if (!reply.isActive) return@Runnable
                    try {
                        reply.resumeWith(runCatching { readReply(connection, token) })
                    } finally {
                        connection.disconnect()
                    }
                })
            }
        } ?: throw IOException("Fixture gateway deadline exceeded")
    }

    private fun readReply(connection: HttpURLConnection, token: String): List<Reply> {
        connection.requestMethod = "POST"
        connection.connectTimeout = 2_000
        connection.readTimeout = 3_000
        connection.instanceFollowRedirects = false
        connection.useCaches = false
        connection.doOutput = true
        connection.setRequestProperty("Authorization", "Bearer $token")
        connection.setRequestProperty("Content-Type", "application/json")
        val body = request.toString().toByteArray()
        connection.setFixedLengthStreamingMode(body.size)
        connection.outputStream.use { it.write(body) }
        require(connection.responseCode == 200)
        require(connection.contentType?.substringBefore(";")?.trim() == "application/json")
        require(connection.contentLengthLong <= MAX_WIRE_BYTES)
        return connection.inputStream.use { input ->
            val bytes = ByteArray(MAX_WIRE_BYTES + 1)
            var size = 0
            while (size < bytes.size) {
                val count = input.read(bytes, size, bytes.size - size)
                if (count < 0) break
                size += count
            }
            require(size in 1..MAX_WIRE_BYTES)
            replies(bytes.decodeToString(endIndex = size, throwOnInvalidSequence = true))
        }
    }

    fun replies(raw: String): List<Reply> {
        val result = readObject(raw)
        result.requireFields(
            "request_id", "conversation_id", "session_id", "context_version", "draft_version", "expires_at",
            "status", "candidates", "facts", "hypotheses", "limitations", "model_revision", "skill_versions",
        )
        require(result.get("request_id") == request.get("request_id"))
        require(result.get("conversation_id") == context.get("conversation_id"))
        require(result.get("session_id") == context.get("session_id"))
        require(result.get("context_version") == context.get("version"))
        require(result.get("draft_version") == context.get("draft_version"))
        val fixtureTime = Instant.parse(context.text("observed_at")).plusSeconds(1)
        val expiry = Instant.parse(result.text("expires_at"))
        require(expiry > fixtureTime && expiry <= Instant.parse(request.text("expires_at")))
        require(result.get("status") == "ok" && result.get("model_revision") == "synthetic-gateway-v1")
        require(result.array("skill_versions").length() == 0 && result.array("limitations").length() == 0)
        result.array("facts").strings()
        result.array("hypotheses").strings()
        val candidates = result.array("candidates")
        require(candidates.length() == 2)
        val replies = List(candidates.length()) { index ->
            val candidate = candidates.optJSONObject(index) ?: throw IllegalArgumentException()
            candidate.requireFields("intent", "strategy", "style", "text", "tradeoff", "evidence_refs")
            require(candidate.get("intent") == request.get("intent"))
            candidate.text("style")
            val refs = candidate.array("evidence_refs").strings()
            require(refs.isNotEmpty() && refs.size == refs.toSet().size && evidence.containsAll(refs))
            Reply(candidate.text("strategy", 200), candidate.text("text"), candidate.text("tradeoff"))
        }
        require(replies.map { it.strategy }.toSet().size == replies.size)
        require(replies.map { it.text }.toSet().size == replies.size)
        return replies
    }

    companion object {
        private const val MAX_WIRE_BYTES = 16_384
        private val bearer = Regex("[A-Za-z0-9_-]{32,256}")

        fun route(port: Int, token: String): URL {
            require(port in 1..65_535 && bearer.matches(token))
            return URL("http://127.0.0.1:$port/v1/execute")
        }

        fun from(exchange: String): RuntimeFixture {
            val request = readObject(exchange).getJSONObject("request")
            val context = request.getJSONObject("context")
            val policy = request.getJSONObject("policy")
            require(request.get("task") == "reply" && context.get("recipient_verified") == false &&
                context.get("draft") == "" && context.get("history_complete") == false)
            require(policy.get("allow_cloud") == false && policy.get("allow_persistence") == false &&
                policy.get("allow_external_tools") == false && policy.array("allowed_providers").strings() == listOf("synthetic"))
            require(listOf("skills", "relevant_memories", "preferences", "relationship_observations")
                .all { request.array(it).length() == 0 })
            val messages = context.array("messages")
            require(messages.length() == 1)
            val message = messages.getJSONObject(0)
            return RuntimeFixture(request, context, message.text("text"), setOf(message.text("source_ref")))
        }

        private fun readObject(raw: String): JSONObject {
            require(raw.toByteArray().size <= MAX_WIRE_BYTES)
            return JsonReader(StringReader(raw)).use { reader ->
                val objectValue = reader.readValue() as? JSONObject ?: throw IllegalArgumentException()
                require(reader.peek() == JsonToken.END_DOCUMENT)
                objectValue
            }
        }

        private fun JsonReader.readValue(depth: Int = 0): Any {
            require(depth <= 8)
            return when (peek()) {
                JsonToken.BEGIN_OBJECT -> JSONObject().apply {
                    beginObject()
                    while (hasNext()) {
                        val name = nextName()
                        require(!has(name))
                        put(name, readValue(depth + 1))
                    }
                    endObject()
                }
                JsonToken.BEGIN_ARRAY -> JSONArray().apply {
                    beginArray()
                    while (hasNext()) put(readValue(depth + 1))
                    endArray()
                }
                JsonToken.STRING -> nextString()
                JsonToken.NUMBER -> nextString().toIntOrNull()?.takeIf { it >= 0 } ?: throw IllegalArgumentException()
                JsonToken.BOOLEAN -> nextBoolean()
                else -> throw IllegalArgumentException()
            }
        }

        private fun JSONObject.requireFields(vararg fields: String) {
            require(keys().asSequence().toSet() == fields.toSet())
        }

        private fun JSONObject.array(field: String): JSONArray = optJSONArray(field) ?: throw IllegalArgumentException()

        private fun JSONObject.text(field: String, limit: Int = 1_500): String {
            val value = opt(field) as? String ?: throw IllegalArgumentException()
            require(value.isNotBlank() && value.toByteArray().size <= limit && value.none { it.isISOControl() })
            return value
        }

        private fun JSONArray.strings(): List<String> = List(length()) {
            opt(it) as? String ?: throw IllegalArgumentException()
        }
    }
}
