package pw.idrug.home;

import android.os.Bundle;
import android.view.WindowManager;
import androidx.activity.EdgeToEdge;
import androidx.appcompat.app.AppCompatActivity;
import org.json.JSONObject;
import java.io.IOException;

/** Entry from the installer when there is no active router panel. */
public final class AccountActivity extends AppCompatActivity {
    private StandaloneProfile account;

    @Override protected void onCreate(Bundle state) {
        EdgeToEdge.enable(this);
        super.onCreate(state);
        if (!HomeLock.allowCreate(this)) return;
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        if (getIntent().getBooleanExtra("demo", false)) { finish(); return; }
        account = new StandaloneProfile(this);
    }

    @Override protected void onDestroy() {
        if (account != null) account.close();
        super.onDestroy();
    }
    interface PanelCall { String request(String method, String path, String body) throws Exception; }
    interface ProfileSource { JSONObject fetch() throws Exception; }

    static final class ConnectionError extends IOException {
        ConnectionError(String message) { super(message); }
    }

    // Check compatibility before the subscription request, which can consume a slot.
    static void activate(PanelCall panel, ProfileSource source, boolean replace) throws Exception {
        JSONObject snapshot = new JSONObject(panel.request("GET", "/api/v1/snapshot", ""));
        if (snapshot.getInt("status") != 200) throw new IOException();
        JSONObject state = new JSONObject(snapshot.getString("body"));
        JSONObject system = state.optJSONObject("system");
        if (!Boolean.FALSE.equals(state.opt("demo")) || system == null || !Boolean.TRUE.equals(system.opt("vpnReady"))) {
            throw new ConnectionError("На роутере нужен новый пакет iDrug Home с поддержкой VPN. Обновите его и попробуйте снова.");
        }
        if (!Boolean.TRUE.equals(system.opt("vpnHome"))) throw new ConnectionError("Обновите пакет на роутере для подключения всего дома.");
        if (!replace && !system.isNull("vpnPilot")) {
            throw new ConnectionError("На роутере уже есть ключ. Заново откройте аккаунт и подтвердите замену ключа.");
        }
        JSONObject profile = ConnectionProfile.payload(source.fetch()).put("scope", "home");
        String payload = profile.toString();
        JSONObject reply = new JSONObject(panel.request("POST", "/api/v1/connect", payload));
        int status = reply.getInt("status");
        if (status == 404 || status == 405 || status == 501) {
            throw new ConnectionError("Обновите пакет iDrug Home на роутере для подключения VPN.");
        }
        JSONObject result = status == 200 ? new JSONObject(reply.getString("body")) : null;
        if (result == null || !Boolean.TRUE.equals(result.opt("active")) || !"home".equals(result.opt("scope"))) {
            throw new ConnectionError("Роутер не подтвердил подключение. Проверьте домашний Wi-Fi и состояние Smart в панели.");
        }
    }

}
