package app.replykit.android;

import android.app.Activity;
import android.os.Bundle;
import android.text.InputType;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

public class SyntheticEditorActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (getIntent().getBooleanExtra("secure", false)) {
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        }
        TextView label = new TextView(this);
        label.setText("No send action");
        label.setTextSize(34);
        EditText editor = new EditText(this);
        editor.setContentDescription("Synthetic editor");
        editor.setSingleLine(true);
        editor.setInputType(InputType.TYPE_CLASS_TEXT);
        editor.setImeOptions(EditorInfo.IME_ACTION_SEND);
        editor.setOnEditorActionListener((view, action, event) -> {
            label.setText("Unexpected send");
            return true;
        });
        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);
        layout.setPadding(30, 140, 30, 20);
        layout.addView(label);
        layout.addView(editor);
        setContentView(layout);
        editor.requestFocus();
    }
}
