package pw.idrug.home;

import android.app.Activity;
import android.app.Application;
import android.app.KeyguardManager;
import android.content.Context;
import android.content.Intent;
import android.hardware.biometrics.BiometricManager;
import android.hardware.biometrics.BiometricPrompt;
import android.os.Build;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.view.WindowManager;
import android.widget.Toast;

/** Process-local grant. Android owns the challenge and the device credential. */
public final class HomeLock extends Application implements Application.ActivityLifecycleCallbacks {
    private static final String STORE = "local-protection";
    private int visible;
    private boolean granted;

    @Override public void onCreate() {
        super.onCreate();
        registerActivityLifecycleCallbacks(this);
    }

    static boolean enabled(Context context) {
        return context.getSharedPreferences(STORE, MODE_PRIVATE).getBoolean("enabled", false);
    }

    static boolean allowCreate(Activity activity) {
        if (!enabled(activity) || ((HomeLock) activity.getApplication()).granted) return true;
        activity.startActivity(new Intent(activity, UnlockActivity.class)
                .putExtra("restart", true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TASK));
        activity.finish();
        return false;
    }

    static void unlock(Activity activity) {
        ((HomeLock) activity.getApplication()).granted = true;
    }

    static void settings(Activity host, Runnable changed) {
        boolean on = enabled(host);
        new HomeAlert(host).setTitle("Защита входа")
                .setMessage(on
                        ? "Для открытия приложения нужна биометрия или код блокировки телефона. Если отключить защиту, сохранённый вход в аккаунт iDrug будет удалён с телефона."
                        : "При запуске и после сворачивания Android запросит отпечаток пальца или код блокировки телефона. Пароль роутера при этом не меняется.")
                .setPositiveButton(on ? "Отключить" : "Включить", (dialog, which) -> {
                    if (host.isFinishing() || host.isDestroyed()) return;
                    authenticate(host, on ? "Отключить защиту" : "Включить защиту", () -> {
                        if (host.isFinishing() || host.isDestroyed() || enabled(host) != on) return;
                        if (on) AccountSession.clear(host);
                        host.getSharedPreferences(STORE, MODE_PRIVATE).edit().putBoolean("enabled", !on).apply();
                        unlock(host);
                        changed.run();
                    }, error -> Toast.makeText(host, error, Toast.LENGTH_SHORT).show());
                })
                .setNegativeButton("Отмена", null).show();
    }

    @SuppressWarnings("deprecation") // Android 10 uses the platform credential fallback.
    static CancellationSignal authenticate(Activity activity, String title, Runnable success, java.util.function.Consumer<String> failure) {
        KeyguardManager keyguard = activity.getSystemService(KeyguardManager.class);
        if (keyguard == null || !keyguard.isDeviceSecure()) {
            failure.accept("Сначала установите PIN или пароль блокировки в настройках Android.");
            return null;
        }
        CancellationSignal signal = new CancellationSignal();
        try {
            BiometricPrompt.Builder builder = new BiometricPrompt.Builder(activity)
                    .setTitle(title).setSubtitle("iDrug Home");
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG
                        | BiometricManager.Authenticators.DEVICE_CREDENTIAL);
            } else builder.setDeviceCredentialAllowed(true);
            builder.build().authenticate(signal, activity.getMainExecutor(), new BiometricPrompt.AuthenticationCallback() {
                private boolean valid() { return !signal.isCanceled() && !activity.isFinishing() && !activity.isDestroyed(); }
                @Override public void onAuthenticationSucceeded(BiometricPrompt.AuthenticationResult result) {
                    if (valid()) success.run();
                }
                @Override public void onAuthenticationError(int code, CharSequence error) {
                    if (valid()) failure.accept(error.toString());
                }
            });
            return signal;
        } catch (IllegalStateException | SecurityException | IllegalArgumentException e) {
            failure.accept("Проверка Android недоступна. Проверьте блокировку экрана.");
            return null;
        }
    }

    private static void shield(Activity a, boolean masked) {
        WindowManager.LayoutParams params = a.getWindow().getAttributes();
        params.alpha = masked ? 0f : 1f;
        a.getWindow().setAttributes(params);
        if (masked) a.getWindow().addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE);
        else a.getWindow().clearFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE);
    }
    @Override public void onActivityPreStarted(Activity a) {
        if (a instanceof UnlockActivity || a.isFinishing()) return;
        if (enabled(a) && !granted) {
            shield(a, true);
            a.startActivity(new Intent(a, UnlockActivity.class).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP));
        } else if (a.getWindow().getAttributes().alpha == 0f) shield(a, false);
    }
    @Override public void onActivityStarted(Activity a) { visible++; }
    @Override public void onActivityStopped(Activity a) {
        visible = Math.max(0, visible - 1);
        if (visible == 0 && !a.isChangingConfigurations()) granted = false;
        if (!(a instanceof UnlockActivity) && !a.isFinishing() && enabled(a)) shield(a, true);
    }
    @Override public void onActivityCreated(Activity a, Bundle s) {}
    @Override public void onActivityResumed(Activity a) {}
    @Override public void onActivityPaused(Activity a) {}
    @Override public void onActivitySaveInstanceState(Activity a, Bundle s) {}
    @Override public void onActivityDestroyed(Activity a) {}
}
