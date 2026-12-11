package app.replykit.android

import android.security.NetworkSecurityPolicy
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.Until
import com.google.android.gms.tasks.Tasks
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class AndroidSurfaceTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val app = instrumentation.targetContext
    private val device = UiDevice.getInstance(instrumentation)

    @Test fun bundledOcrReadsChineseAndEnglish() {
        val bitmap = Bitmap.createBitmap(960, 320, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        canvas.drawColor(Color.WHITE)
        val ink = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.BLACK
            textSize = 75f
        }
        canvas.drawText("你好，今天見面", 55f, 110f, ink)
        canvas.drawText("MEET AT THREE", 55f, 250f, ink)
        val reader = TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
        try {
            val text = Tasks.await(reader.process(InputImage.fromBitmap(bitmap, 0)), 25, TimeUnit.SECONDS).text
            assertTrue("Expected the Chinese phrase", text.contains("你好"))
            assertTrue("Expected the English phrase", text.contains("MEET AT THREE", ignoreCase = true))
        } finally {
            reader.close()
        }
    }

    @Test fun debugCleartextPolicyPermitsOnlyLiteralLoopback() {
        val policy = NetworkSecurityPolicy.getInstance()
        assertTrue(policy.isCleartextTrafficPermitted("127.0.0.1"))
        assertFalse(policy.isCleartextTrafficPermitted("192.0.2.1"))
        assertFalse(policy.isCleartextTrafficPermitted())
    }

    @Test fun keyboardTypesInAnotherPackageWithoutActivatingSend() {
        val keyboard = "app.replykit.android/.ReplyKitKeyboard"
        val previous = device.executeShellCommand("settings get secure default_input_method").trim()
        val showImeWithHardware = device.executeShellCommand("settings get secure show_ime_with_hard_keyboard").trim()
        try {
            device.executeShellCommand("settings put secure show_ime_with_hard_keyboard 1")
            device.executeShellCommand("ime enable $keyboard")
            device.executeShellCommand("ime set $keyboard")
            val host = "app.replykit.android.test/app.replykit.android.SyntheticEditorActivity"
            device.executeShellCommand("am start -W -n $host")
            check(device.wait(Until.hasObject(By.desc("Synthetic editor")), 8_000))
            device.findObject(By.desc("Synthetic editor")).click()
            val key = device.wait(Until.findObject(By.text("a").pkg(app.packageName)), 8_000)
            requireNotNull(key).click()
            assertTrue(device.wait(Until.hasObject(By.desc("Synthetic editor").text("a")), 3_000))
            assertTrue(device.hasObject(By.text("No send action")))
            assertFalse(device.hasObject(By.desc("New line").pkg(app.packageName)))
            device.findObject(By.desc("Delete").pkg(app.packageName)).click()
            assertTrue(device.wait(Until.gone(By.desc("Synthetic editor").text("a")), 3_000))
            assertTrue(device.hasObject(By.text("No send action")))
        } finally {
            if (previous != keyboard && previous.matches(Regex("[A-Za-z0-9_./]+")) && previous.contains("/")) {
                device.executeShellCommand("ime set $previous")
                device.executeShellCommand("ime disable $keyboard")
            }
            val restore = if (showImeWithHardware in setOf("0", "1")) {
                "put secure show_ime_with_hard_keyboard $showImeWithHardware"
            } else {
                "delete secure show_ime_with_hard_keyboard"
            }
            device.executeShellCommand("settings $restore")
        }
    }
}
