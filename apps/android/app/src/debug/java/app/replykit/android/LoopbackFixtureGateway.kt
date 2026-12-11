package app.replykit.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URL
import kotlin.coroutines.EmptyCoroutineContext

internal const val MAX_WIRE_BYTES = 16_384

internal object LoopbackFixtureGateway {
    private val bearer = Regex("[A-Za-z0-9_-]{32,256}")

    enum class Endpoint(val path: String) {
        EXECUTE("/v1/execute"),
        MANAGED_WORKSPACE("/v1/managed/workspace"),
    }

    fun route(endpoint: Endpoint, port: Int, token: String): URL {
        require(port in 1..65_535 && bearer.matches(token))
        return URL("http://127.0.0.1:$port${endpoint.path}")
    }

    suspend fun post(endpoint: Endpoint, port: Int, token: String, request: String): String {
        val url = route(endpoint, port, token)
        val body = request.toByteArray()
        require(body.size in 1..MAX_WIRE_BYTES)
        return withTimeoutOrNull(5_000) {
            suspendCancellableCoroutine { result ->
                val connection = url.openConnection(Proxy.NO_PROXY) as HttpURLConnection
                result.invokeOnCancellation {
                    Dispatchers.IO.dispatch(EmptyCoroutineContext, Runnable { connection.disconnect() })
                }
                Dispatchers.IO.dispatch(result.context, Runnable {
                    try {
                        if (result.isActive) result.resumeWith(runCatching { readResponse(connection, token, body) })
                    } finally {
                        connection.disconnect()
                    }
                })
            }
        } ?: throw IOException("Fixture gateway deadline exceeded")
    }

    private fun readResponse(connection: HttpURLConnection, token: String, body: ByteArray): String {
        connection.requestMethod = "POST"
        connection.connectTimeout = 2_000
        connection.readTimeout = 3_000
        connection.instanceFollowRedirects = false
        connection.useCaches = false
        connection.doOutput = true
        connection.setRequestProperty("Authorization", "Bearer $token")
        connection.setRequestProperty("Content-Type", "application/json")
        connection.setFixedLengthStreamingMode(body.size)
        connection.outputStream.use { it.write(body) }
        return readGatewayResponse(connection)
    }
}

internal fun readGatewayResponse(connection: HttpURLConnection): String {
    require(connection.responseCode == 200)
    require(connection.contentType?.substringBefore(";")?.trim() == "application/json")
    require(connection.contentLengthLong <= MAX_WIRE_BYTES)
    return connection.inputStream.use { readGatewayBody(it, MAX_WIRE_BYTES) }
}

internal fun readGatewayBody(input: InputStream, limit: Int): String {
    val bytes = ByteArray(limit + 1)
    var size = 0
    while (size < bytes.size) {
        val count = input.read(bytes, size, bytes.size - size)
        if (count < 0) break
        size += count
    }
    require(size in 1..limit)
    return bytes.decodeToString(endIndex = size, throwOnInvalidSequence = true)
}
