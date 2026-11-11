package pw.idrug.connections.home;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.os.SystemClock;
import android.util.Log;

/** Framework-only smoke runner that is safe to execute against an R8-minified release APK. */
public final class ReleaseStartupInstrumentation extends Instrumentation {
    @Override
    public void onStart() {
        final Bundle results = new Bundle();
        final Context context = getTargetContext();

        try {
            final Intent launchIntent =
                    context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
            if (launchIntent == null) {
                throw new IllegalStateException("Launcher activity is missing");
            }
            launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TASK);

            final Activity activity = startActivitySync(launchIntent);
            waitForIdleSync();
            SystemClock.sleep(1_000L);
            waitForIdleSync();
            if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
                throw new IllegalStateException("HomeActivity did not survive its first frame");
            }
            results.putString("startup", "ok");
            finish(Activity.RESULT_OK, results);
        } catch (Throwable error) {
            results.putString("startup", "failed");
            results.putString("stack", Log.getStackTraceString(error));
            finish(Activity.RESULT_CANCELED, results);
        }
    }
}
