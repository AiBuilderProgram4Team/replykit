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
import android.os.BadParcelableException
import android.os.Build
import android.os.Bundle
import android.os.PersistableBundle
import android.os.SystemClock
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
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.UUID

class MainActivity : ComponentActivity() {
    private sealed interface SharedContent {
        data class Text(val excerpt: String) : SharedContent
        data class Image(val uri: Uri) : SharedContent
    }

    private class SharedReplacement(val content: SharedContent, val request: SourceRequestGate.Ticket)

    private var sharedReplacement by mutableStateOf<SharedReplacement?>(null)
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
        if (result.resultCode != Activity.RESULT_OK || grant == null) {
            SnapshotWorkspace.captureDenied()
            return@register
        }
        val id = SnapshotWorkspace.begin(capture = true)
        try {
            SnapshotCaptureService.start(this, id, grant)
            moveTaskToBack(true)
        } catch (_: RuntimeException) {
            SnapshotWorkspace.failure(id, R.string.capture_unavailable)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        val launch = intent
        if (launch.action == Intent.ACTION_SEND || launch.action == Intent.ACTION_SEND_MULTIPLE) {
            setIntent(Intent(Intent.ACTION_MAIN).setComponent(componentName))
            if (savedInstanceState == null) receiveShare(launch)
        }
        setContent {
            val scheme = if (isSystemInDarkTheme()) {
                darkColorScheme(primary = Color(0xFFABDAC4))
            } else {
                lightColorScheme(primary = Color(0xFF235744), background = Color(0xFFF7F8EF))
            }
            MaterialTheme(colorScheme = scheme) {
                Surface(modifier = Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    Workspace()
                    SharedReplacementDialog()
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receiveShare(intent)
    }

    override fun onResume() {
        super.onResume()
        SnapshotWorkspace.expireIfNeeded()
        if (sharedReplacement?.let { SystemClock.elapsedRealtime() >= it.request.expiresAt } == true) {
            sharedReplacement = null
        }
    }

    private fun receiveShare(intent: Intent) {
        if (intent.action != Intent.ACTION_SEND) return
        val content = if (intent.type == "text/plain") {
            readSharedConversation(intent)?.let(SharedContent::Text)
        } else if (intent.type?.startsWith("image/") == true) {
            readSharedImage(intent)?.let(SharedContent::Image)
        } else null
        if (content == null) return

        SnapshotWorkspace.expireIfNeeded()
        when (SnapshotWorkspace.state.value) {
            SnapshotWorkspace.State.Idle, is SnapshotWorkspace.State.Failure -> openSharedContent(content)
            else -> sharedReplacement = SharedReplacement(content, SnapshotWorkspace.prepareSourceRequest())
        }
    }

    private fun readSharedConversation(intent: Intent): String? {
        try {
            if (intent.data != null || intent.hasExtra(Intent.EXTRA_STREAM)) return null
            val clip = intent.clipData
            if (clip != null && clip.itemCount != 1) return null
            val item = clip?.getItemAt(0)
            if (item?.uri != null || item?.intent != null) return null
            val extra = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)
            if (extra == null && intent.hasExtra(Intent.EXTRA_TEXT)) return null
            val inlineText = item?.text
            if ((extra?.length ?: 0) > ConfirmedExcerpt.MAX_UTF8_BYTES ||
                (inlineText?.length ?: 0) > ConfirmedExcerpt.MAX_UTF8_BYTES
            ) return null
            val text = extra?.toString()
            val mirrored = inlineText?.toString()
            if (text != null && mirrored != null && text != mirrored) return null
            return (text ?: mirrored)?.let(ConfirmedExcerpt::from)?.text
        } catch (_: BadParcelableException) {
            return null
        }
    }

    private fun openSharedContent(content: SharedContent) {
        when (content) {
            is SharedContent.Text -> {
                sharedReplacement = null
                SnapshotCaptureService.stop(this)
                SnapshotWorkspace.beginManualText(content.excerpt)
            }
            is SharedContent.Image -> openImage(content.uri)
        }
    }

    private fun resolveSharedContent(replacement: SharedReplacement, accept: Boolean) {
        if (sharedReplacement !== replacement) return
        sharedReplacement = null
        if (SnapshotWorkspace.claimSourceRequest(replacement.request) && accept) {
            openSharedContent(replacement.content)
        }
    }

    @Composable
    private fun SharedReplacementDialog() {
        val replacement = sharedReplacement ?: return
        LaunchedEffect(replacement.request) {
            delay((replacement.request.expiresAt - SystemClock.elapsedRealtime()).coerceAtLeast(0))
            resolveSharedContent(replacement, accept = false)
        }
        val detail = when (replacement.content) {
            is SharedContent.Text -> R.string.replace_shared_detail
            is SharedContent.Image -> R.string.replace_shared_image_detail
        }
        AlertDialog(
            onDismissRequest = { resolveSharedContent(replacement, accept = false) },
            title = { Text(stringResource(R.string.replace_shared_title)) },
            text = { Text(stringResource(detail)) },
            confirmButton = {
                TextButton({ resolveSharedContent(replacement, accept = true) }) {
                    Text(stringResource(R.string.replace_shared_confirm))
                }
            },
            dismissButton = {
                TextButton({ resolveSharedContent(replacement, accept = false) }) {
                    Text(stringResource(R.string.replace_shared_cancel))
                }
            },
        )
    }

    @Suppress("DEPRECATION")
    private fun readSharedImage(intent: Intent): Uri? {
        try {
            val uri = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else intent.getParcelableExtra<android.os.Parcelable>(Intent.EXTRA_STREAM) as? Uri
            if (uri?.scheme != "content" || intent.data?.let { it != uri } == true) return null
            intent.clipData?.let { clip ->
                if (clip.itemCount != 1) return null
                val item = clip.getItemAt(0)
                if (item.uri != uri || item.intent != null) return null
            }
            return uri
        } catch (_: BadParcelableException) {
            return null
        }
    }

    private fun openImage(uri: Uri) {
        sharedReplacement = null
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
        var copied by remember(capture.id, capture.revision) { mutableStateOf(false) }
        val focus = LocalFocusManager.current
        val keyboard = LocalSoftwareKeyboardController.current
        val candidate = ConfirmedExcerpt.from(capture.text)
        val label = if (capture.source == SnapshotWorkspace.TranscriptSource.MANUAL) R.string.manual_excerpt else R.string.excerpt
        OutlinedTextField(
            capture.text,
            { if (lifecycle.currentState == Lifecycle.State.RESUMED) SnapshotWorkspace.editTranscript(capture.id, it) },
            label = { Text(stringResource(label)) },
            modifier = Modifier.fillMaxWidth(),
            maxLines = 6,
        )
        if (candidate == null && capture.text.isNotBlank()) Text(stringResource(R.string.text_too_long))
        Button(
            onClick = {
                if (lifecycle.currentState == Lifecycle.State.RESUMED &&
                    SnapshotWorkspace.confirmTranscript(capture.id, capture.revision)
                ) {
                    focus.clearFocus()
                    keyboard?.hide()
                }
            },
            enabled = candidate != null,
        ) { Text(stringResource(R.string.confirm)) }
        if (capture.confirmed) {
            val copyCurrent: (String) -> Unit = { reply ->
                if (lifecycle.currentState == Lifecycle.State.RESUMED &&
                    SnapshotWorkspace.canCopyTranscript(capture.id, capture.revision)
                ) {
                    val clip = ClipData.newPlainText(getString(R.string.app_name), reply)
                    if (Build.VERSION.SDK_INT >= 33) {
                        clip.description.extras = PersistableBundle().apply {
                            putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                        }
                    }
                    getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
                    copied = true
                }
            }
            PrivateManagedConversation(capture, lifecycle, cacheDir, copyCurrent)
            Text(stringResource(R.string.local_replies), style = MaterialTheme.typography.titleMedium)
            for (resource in listOf(R.string.reply_ack, R.string.reply_clarify)) {
                val reply = stringResource(resource)
                Text(reply)
                OutlinedButton({ copyCurrent(reply) }) { Text(stringResource(R.string.copy_reply)) }
            }
            if (copied) Text(stringResource(R.string.copied))
        }
    }
}
