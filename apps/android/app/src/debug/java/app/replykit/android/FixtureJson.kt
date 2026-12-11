package app.replykit.android

import android.util.JsonReader
import android.util.JsonToken
import org.json.JSONArray
import org.json.JSONObject
import java.io.StringReader

internal fun readFixtureObject(raw: String): JSONObject {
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

internal fun JSONObject.requireFields(vararg fields: String) {
    require(keys().asSequence().toSet() == fields.toSet())
}

internal fun JSONObject.array(field: String): JSONArray = optJSONArray(field) ?: throw IllegalArgumentException()

internal fun JSONObject.text(field: String, limit: Int = 1_500): String {
    val value = opt(field) as? String ?: throw IllegalArgumentException()
    require(value.isNotBlank() && value.toByteArray().size <= limit && value.none { it.isISOControl() })
    return value
}

internal fun JSONArray.strings(): List<String> = List(length()) {
    opt(it) as? String ?: throw IllegalArgumentException()
}
