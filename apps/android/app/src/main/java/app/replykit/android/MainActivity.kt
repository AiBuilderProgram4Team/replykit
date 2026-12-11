package app.replykit.android

import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PersistableBundle
import android.provider.Settings
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.lifecycleScope
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.UUID

class MainActivity : ComponentActivity() {
    private val resultScope = UUID.randomUUID()
    private var imageRequest by mutableStateOf<SourceRequestGate.Ticket?>(null)
    private var screenRequest by mutableStateOf<SourceRequestGate.Ticket?>(null)
    private val importImage = activityResultRegistry.register(
        "image-$resultScope", this, ActivityResultContracts.GetContent(),
    ) { uri ->
        val request = imageRequest
        imageRequest = null
        if (request != null && SnapshotWorkspace.claimSourceRequest(request) && uri != null) openImage(uri)
    }
    private val shareScreen = activityResultRegistry.register(
        "screen-$resultScope", this, ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val request = screenRequest
        screenRequest = null
        if (request == null || !SnapshotWorkspace.claimSourceRequest(request)) return@register
        val grant = result.data
        val id = SnapshotWorkspace.begin(capture = true)
        if (result.resultCode != Activity.RESULT_OK || grant == null) {
            SnapshotWorkspace.failure(id, R.string.capture_denied)
        } else {
            try {
                SnapshotCaptureService.start(this, id, grant)
                moveTaskToBack(true)
            } catch (_: RuntimeException) {
                SnapshotWorkspace.failure(id, R.string.capture_unavailable)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (savedInstanceState == null) receiveImage(intent)
        setContent {
            val scheme = if (isSystemInDarkTheme()) {
                darkColorScheme(primary = Color(0xFFABDAC4))
            } else {
                lightColorScheme(primary = Color(0xFF235744), background = Color(0xFFF7F8EF))
            }
            MaterialTheme(colorScheme = scheme) {
                Surface(modifier = Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    Workspace()
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receiveImage(intent)
    }

    override fun onResume() {
        super.onResume()
        SnapshotWorkspace.expireIfNeeded()
    }

    @Suppress("DEPRECATION")
    private fun receiveImage(intent: Intent) {
        if (intent.action != Intent.ACTION_SEND || intent.type?.startsWith("image/") != true) return
        val uri = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
        if (uri?.scheme == "content" && (intent.clipData?.itemCount ?: 1) == 1) openImage(uri)
    }

    private fun openImage(uri: Uri) {
        SnapshotCaptureService.stop(this)
        val id = SnapshotWorkspace.begin(capture = false)
        lifecycleScope.launch {
            val image = withContext(Dispatchers.IO) { runCatching { decodeImage(uri) }.getOrNull() }
            if (image == null) SnapshotWorkspace.failure(id, R.string.image_unavailable)
            else SnapshotWorkspace.preview(id, image)
        }
    }

    private fun decodeImage(uri: Uri): Bitmap {
        require(uri.scheme == "content")
        val bytes = requireNotNull(contentResolver.openInputStream(uri)).use { input ->
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                require(output.size() + count <= 12 * 1024 * 1024)
                output.write(buffer, 0, count)
            }
            output.toByteArray()
        }
        val source = ImageDecoder.createSource(ByteBuffer.wrap(bytes))
        return ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            val width = info.size.width
            val height = info.size.height
            require(!info.isAnimated && width in 1..8_192 && height in 1..8_192 && width.toLong() * height <= 24_000_000)
            val scale = minOf(1.0, 1_600.0 / maxOf(width, height))
            decoder.setTargetSize((width * scale).toInt().coerceAtLeast(1), (height * scale).toInt().coerceAtLeast(1))
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        }
    }

    private fun recognize(preview: SnapshotWorkspace.State.Preview) {
        if (!SnapshotWorkspace.recognize(preview)) return
        val recognizer = TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
        recognizer.process(InputImage.fromBitmap(preview.image, 0)).addOnCompleteListener { task ->
            val recognized = if (task.isSuccessful) task.result.text else ""
            SnapshotWorkspace.recognitionResult(preview.id, recognized.take(16_384))
            recognizer.close()
        }
    }

    @Composable
    private fun Workspace() {
        val state by SnapshotWorkspace.state.collectAsState()
        Column(
            modifier = Modifier.fillMaxSize().safeDrawingPadding().verticalScroll(rememberScrollState()).padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Text(stringResource(R.string.app_name), style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.primary)
            Text(stringResource(R.string.workspace), style = MaterialTheme.typography.headlineMedium)
            Text(stringResource(R.string.workspace_hint))
            Button(
                onClick = {
                    if (imageRequest == null) {
                        imageRequest = SnapshotWorkspace.prepareSourceRequest()
                        importImage.launch("image/*")
                    }
                },
                enabled = imageRequest == null,
            ) { Text(stringResource(R.string.import_image)) }
            if ((state as? SnapshotWorkspace.State.Transcript)?.source != SnapshotWorkspace.TranscriptSource.MANUAL) {
                OutlinedButton({
                    SnapshotCaptureService.stop(this@MainActivity)
                    SnapshotWorkspace.beginManualText()
                }) { Text(stringResource(R.string.import_text)) }
            }
            val captureInProgress = (state as? SnapshotWorkspace.State.Loading)?.capture == true
            OutlinedButton(
                onClick = {
                    if (screenRequest == null) {
                        val manager = getSystemService(MediaProjectionManager::class.java)
                        screenRequest = SnapshotWorkspace.prepareSourceRequest()
                        shareScreen.launch(manager.createScreenCaptureIntent())
                    }
                },
                enabled = !captureInProgress && screenRequest == null,
            ) { Text(stringResource(R.string.capture_screen)) }
            Text(stringResource(R.string.capture_disclosure), style = MaterialTheme.typography.bodySmall)
            when (val capture = state) {
                SnapshotWorkspace.State.Idle -> Unit
                is SnapshotWorkspace.State.Failure -> Text(stringResource(capture.reason))
                is SnapshotWorkspace.State.Loading -> {
                    Text(stringResource(if (capture.capture) R.string.capturing else R.string.image_preview))
                    if (capture.capture) {
                        OutlinedButton({
                            SnapshotWorkspace.clear()
                            SnapshotCaptureService.stop(this@MainActivity)
                        }) { Text(stringResource(R.string.stop_capture)) }
                    }
                }
                is SnapshotWorkspace.State.Preview -> {
                    Image(
                        capture.image.asImageBitmap(), stringResource(R.string.image_preview),
                        Modifier.fillMaxWidth().heightIn(max = 320.dp), contentScale = ContentScale.Fit,
                    )
                    Button({ recognize(capture) }) { Text(stringResource(R.string.recognize)) }
                }
                is SnapshotWorkspace.State.Recognizing -> Text(stringResource(R.string.recognizing))
                is SnapshotWorkspace.State.Transcript -> Transcript(capture)
            }
            if (state != SnapshotWorkspace.State.Idle) {
                OutlinedButton({ SnapshotWorkspace.clear(); SnapshotCaptureService.stop(this@MainActivity) }) {
                    Text(stringResource(R.string.clear))
                }
            }
            HorizontalDivider()
            Text(stringResource(R.string.keyboard_setup), style = MaterialTheme.typography.titleLarge)
            OutlinedButton({ startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) }) {
                Text(stringResource(R.string.enable_keyboard))
            }
            OutlinedButton({ getSystemService(InputMethodManager::class.java).showInputMethodPicker() }) {
                Text(stringResource(R.string.switch_keyboard))
            }
            var sample by remember { mutableStateOf("") }
            OutlinedTextField(sample, { sample = it }, label = { Text(stringResource(R.string.keyboard_try)) })
        }
    }

    @Composable
    private fun Transcript(capture: SnapshotWorkspace.State.Transcript) {
        var text by remember(capture.id) { mutableStateOf(capture.text) }
        var confirmed by remember(capture.id) { mutableStateOf<ConfirmedExcerpt?>(null) }
        var copied by remember(capture.id) { mutableStateOf(false) }
        val candidate = ConfirmedExcerpt.from(text)
        val label = if (capture.source == SnapshotWorkspace.TranscriptSource.MANUAL) R.string.manual_excerpt else R.string.excerpt
        OutlinedTextField(
            text,
            { text = it.take(16_384); confirmed = null; copied = false },
            label = { Text(stringResource(label)) },
            modifier = Modifier.fillMaxWidth(),
            maxLines = 6,
        )
        if (candidate == null && text.isNotBlank()) Text(stringResource(R.string.text_too_long))
        Button(
            { if (SnapshotWorkspace.isCurrentTranscript(capture.id)) confirmed = ConfirmedExcerpt.from(text) },
            enabled = candidate != null,
        ) { Text(stringResource(R.string.confirm)) }
        if (confirmed != null) {
            Text(stringResource(R.string.local_replies), style = MaterialTheme.typography.titleMedium)
            for (resource in listOf(R.string.reply_ack, R.string.reply_clarify)) {
                val reply = stringResource(resource)
                Text(reply)
                OutlinedButton({
                    if (confirmed != null && SnapshotWorkspace.isCurrentTranscript(capture.id)) {
                        val clip = ClipData.newPlainText(getString(R.string.app_name), reply)
                        if (Build.VERSION.SDK_INT >= 33) {
                            clip.description.extras = PersistableBundle().apply {
                                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                            }
                        }
                        getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
                        copied = true
                    }
                }) { Text(stringResource(R.string.copy_reply)) }
            }
            if (copied) Text(stringResource(R.string.copied))
        }
    }
}
