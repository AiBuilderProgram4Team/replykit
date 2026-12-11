package app.replykit.android

import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

class RuntimeFixtureActivity : ComponentActivity() {
    private var workspaceRequest: Job? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        val port = intent.getIntExtra("runtime_port", 0)
        val token = intent.getStringExtra("runtime_token")
        val managed = intent.getBooleanExtra("managed_workspace_fixture", false)
        intent.removeExtra("runtime_token")
        intent.removeExtra("runtime_port")
        intent.removeExtra("managed_workspace_fixture")
        if (managed) {
            showManagedFixture(port, token)
            return
        }
        val setup = token?.takeIf { runCatching { RuntimeFixture.route(port, it) }.isSuccess }
        val fixture = runCatching {
            assets.open("runtime-execute.json").bufferedReader().use { RuntimeFixture.from(it.readText()) }
        }.getOrNull()

        setContent {
            MaterialTheme {
                Surface {
                    var ready by remember { mutableStateOf(setup != null && fixture != null) }
                    var notice by remember { mutableStateOf(if (ready) "" else "Local test gateway setup is missing.") }
                    var replies by remember { mutableStateOf(emptyList<RuntimeFixture.Reply>()) }
                    Column(
                        Modifier.fillMaxSize().safeDrawingPadding().verticalScroll(rememberScrollState()).padding(24.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Text("Runtime fixture", style = MaterialTheme.typography.headlineMedium)
                        if (fixture != null) Text(fixture.excerpt)
                        Button(enabled = ready, onClick = {
                            if (fixture == null || setup == null || !ready) return@Button
                            ready = false
                            notice = "Waiting for the local fixture gateway."
                            lifecycleScope.launch {
                                try {
                                    replies = fixture.execute(port, setup)
                                    notice = "Synthetic runtime replies"
                                } catch (failure: Exception) {
                                    if (failure is CancellationException) throw failure
                                    notice = "The local gateway did not return a valid fixture reply."
                                }
                            }
                        }) { Text("Run synthetic runtime reply") }
                        if (notice.isNotEmpty()) Text(notice)
                        for (reply in replies) {
                            Text(reply.strategy, style = MaterialTheme.typography.titleMedium)
                            Text(reply.text)
                            Text(reply.tradeoff)
                        }
                    }
                }
            }
        }
    }

    override fun onStop() {
        workspaceRequest?.cancel()
        super.onStop()
    }

    private fun showManagedFixture(port: Int, token: String?) {
        val gateway = token?.let { runCatching { ManagedWorkspaceGateway.fixture(port, it) }.getOrNull() }
        setContent {
            MaterialTheme {
                Surface {
                    var dispatched by remember { mutableStateOf(false) }
                    var workspace by remember { mutableStateOf<ManagedWorkspaceGateway.Workspace?>(null) }
                    var notice by remember { mutableStateOf(if (gateway == null) "Local managed fixture setup is missing." else "") }
                    Column(
                        Modifier.fillMaxSize().safeDrawingPadding().verticalScroll(rememberScrollState()).padding(24.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Text("Managed workspace fixture", style = MaterialTheme.typography.headlineMedium)
                        Text(ManagedWorkspaceGateway.PRACTICE_EXCERPT)
                        Button(enabled = gateway != null && !dispatched, onClick = {
                            if (gateway == null || dispatched || lifecycle.currentState != Lifecycle.State.RESUMED) return@Button
                            dispatched = true
                            notice = "Waiting for the local managed gateway."
                            workspaceRequest = lifecycleScope.launch {
                                try {
                                    val result = gateway.generatePractice()
                                    if (lifecycle.currentState == Lifecycle.State.RESUMED) {
                                        workspace = result
                                        notice = "Synthetic managed workspace"
                                    } else {
                                        notice = "The managed fixture ended."
                                    }
                                } catch (cancelled: CancellationException) {
                                    notice = "The managed fixture ended."
                                    throw cancelled
                                } catch (_: Exception) {
                                    notice = "The local gateway did not return a valid managed workspace."
                                }
                            }
                        }) { Text("Run synthetic managed workspace") }
                        if (notice.isNotEmpty()) Text(notice)
                        workspace?.let { result ->
                            Text("Reply", style = MaterialTheme.typography.titleMedium)
                            for (candidate in result.candidates) {
                                Text(candidate.strategy)
                                Text(candidate.text)
                                Text(candidate.tradeoff)
                            }
                            Text("Understanding", style = MaterialTheme.typography.titleMedium)
                            Text(result.understanding.summary)
                            Text(result.understanding.uncertainty)
                            Text("Draft", style = MaterialTheme.typography.titleMedium)
                            Text(result.draft.text)
                            Text(result.draft.note)
                            Text("Follow-up preview", style = MaterialTheme.typography.titleMedium)
                            Text(result.followUp.question)
                            Text(result.followUp.answer)
                        }
                    }
                }
            }
        }
    }
}
