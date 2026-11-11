package pw.idrug.connections.vpn;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.Network;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import org.json.JSONArray;
import pw.idrug.connections.storage.IDrugPreferences;

/** Framework-only production switch smoke test; safe with an R8-minified target. */
public final class ReleaseSwitchInstrumentation extends Instrumentation {
    private static final String SERVICE = "pw.idrug.connections.vpn.IDrugVpnService";
    private static final String ACTION_START = "pw.idrug.connections.START";
    private static final String ACTION_SWITCH = "pw.idrug.connections.SWITCH_CONFIG";
    private static final String ACTION_STOP = "pw.idrug.connections.STOP";
    private static final long COMMAND_SETTLE_MS = 12_000L;

    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        start();
    }

    @Override
    public void onStart() {
        new Thread(this::runSwitchTest, "idrug-switch-test").start();
    }

    private void runSwitchTest() {
        final Bundle results = new Bundle();
        try {
            final Context context = getTargetContext();
            context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
                    .edit().putBoolean("diagnosticLoggingEnabled", true).commit();
            final Set<String> unique = new LinkedHashSet<>();
            final SharedPreferences groups =
                    context.getSharedPreferences(IDrugPreferences.PROFILE_GROUPS, Context.MODE_PRIVATE);
            for (Object value : groups.getAll().values()) {
                if (!(value instanceof String)) continue;
                final JSONArray array = new JSONArray((String) value);
                for (int i = 0; i < array.length(); i++) unique.add(array.getJSONObject(i).toString());
            }
            final SharedPreferences selected =
                    context.getSharedPreferences(IDrugPreferences.PROFILES, Context.MODE_PRIVATE);
            for (Object value : selected.getAll().values()) {
                if (value instanceof String) unique.add((String) value);
            }
            final List<String> profiles = new ArrayList<>(unique);
            if (profiles.size() < 2) throw new IllegalStateException("Need two stored profiles");

            final int[] order = profiles.size() > 2
                    ? new int[] {0, 1, 2, 0, 1}
                    : new int[] {0, 1, 0, 1, 0};
            final ArrayList<String> probePackages = new ArrayList<>(Arrays.asList(
                    context.getPackageName(), getContext().getPackageName()));
            long nonce = System.currentTimeMillis();
            for (int step = 0; step < order.length; step++) {
                final Intent command = new Intent()
                        .setClassName(context, SERVICE)
                        .setAction(step == 0 ? ACTION_START : ACTION_SWITCH)
                        .putExtra("config", profiles.get(order[step]))
                        .putStringArrayListExtra("allowedApplications", probePackages)
                        .putExtra("connectionNonce", ++nonce);
                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(command);
                else context.startService(command);
                Thread.sleep(COMMAND_SETTLE_MS);
                final String stage = "release switch " + step;
                final Network vpn = VpnDataplaneProbe.requireVpnNetwork(context, 3_000L, stage);
                VpnDataplaneProbe.assertFirstDnsAndHttps(
                        context, vpn, ++nonce, stage);
                Log.i("iDrugSwitchTest", "dataplane switch=" + step);
            }
            context.startService(new Intent().setClassName(context, SERVICE).setAction(ACTION_STOP));
            VpnDataplaneProbe.awaitVpnGone(context, 12_000L, "release stop");
            final Intent restart = new Intent()
                    .setClassName(context, SERVICE)
                    .setAction(ACTION_START)
                    .putExtra("config", profiles.get(0))
                    .putStringArrayListExtra("allowedApplications", probePackages)
                    .putExtra("connectionNonce", ++nonce);
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(restart);
            else context.startService(restart);
            Thread.sleep(COMMAND_SETTLE_MS);
            final String restartStage = "release stop-start";
            final Network restartedVpn =
                    VpnDataplaneProbe.requireVpnNetwork(context, 3_000L, restartStage);
            VpnDataplaneProbe.assertFirstDnsAndHttps(
                    context, restartedVpn, ++nonce, restartStage);
            Log.i("iDrugSwitchTest", "dataplane stop-start");
            results.putString("switch", "ok");
            results.putInt("profiles", profiles.size());
            finish(Activity.RESULT_OK, results);
        } catch (Throwable error) {
            Log.e("iDrugSwitchTest", "switch test failed", error);
            results.putString("switch", "failed");
            results.putString("stack", Log.getStackTraceString(error));
            finish(Activity.RESULT_CANCELED, results);
        }
    }

}
