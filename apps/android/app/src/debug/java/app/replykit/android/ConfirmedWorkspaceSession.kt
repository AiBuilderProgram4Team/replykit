package app.replykit.android

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.net.URI
import java.net.URL
import java.security.MessageDigest
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.time.Duration
import java.time.Instant
import java.util.Base64
import java.util.UUID

internal class ConfirmedWorkspaceSession private constructor(
    val revision: UUID,
    val origin: String,
    private val endpoint: URL,
    private val token: String,
    private val expiresAt: Instant,
    private val lifetimeNanos: Long,
    private val transport: PinnedWorkspaceTransport,
) {
    private val deliveredAtNanos = System.nanoTime()

    fun isCurrent(): Boolean = remainingMillis() > 0

    fun remainingMillis(): Long {
        val wallMillis = Duration.between(Instant.now(), expiresAt).toMillis()
        val elapsedNanos = System.nanoTime() - deliveredAtNanos
        val monotonicMillis = (lifetimeNanos - elapsedNanos) / 1_000_000
        return minOf(wallMillis, monotonicMillis).coerceAtLeast(0)
    }

    suspend fun generateConfirmed(exactExcerpt: String, stillAuthorized: suspend () -> Boolean): ManagedWorkspaceGateway.Workspace {
        require(exactExcerpt.isNotBlank() && exactExcerpt.encodeToByteArray(throwOnInvalidSequence = true).size <= 2_048)
        require(exactExcerpt.none { it.isISOControl() && it !in "\r\n\t" })
        val requestId = UUID.randomUUID()
        val body = JSONObject().put("request_id", requestId.toString()).put("excerpt", exactExcerpt).toString().toByteArray()
        val authorization = authorization(stillAuthorized)
        val response = transport.post(endpoint, token, body, authorization)
        val workspace = ManagedWorkspaceGateway.parseConfirmed(response, requestId)
        require(authorization())
        return workspace
    }

    fun allowsFollowUp(exactExcerpt: String, question: String): Boolean =
        ConfirmedWorkspaceFollowUp.allows(exactExcerpt, question)

    suspend fun askFollowUp(
        workspaceId: UUID,
        exactExcerpt: String,
        question: String,
        previous: FollowUpTurn?,
        stillAuthorized: suspend () -> Boolean,
    ): String {
        val requestId = UUID.randomUUID()
        val body = ConfirmedWorkspaceFollowUp.request(requestId, workspaceId, exactExcerpt, question, previous)
        val followUpEndpoint = endpoint.toURI().resolve(CONFIRMED_WORKSPACE_FOLLOW_UP_PATH).toURL()
        val authorization = authorization(stillAuthorized)
        val response = try {
            transport.post(followUpEndpoint, token, body.toByteArray(), authorization)
        } catch (failure: FollowUpUnanswered) {
            require(authorization())
            throw failure
        }
        require(authorization())
        return ConfirmedWorkspaceFollowUp.answer(response, requestId, question)
    }

    private fun authorization(stillAuthorized: suspend () -> Boolean): suspend () -> Boolean = {
        currentCoroutineContext().ensureActive()
        isCurrent() && stillAuthorized()
    }

    companion object {
        private val bearer = Regex("[A-Za-z0-9_-]{32,256}")
        private val fields = setOf("origin", "token", "revision", "expiresAt", "certificate", "mode", "inputScope")
        private val optional = setOf("certificateAuthority", "renewalToken", "renewalExpiresAt", "renewalWithoutExpiry", "renewalSequence")

        fun fromJson(raw: String, now: Instant = Instant.now()): ConfirmedWorkspaceSession {
            val config = readFixtureObject(raw, allowSessionValues = true)
            val keys = config.keys().asSequence().toSet()
            require(keys.containsAll(fields) && (fields + optional).containsAll(keys))
            require(config.get("mode") == "live" && config.get("inputScope") == "confirmedExcerpt")
            val rawOrigin = config.text("origin", 256)
            val origin = runCatching { URI(rawOrigin) }.getOrElse { throw IllegalArgumentException() }
            require(origin.scheme == "https" && isPrivateGateway(origin.host) && origin.rawUserInfo == null &&
                origin.rawPath in listOf("", "/") && origin.rawQuery == null && origin.rawFragment == null &&
                (origin.port == -1 || origin.port in 1..65_535))
            val token = config.text("token", 256)
            require(bearer.matches(token))

            val id = config.text("revision", 36)
            val revision = UUID.fromString(id)
            require(revision.version() == 4 && revision.variant() == 2 && revision.toString().equals(id, ignoreCase = true))
            val expiresAt = runCatching { Instant.parse(config.text("expiresAt", 50)) }
                .getOrElse { throw IllegalArgumentException() }
            require(expiresAt > now && expiresAt <= now.plusSeconds(900))

            val leaf = certificate(config.text("certificate", 5_464))
            val authority = if (config.isNull("certificateAuthority")) leaf
                else certificate(config.text("certificateAuthority", 5_464))
            val endpoint = URI("https", null, origin.host, origin.port, "/v1/managed/workspace", null, null).toURL()
            return ConfirmedWorkspaceSession(revision, rawOrigin, endpoint, token, expiresAt,
                Duration.between(now, expiresAt).toNanos(), PinnedWorkspaceTransport(leaf, authority))
        }

        private fun isPrivateGateway(host: String?): Boolean {
            val octets = host?.split('.')?.map { it.toIntOrNull() ?: return false } ?: return false
            if (octets.size != 4 || octets.any { it !in 0..255 } || host != octets.joinToString(".")) return false
            return host == "127.0.0.1" || octets[0] == 10 ||
                (octets[0] == 172 && octets[1] in 16..31) || (octets[0] == 192 && octets[1] == 168)
        }

        private fun certificate(encoded: String): X509Certificate {
            val der = Base64.getDecoder().decode(encoded)
            require(der.size in 1..4_096)
            return runCatching {
                val certificate = CertificateFactory.getInstance("X.509").generateCertificate(ByteArrayInputStream(der))
                    as X509Certificate
                require(MessageDigest.isEqual(der, certificate.encoded))
                certificate
            }.getOrElse { throw IllegalArgumentException() }
        }
    }
}
