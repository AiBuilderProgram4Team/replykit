package app.replykit.android

import android.content.ClipData
import android.content.ContentValues
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.provider.MediaStore
import android.text.SpannableString
import android.text.style.StyleSpan
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleCallback
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import androidx.test.uiautomator.By
import androidx.test.uiautomator.BySelector
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiObject2
import androidx.test.uiautomator.Until
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class SharedConversationImportTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val app = instrumentation.targetContext
    private val device = UiDevice.getInstance(instrumentation)
    private val original = "SYNTHETIC: Keep the station plan."
    private val shared = "SYNTHETIC: Meet Friday instead?"
    private val replacePrompt = app.getString(R.string.replace_shared_title)

    @Test fun chooserOpensAnUnconfirmedEditorAndRecreationDoesNotReplayTheShare() {
        openEmptyWorkspace()
        val intent = Intent(Intent.ACTION_SEND)
            .setType("text/plain")
            .putExtra(Intent.EXTRA_TEXT, shared)
            .putExtra(Intent.EXTRA_TITLE, "Synthetic share title")
        intent.clipData = ClipData.newPlainText("Synthetic fixture", shared)
        app.startActivity(Intent.createChooser(intent, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val chooserTarget = By.res("android:id/text1").pkg("com.android.intentresolver")
            .text(app.getString(R.string.app_name))
        val target = checkNotNull(device.wait(Until.findObject(chooserTarget), 6_000)) {
            "ReplyKit is missing from the Android text share menu"
        }
        target.click()

        assertText(shared)
        assertEquals(app.packageName, device.currentPackageName)
        assertNoSuggestions()
        visible(app.getString(R.string.confirm)).click()
        visible(app.getString(R.string.reply_ack))
        visible(app.getString(R.string.reply_clarify))
        visible(app.getString(R.string.clear)).click()
        assertNoSuggestions()
        val originalActivity = activeWorkspace()
        try {
            device.setOrientationLandscape()
            visible(app.getString(R.string.workspace))
            device.waitForIdle()
            assertNotSame(originalActivity, activeWorkspace())
            assertFalse(device.hasObject(By.text(shared)))
            assertFalse(device.hasObject(By.text(app.getString(R.string.confirm))))
        } finally {
            device.setOrientationNatural()
            device.unfreezeRotation()
        }
    }

    @Test fun warmShareRequiresReplacementAndInvalidPayloadsCannotOverwriteTheDraft() {
        openEmptyWorkspace()
        visible(app.getString(R.string.import_text)).click()
        editor().text = original
        assertText(original)

        val invalidPayloads = listOf(
            send(" "),
            send("字".repeat(800)),
            send(shared).setAction(Intent.ACTION_SEND_MULTIPLE),
            send(shared).setType("text/html"),
            send(shared).putExtra(Intent.EXTRA_STREAM, Uri.parse("content://synthetic.invalid/unread")),
            send(shared).apply { clipData = ClipData.newPlainText("Conflicting fixture", original) },
            send(shared).apply {
                clipData = ClipData.newPlainText("Two items", shared)
                clipData!!.addItem(ClipData.Item(original))
            },
        )
        for (payload in invalidPayloads) {
            app.startActivity(payload)
            assertText(original)
            assertFalse(device.hasObject(By.text(replacePrompt)))
        }

        app.startActivity(send(shared))
        visible(replacePrompt)
        visible(app.getString(R.string.replace_shared_cancel)).click()
        assertText(original)
        assertNoSuggestions()

        val styledText = SpannableString(shared).apply { setSpan(StyleSpan(Typeface.BOLD), 0, 9, 0) }
        app.startActivity(send(null).apply { clipData = ClipData.newPlainText("Synthetic fixture", styledText) })
        visible(replacePrompt)
        visible(app.getString(R.string.replace_shared_confirm)).click()
        assertText(shared)
        assertNoSuggestions()
        visible(app.getString(R.string.confirm)).click()
        visible(app.getString(R.string.reply_ack))
        visible(app.getString(R.string.reply_clarify))
    }

    @Test fun cancelFromASecondActivityPreservesTheExactEditedConversation() {
        openEmptyWorkspace()
        app.startActivity(send(original))
        assertText(original)
        val firstActivity = activeWorkspace()
        val edited = "SYNTHETIC: My unsaved draft."
        editor().text = edited
        assertText(edited)
        assertNoSuggestions()

        val recreated = CountDownLatch(1)
        val monitor = ActivityLifecycleMonitorRegistry.getInstance()
        val resumed = ActivityLifecycleCallback { activity, stage ->
            if (activity is MainActivity && activity !== firstActivity && stage == Stage.RESUMED) recreated.countDown()
        }
        instrumentation.runOnMainSync {
            monitor.addLifecycleCallback(resumed)
            firstActivity.recreate()
        }
        try {
            assertTrue("A fresh MainActivity should resume", recreated.await(5, TimeUnit.SECONDS))
        } finally {
            instrumentation.runOnMainSync { monitor.removeLifecycleCallback(resumed) }
        }
        assertNotSame(firstActivity, activeWorkspace())
        app.startActivity(send(shared))
        visible(replacePrompt)
        visible(app.getString(R.string.replace_shared_cancel)).click()
        assertText(edited)
        assertNoSuggestions()
    }

    @Test fun sharedScreenshotReplacesTheDraftOnlyAfterApproval() {
        openEmptyWorkspace()
        visible(app.getString(R.string.import_text)).click()
        editor().text = original
        visible(app.getString(R.string.confirm)).click()
        visible(app.getString(R.string.reply_ack))

        val resolver = app.contentResolver
        val uri = checkNotNull(resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, "replykit-synthetic-share-${java.util.UUID.randomUUID()}.png")
            put(MediaStore.Images.Media.MIME_TYPE, "image/png")
        }))
        try {
            val image = Bitmap.createBitmap(64, 64, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.WHITE) }
            try {
                checkNotNull(resolver.openOutputStream(uri)).use { assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
            } finally {
                image.recycle()
            }

            val send = Intent(Intent.ACTION_SEND).setClass(app, MainActivity::class.java).setType("image/png")
                .putExtra(Intent.EXTRA_STREAM, uri)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .apply { clipData = ClipData.newUri(resolver, "Synthetic screenshot", uri) }
            app.startActivity(send)
            visible(replacePrompt)
            visible(app.getString(R.string.replace_shared_cancel)).click()
            assertText(original)
            visible(app.getString(R.string.reply_ack))

            app.startActivity(send)
            visible(replacePrompt)
            visible(app.getString(R.string.replace_shared_confirm)).click()
            visible(app.getString(R.string.recognize))
            assertTrue(device.wait(Until.gone(editorSelector()), 5_000))
            assertNoSuggestions()
        } finally {
            resolver.delete(uri, null, null)
        }
    }

    private fun openEmptyWorkspace() {
        app.startActivity(Intent(app, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK))
        visible(app.getString(R.string.workspace))
        device.findObject(By.text(app.getString(R.string.clear)).pkg(app.packageName))?.click()
        assertTrue(device.wait(Until.gone(editorSelector()), 5_000))
        assertNoSuggestions()
    }

    private fun activeWorkspace(): MainActivity {
        var activity: MainActivity? = null
        instrumentation.runOnMainSync {
            activity = ActivityLifecycleMonitorRegistry.getInstance()
                .getActivitiesInStage(Stage.RESUMED).filterIsInstance<MainActivity>().singleOrNull()
        }
        return checkNotNull(activity) { "ReplyKit workspace is not resumed" }
    }

    private fun send(text: String?): Intent = Intent(Intent.ACTION_SEND)
        .setClass(app, MainActivity::class.java)
        .setType("text/plain")
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        .apply { if (text != null) putExtra(Intent.EXTRA_TEXT, text) }

    private fun editorSelector(): BySelector = By.clazz("android.widget.EditText")
        .pkg(app.packageName)
        .hasChild(By.text(app.getString(R.string.manual_excerpt)))

    private fun editor(): UiObject2 = checkNotNull(device.wait(Until.findObject(editorSelector()), 5_000))

    private fun assertText(text: String) {
        val matchingEditor = device.wait(Until.findObject(editorSelector().text(text)), 5_000)
        assertEquals(text, matchingEditor?.text)
    }

    private fun assertNoSuggestions() {
        assertFalse(device.hasObject(By.text(app.getString(R.string.local_replies))))
        assertFalse(device.hasObject(By.text(app.getString(R.string.copy_reply))))
    }

    private fun visible(text: String): UiObject2 =
        checkNotNull(device.wait(Until.findObject(By.text(text).pkg(app.packageName)), 5_000)) { "Control not found: $text" }
}
