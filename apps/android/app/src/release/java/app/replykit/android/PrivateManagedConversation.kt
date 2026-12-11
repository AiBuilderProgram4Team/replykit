package app.replykit.android

import androidx.compose.runtime.Composable
import androidx.lifecycle.Lifecycle
import java.io.File

@Suppress("UNUSED_PARAMETER")
@Composable
internal fun PrivateManagedConversation(
    transcript: SnapshotWorkspace.State.Transcript,
    lifecycle: Lifecycle,
    cache: File,
    copy: (String) -> Unit,
) = Unit
