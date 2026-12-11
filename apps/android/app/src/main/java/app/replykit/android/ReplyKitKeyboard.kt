package app.replykit.android

import android.inputmethodservice.InputMethodService
import android.os.Build
import android.text.InputType
import android.view.View
import android.view.WindowInsets
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.LinearLayout

class ReplyKitKeyboard : InputMethodService() {
    private lateinit var panel: LinearLayout
    private var uppercase = false
    private var symbols = false

    override fun onCreateInputView(): View {
        val navigationPadding = (24 * resources.displayMetrics.density).toInt()
        panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(4, 4, 4, navigationPadding)
            setOnApplyWindowInsetsListener { view, insets ->
                view.setPadding(4, 4, 4, maxOf(navigationPadding, navigationInset(insets)))
                insets
            }
        }
        drawKeys()
        return panel
    }

    @Suppress("DEPRECATION")
    private fun navigationInset(insets: WindowInsets): Int = if (Build.VERSION.SDK_INT >= 30) {
        insets.getInsets(WindowInsets.Type.navigationBars()).bottom
    } else {
        insets.systemWindowInsetBottom
    }

    override fun onStartInputView(info: android.view.inputmethod.EditorInfo?, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        uppercase = false
        symbols = false
        if (::panel.isInitialized) drawKeys()
    }

    private fun drawKeys() {
        panel.removeAllViews()
        val rows = if (symbols) listOf("1234567890", "@#%&-+()", "!?.,:/") else listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")
        for (characters in rows) {
            val row = row()
            for (character in characters) {
                val letter = if (uppercase) character.uppercase() else character.toString()
                row.key(letter) {
                    currentInputConnection?.commitText(letter, 1)
                    if (uppercase) {
                        uppercase = false
                        drawKeys()
                    }
                }
            }
        }
        val bottom = row()
        bottom.key("🌐", description = getString(R.string.switch_keyboard)) {
            getSystemService(InputMethodManager::class.java).showInputMethodPicker()
        }
        bottom.key(if (symbols) "ABC" else "123") {
            symbols = !symbols
            drawKeys()
        }
        bottom.key("⇧", description = getString(R.string.keyboard_shift)) {
            uppercase = !uppercase
            drawKeys()
        }
        bottom.key(getString(R.string.keyboard_space), weight = 3f) {
            currentInputConnection?.commitText(" ", 1)
        }
        bottom.key("⌫", description = getString(R.string.keyboard_delete)) {
            currentInputConnection?.deleteSurroundingTextInCodePoints(1, 0)
        }
        val inputType = currentInputEditorInfo?.inputType ?: 0
        val multiline = (inputType and InputType.TYPE_MASK_CLASS) == InputType.TYPE_CLASS_TEXT &&
            (inputType and InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0
        KeyboardEntry.newLine(multiline)?.let { newLine ->
            bottom.key("↵", description = getString(R.string.keyboard_enter)) {
                currentInputConnection?.commitText(newLine, 1)
            }
        }
    }

    private fun row(): LinearLayout = LinearLayout(this).also(panel::addView)

    private fun LinearLayout.key(label: String, weight: Float = 1f, description: String? = null, press: () -> Unit) {
        val button = Button(context).apply {
            text = label
            contentDescription = description
            isAllCaps = false
            minimumWidth = 0
            minWidth = 0
            setPadding(0, 0, 0, 0)
            setOnClickListener { press() }
        }
        addView(button, LinearLayout.LayoutParams(0, (48 * resources.displayMetrics.density).toInt(), weight))
    }
}
