package app.replykit.android

import org.json.JSONObject
import java.util.UUID

internal class ManagedWorkspaceGateway private constructor(private val port: Int, private val token: String) {
    data class Candidate(val strategy: String, val text: String, val tradeoff: String, val possibleReaction: String?)
    data class Interpretation(val title: String, val reading: String, val basis: String, val uncertainty: String)
    data class Understanding(val summary: String, val uncertainty: String)
    data class Draft(val text: String, val note: String)
    data class FollowUp(val question: String, val answer: String)

    data class Workspace(
        val requestId: UUID,
        val candidates: List<Candidate>,
        val understanding: Understanding,
        val draft: Draft,
        val followUp: FollowUp,
        val interpretations: List<Interpretation>,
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

        internal fun parsePractice(raw: String, requestId: UUID): Workspace = parse(raw, requestId, "fixture")

        internal fun parseConfirmed(raw: String, requestId: UUID): Workspace = parse(raw, requestId, "live")

        private fun parse(raw: String, requestId: UUID, mode: String): Workspace {
            val confirmed = mode == "live"
            val response = readFixtureObject(raw)
            val fields = arrayOf("request_id", "mode", "candidates", "understanding", "draft", "follow_up")
            if (confirmed) response.requireFields(*fields, "interpretations") else response.requireFields(*fields)
            require(response.get("mode") == mode && response.get("request_id") == requestId.toString())

            fun JSONObject.workspaceText(field: String, limit: Int = 1_500): String = text(field, limit, allowLayout = confirmed)

            val candidates = response.array("candidates")
            require(candidates.length() in if (confirmed) 2..5 else 2..2)
            val choices = List(candidates.length()) { index ->
                val item = requireNotNull(candidates.optJSONObject(index))
                val possibleReaction = if (confirmed) {
                    item.requireFields("strategy", "text", "tradeoff", "possible_reaction")
                    item.workspaceText("possible_reaction", 600)
                } else {
                    item.requireFields("strategy", "text", "tradeoff")
                    null
                }
                Candidate(item.workspaceText("strategy", 120), item.workspaceText("text"),
                    item.workspaceText("tradeoff", 600), possibleReaction)
            }
            require(choices.map { it.strategy.trim().lowercase() }.toSet().size == choices.size)
            require(choices.map { it.text.trim().lowercase() }.toSet().size == choices.size)

            val interpretations = if (confirmed) {
                val items = response.array("interpretations")
                require(items.length() in 1..4)
                List(items.length()) { index ->
                    val item = requireNotNull(items.optJSONObject(index))
                    item.requireFields("title", "reading", "basis", "uncertainty")
                    Interpretation(item.workspaceText("title", 120), item.workspaceText("reading", 800),
                        item.workspaceText("basis", 600), item.workspaceText("uncertainty", 600))
                }
            } else emptyList()

            val understanding = requireNotNull(response.optJSONObject("understanding"))
            understanding.requireFields("summary", "uncertainty")
            val draft = requireNotNull(response.optJSONObject("draft"))
            draft.requireFields("text", "note")
            val followUp = requireNotNull(response.optJSONObject("follow_up"))
            followUp.requireFields("question", "answer")

            return Workspace(
                requestId,
                choices,
                Understanding(understanding.workspaceText("summary", 800), understanding.workspaceText("uncertainty", 600)),
                Draft(draft.workspaceText("text"), draft.workspaceText("note", 600)),
                FollowUp(followUp.workspaceText("question", 600), followUp.workspaceText("answer")),
                interpretations,
            )
        }
    }
}
