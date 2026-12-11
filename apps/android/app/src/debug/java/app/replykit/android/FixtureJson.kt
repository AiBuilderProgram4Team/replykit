package app.replykit.android

import android.util.JsonReader
import android.util.JsonToken
import org.json.JSONArray
import org.json.JSONObject
import java.io.StringReader

internal fun readFixtureObject(raw: String, allowSessionValues: Boolean = false): JSONObject {
    require(raw.toByteArray().size <= MAX_WIRE_BYTES)
    return JsonReader(StringReader(raw)).use { reader ->
        val objectValue = reader.readValue(allowSessionValues) as? JSONObject ?: throw IllegalArgumentException()
        require(reader.peek() == JsonToken.END_DOCUMENT)
        objectValue
    }
}

private fun JsonReader.readValue(allowSessionValues: Boolean, depth: Int = 0): Any {
    require(depth <= 8)
    return when (peek()) {
        JsonToken.BEGIN_OBJECT -> JSONObject().apply {
            beginObject()
            while (hasNext()) {
                val name = nextName()
                require(!has(name))
                put(name, readValue(allowSessionValues, depth + 1))
            }
            endObject()
        }
        JsonToken.BEGIN_ARRAY -> JSONArray().apply {
            beginArray()
            while (hasNext()) put(readValue(allowSessionValues, depth + 1))
            endArray()
        }
        JsonToken.STRING -> nextString()
        JsonToken.NUMBER -> {
            val value = nextString()
            if (allowSessionValues) value.toLongOrNull()?.takeIf { it >= 0 } ?: throw IllegalArgumentException()
            else value.toIntOrNull()?.takeIf { it >= 0 } ?: throw IllegalArgumentException()
        }
        JsonToken.NULL -> {
            require(allowSessionValues)
            nextNull()
            JSONObject.NULL
        }
        JsonToken.BOOLEAN -> nextBoolean()
        else -> throw IllegalArgumentException()
    }
}

internal fun JSONObject.requireFields(vararg fields: String) {
    require(keys().asSequence().toSet() == fields.toSet())
}

internal fun JSONObject.array(field: String): JSONArray = optJSONArray(field) ?: throw IllegalArgumentException()

internal fun JSONObject.text(field: String, limit: Int = 1_500, allowLayout: Boolean = false): String {
    val value = opt(field) as? String ?: throw IllegalArgumentException()
    require(value.isNotBlank() && value.encodeToByteArray(throwOnInvalidSequence = true).size <= limit)
    require(value.none { it.isISOControl() && !(allowLayout && it in "\r\n\t") })
    return value
}

internal fun JSONArray.strings(): List<String> = List(length()) {
    opt(it) as? String ?: throw IllegalArgumentException()
}
