package app.replykit.android

import org.json.JSONObject
import java.util.UUID

internal class ManagedWorkspaceGateway private constructor(private val port: Int, private val token: String) {
    data class Candidate(val strategy: String, val text: String, val tradeoff: String)
    data class Understanding(val summary: String, val uncertainty: String)
    data class Draft(val text: String, val note: String)
    data class FollowUp(val question: String, val answer: String)

    data class Workspace(
        val requestId: UUID,
        val candidates: List<Candidate>,
        val understanding: Understanding,
        val draft: Draft,
        val followUp: FollowUp,
    )

    suspend fun generatePractice(): Workspace {
        val requestId = UUID.randomUUID()
        val request = JSONObject()
            .put("request_id", requestId.toString())
            .put("excerpt", PRACTICE_EXCERPT)
            .put("fixture_only", true)
        val response = LoopbackFixtureGateway.post(LoopbackFixtureGateway.Endpoint.MANAGED_WORKSPACE, port, token, request.toString())
        return parsePractice(response, requestId)
    }

    companion object {
        const val PRACTICE_EXCERPT = "MEET AT THREE?"

        fun fixture(port: Int, token: String): ManagedWorkspaceGateway {
            LoopbackFixtureGateway.route(LoopbackFixtureGateway.Endpoint.MANAGED_WORKSPACE, port, token)
            return ManagedWorkspaceGateway(port, token)
        }

        internal fun parsePractice(raw: String, requestId: UUID): Workspace {
            val response = readFixtureObject(raw)
            response.requireFields("request_id", "mode", "candidates", "understanding", "draft", "follow_up")
            require(response.get("mode") == "fixture" && response.get("request_id") == requestId.toString())

            val candidates = response.array("candidates")
            require(candidates.length() == 2)
            val choices = List(candidates.length()) { index ->
                val item = requireNotNull(candidates.optJSONObject(index))
                item.requireFields("strategy", "text", "tradeoff")
                Candidate(item.text("strategy", 120), item.text("text"), item.text("tradeoff", 600))
            }
            require(choices.map { it.strategy.trim().lowercase() }.toSet().size == choices.size)
            require(choices.map { it.text.trim().lowercase() }.toSet().size == choices.size)

            val understanding = requireNotNull(response.optJSONObject("understanding"))
            understanding.requireFields("summary", "uncertainty")
            val draft = requireNotNull(response.optJSONObject("draft"))
            draft.requireFields("text", "note")
            val followUp = requireNotNull(response.optJSONObject("follow_up"))
            followUp.requireFields("question", "answer")

            return Workspace(
                requestId,
                choices,
                Understanding(understanding.text("summary", 800), understanding.text("uncertainty", 600)),
                Draft(draft.text("text"), draft.text("note", 600)),
                FollowUp(followUp.text("question", 600), followUp.text("answer")),
            )
        }
    }
}
