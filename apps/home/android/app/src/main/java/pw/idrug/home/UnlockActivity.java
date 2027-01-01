package pw.idrug.home;

import android.content.Intent;
import android.graphics.Typeface;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.view.Gravity;
import android.view.WindowManager;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import androidx.activity.EdgeToEdge;
import androidx.activity.OnBackPressedCallback;
import androidx.appcompat.app.AppCompatActivity;
import com.google.android.material.button.MaterialButton;

/** Never accepts an externally supplied next screen. */
public final class UnlockActivity extends AppCompatActivity {
    private CancellationSignal request;
    private MaterialButton open;
    private TextView message;
    private int dp(int value) {return Math.round(value * getResources().getDisplayMetrics().density);}

    @Override protected void onCreate(Bundle state) {
        EdgeToEdge.enable(this);
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        LinearLayout body = new LinearLayout(this);
        body.setOrientation(LinearLayout.VERTICAL);
        body.setBackgroundColor(getColor(R.color.background));
        body.setGravity(Gravity.CENTER);
        body.setPadding(dp(28),dp(32),dp(28),dp(32));
        ImageView mark = new ImageView(this);
        mark.setImageResource(R.drawable.np_shield);
        mark.setColorFilter(getColor(R.color.primary));
        body.addView(mark,dp(52),dp(52));
        TextView title = new TextView(this);
        title.setPadding(0,dp(20),0,dp(8));
        title.setText(R.string.app_name);
        title.setTextColor(getColor(R.color.ink));
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextSize(27);
        body.addView(title);
        message = new TextView(this);
        message.setTextColor(getColor(R.color.muted));
        message.setTextSize(16);
        message.setGravity(Gravity.CENTER);
        message.setText("Доступ к домашней сети защищён");
        message.setPadding(0,0,0,dp(22));
        body.addView(message);
        open = new MaterialButton(this);
        open.setText("Разблокировать");
        open.setMinHeight(dp(54));
        open.setAllCaps(false);
        open.setOnClickListener(v -> authenticate());
        body.addView(open);
        setContentView(body);
        getOnBackPressedDispatcher().addCallback(this, new OnBackPressedCallback(true) {
            @Override public void handleOnBackPressed() { moveTaskToBack(true); }
        });
        body.post(this::authenticate);
    }

    private void authenticate() {
        if (isFinishing() || isDestroyed() || request != null) return;
        if (!HomeLock.enabled(this)) { exitLock(); return; }
        open.setEnabled(false);
        request = HomeLock.authenticate(this, "Вход в iDrug Home", this::exitLock, error -> {
            request = null;
            message.setText(error);
            open.setEnabled(true);
        });
    }

    private void exitLock() {
        HomeLock.unlock(this);
        if (getIntent().getBooleanExtra("restart", false) || isTaskRoot()) {
            startActivity(new Intent(this, MainActivity.class));
        }
        finish();
    }

    @Override protected void onDestroy() {
        if (request != null) request.cancel();
        super.onDestroy();
    }
}
