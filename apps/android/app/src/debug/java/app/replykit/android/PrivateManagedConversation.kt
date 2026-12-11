package app.replykit.android

import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

private object DebugManagedEnrollment {
    private var current: ConfirmedWorkspaceSession? = null

    @Synchronized
    fun load(cache: File): ConfirmedWorkspaceSession? {
        val file = cache.resolve("replykit-managed-test.json")
        if (file.isFile) {
            val parsed = runCatching {
                file.inputStream().buffered().use { input ->
                    val data = ByteArray(16_385)
                    var size = 0
                    while (size < data.size) {
                        val count = input.read(data, size, data.size - size)
                        if (count < 0) break
                        size += count
                    }
                    require(size in 1..16_384)
                    ConfirmedWorkspaceSession.fromJson(data.decodeToString(endIndex = size, throwOnInvalidSequence = true))
                }
            }.getOrNull()
            current = if (file.delete()) parsed else null
        }
        val candidate = current?.takeIf { it.isCurrent() }
        current = candidate
        return candidate
    }
}

@Composable
internal fun PrivateManagedConversation(
    transcript: SnapshotWorkspace.State.Transcript,
    lifecycle: Lifecycle,
    cache: File,
    copy: (String) -> Unit,
) {
    var enrollment by remember(transcript.id, transcript.revision) { mutableStateOf<ConfirmedWorkspaceSession?>(null) }
    LaunchedEffect(transcript.id, transcript.revision) {
        enrollment = withContext(Dispatchers.IO) { DebugManagedEnrollment.load(cache) }
    }
    val session = enrollment ?: return
    LaunchedEffect(session.revision) {
        delay(session.remainingMillis())
        enrollment = null
    }

    val scope = rememberCoroutineScope()
    var request by remember(transcript.id, transcript.revision, session.revision) { mutableStateOf<Job?>(null) }
    var workspace by remember(transcript.id, transcript.revision, session.revision) {
        mutableStateOf<ManagedWorkspaceGateway.Workspace?>(null)
    }
    var failed by remember(transcript.id, transcript.revision, session.revision) { mutableStateOf(false) }
    fun current(): Boolean = lifecycle.currentState == Lifecycle.State.RESUMED &&
        enrollment === session && session.isCurrent() &&
        SnapshotWorkspace.canCopyTranscript(transcript.id, transcript.revision)

    DisposableEffect(lifecycle, transcript.id, transcript.revision, session.revision) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) {
                request?.cancel()
                workspace = null
                failed = false
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            request?.cancel()
        }
    }

    Text(stringResource(R.string.private_managed_disclosure, session.origin), style = MaterialTheme.typography.bodySmall)
    Button(enabled = request == null, onClick = {
        if (request != null || !current()) return@Button
        workspace = null
        failed = false
        val attempt = scope.launch(start = CoroutineStart.LAZY) {
            try {
                val result = session.generateConfirmed(transcript.text) {
                    withContext(Dispatchers.Main.immediate) { current() }
                }
                if (current()) workspace = result
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                if (current()) failed = true
            } finally {
                request = null
            }
        }
        request = attempt
        attempt.start()
    }) { Text(stringResource(R.string.private_managed_action)) }
    if (request != null) Text(stringResource(R.string.private_managed_waiting))
    if (failed) Text(stringResource(R.string.private_managed_failed))
    workspace?.let { result ->
        Text(stringResource(R.string.private_managed_reply), style = MaterialTheme.typography.titleMedium)
        for (candidate in result.candidates) {
            Text(candidate.strategy)
            Text(candidate.text)
            candidate.possibleReaction?.let { Text(it) }
            Text(candidate.tradeoff)
            OutlinedButton({ if (workspace === result && current()) copy(candidate.text) }) {
                Text(stringResource(R.string.copy_reply))
            }
        }
        Text(stringResource(R.string.private_managed_understanding), style = MaterialTheme.typography.titleMedium)
        Text(result.understanding.summary)
        Text(result.understanding.uncertainty)
        for (reading in result.interpretations) {
            Text(reading.title)
            Text(reading.reading)
            Text(reading.basis)
            Text(reading.uncertainty)
        }
        Text(stringResource(R.string.private_managed_draft), style = MaterialTheme.typography.titleMedium)
        Text(result.draft.text)
        Text(result.draft.note)
        Text(stringResource(R.string.private_managed_followup), style = MaterialTheme.typography.titleMedium)
        Text(result.followUp.question)
        Text(result.followUp.answer)
    }
}
