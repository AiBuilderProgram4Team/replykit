package app.replykit.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.view.KeyEvent
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiObject2
import androidx.test.uiautomator.Until
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ManualConversationImportTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val app = instrumentation.targetContext
    private val device = UiDevice.getInstance(instrumentation)

    @Test fun manualConversationRequiresConfirmationAndEditsClearSuggestions() {
        launchWorkspace()
        val editor = openEmptyEditor()
        visible(app.getString(R.string.confirm)).click()
        assertNoSuggestions()
        editor.text = "SYNTHETIC: Meet at the station tomorrow?"
        assertNoSuggestions()
        visible(app.getString(R.string.confirm)).click()
        visible(app.getString(R.string.reply_ack))
        visible(app.getString(R.string.reply_clarify))

        val revised = editable()
        revised.text = "SYNTHETIC: Meet Friday instead?"
        assertTrue(device.wait(Until.gone(By.text(app.getString(R.string.local_replies))), 5_000))
        visible(app.getString(R.string.confirm)).click()
        visible(app.getString(R.string.reply_ack))
        visible(app.getString(R.string.reply_clarify))

        editable().text = " "
        visible(app.getString(R.string.confirm)).click()
        assertNoSuggestions()
        visible(app.getString(R.string.clear)).click()
        assertTrue(device.wait(Until.gone(By.text(app.getString(R.string.confirm))), 5_000))
        openEmptyEditor()
        visible(app.getString(R.string.confirm)).click()
        assertNoSuggestions()
    }

    @Test fun clipboardTextIsImportedOnlyAfterAnExplicitEditorPaste() {
        launchWorkspace()
        visible(app.getString(R.string.workspace))
        instrumentation.runOnMainSync {
            val clipboard = app.getSystemService(ClipboardManager::class.java)
            clipboard.setPrimaryClip(ClipData.newPlainText("Synthetic test", "SYNTHETIC: Please confirm the time."))
        }
        val editor = openEmptyEditor()
        visible(app.getString(R.string.confirm)).click()
        assertNoSuggestions()
        editor.click()
        assertTrue(device.pressKeyCode(KeyEvent.KEYCODE_V, KeyEvent.META_CTRL_ON))
        assertTrue(device.wait(Until.hasObject(By.clazz("android.widget.EditText")
            .text("SYNTHETIC: Please confirm the time.").pkg(app.packageName)), 5_000))
        assertNull(device.findObject(By.text(app.getString(R.string.local_replies))))
    }

    @Test fun cancellingScreenConsentKeepsTheEditedConversation() {
        launchWorkspace()
        cancelScreenConsent()
        visible(app.getString(R.string.capture_denied))

        val edited = "SYNTHETIC: Keep the Friday plan."
        openEmptyEditor().text = edited
        cancelScreenConsent()

        assertTrue("The edited draft should survive denied capture", device.wait(Until.hasObject(
            By.clazz("android.widget.EditText").text(edited).pkg(app.packageName),
        ), 5_000))
        assertNoSuggestions()
        visible(app.getString(R.string.confirm)).click()
        visible(app.getString(R.string.reply_ack))
        visible(app.getString(R.string.reply_clarify))
        cancelScreenConsent()
        visible(app.getString(R.string.reply_ack))
        visible(app.getString(R.string.reply_clarify))
    }

    private fun cancelScreenConsent() {
        visible(app.getString(R.string.capture_screen)).click()
        val cancel = By.res("android:id/button2").pkg("com.android.systemui")
        checkNotNull(device.wait(Until.findObject(cancel), 5_000)).click()
        visible(app.getString(R.string.workspace))
    }

    private fun launchWorkspace() {
        app.startActivity(Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK))
        visible(app.getString(R.string.workspace))
        device.findObject(By.text(app.getString(R.string.clear)).pkg(app.packageName))?.click()
    }

    private fun openEmptyEditor(): UiObject2 {
        visible(app.getString(R.string.import_text)).click()
        visible(app.getString(R.string.manual_excerpt))
        val editor = editable()
        assertFalse(editor.text.orEmpty().contains("SYNTHETIC"))
        return editor
    }

    private fun editable(): UiObject2 =
        checkNotNull(device.wait(Until.findObject(By.clazz("android.widget.EditText").pkg(app.packageName)), 5_000))

    private fun assertNoSuggestions() {
        assertTrue(device.wait(Until.gone(By.text(app.getString(R.string.local_replies))), 5_000))
        assertNull(device.findObject(By.text(app.getString(R.string.copy_reply))))
    }

    private fun visible(text: String): UiObject2 =
        checkNotNull(device.wait(Until.findObject(By.text(text).pkg(app.packageName)), 5_000)) { "Control not found: $text" }
}
