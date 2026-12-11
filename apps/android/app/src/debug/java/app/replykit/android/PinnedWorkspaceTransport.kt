package app.replykit.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeout
import java.io.IOException
import java.net.Proxy
import java.net.URL
import java.security.KeyStore
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509TrustManager
import kotlin.coroutines.EmptyCoroutineContext

internal const val CONFIRMED_WORKSPACE_FOLLOW_UP_PATH = "/v1/managed/follow-up"

internal class FollowUpUnanswered : IOException()

internal class PinnedWorkspaceTransport(leaf: X509Certificate, authority: X509Certificate) {
    private val tls = SSLContext.getInstance("TLS").apply {
        val anchors = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
            load(null, null)
            setCertificateEntry("gateway", authority)
        }
        val factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply { init(anchors) }
        val manager = factory.trustManagers.filterIsInstance<X509TrustManager>().single()
        val leafDer = leaf.encoded
        val pinned = object : X509TrustManager {
            override fun getAcceptedIssuers(): Array<X509Certificate> = manager.acceptedIssuers

            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) =
                manager.checkClientTrusted(chain, authType)

            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
                val peer = chain.firstOrNull() ?: throw CertificateException()
                if (!MessageDigest.isEqual(peer.encoded, leafDer)) throw CertificateException()
                authority.checkValidity()
                peer.checkValidity()
                manager.checkServerTrusted(chain, authType)
            }
        }
        init(null, arrayOf(pinned), null)
    }

    suspend fun post(endpoint: URL, token: String, body: ByteArray, authorized: suspend () -> Boolean): String {
        require(endpoint.protocol == "https" && body.size in 1..MAX_WIRE_BYTES)
        require(authorized())
        return withTimeout(18_000) {
            suspendCancellableCoroutine { result ->
                val connection = endpoint.openConnection(Proxy.NO_PROXY) as HttpsURLConnection
                val call = CoroutineScope(result.context).launch(Dispatchers.IO, start = CoroutineStart.LAZY) {
                    try {
                        result.resumeWith(runCatching { send(connection, token, body, authorized) })
                    } finally {
                        connection.disconnect()
                    }
                }
                result.invokeOnCancellation {
                    call.cancel()
                    Dispatchers.IO.dispatch(EmptyCoroutineContext, Runnable { connection.disconnect() })
                }
                call.start()
            }
        }
    }

    private suspend fun send(connection: HttpsURLConnection, token: String, body: ByteArray, authorized: suspend () -> Boolean): String {
        connection.sslSocketFactory = tls.socketFactory
        connection.requestMethod = "POST"
        connection.connectTimeout = 3_500
        connection.readTimeout = 17_000
        connection.instanceFollowRedirects = false
        connection.useCaches = false
        connection.doOutput = true
        connection.setFixedLengthStreamingMode(body.size)
        connection.setRequestProperty("Authorization", "Bearer $token")
        connection.setRequestProperty("Content-Type", "application/json")
        connection.setRequestProperty("Connection", "close")
        require(authorized())
        connection.connect()
        require(authorized())
        currentCoroutineContext().ensureActive()
        connection.outputStream.use { it.write(body) }
        if (connection.url.path == CONFIRMED_WORKSPACE_FOLLOW_UP_PATH &&
            connection.responseCode == 502 &&
            connection.contentType?.substringBefore(";")?.trim() == "application/json" &&
            connection.contentLengthLong <= 128
        ) {
            val error = connection.errorStream?.use { readGatewayBody(it, 128) }
            if (error == """{"error":"follow_up_unanswered"}""") throw FollowUpUnanswered()
        }
        return readGatewayResponse(connection)
    }
}
