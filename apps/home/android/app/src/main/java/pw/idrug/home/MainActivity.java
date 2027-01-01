package pw.idrug.home;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.res.ColorStateList;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PersistableBundle;
import android.os.SystemClock;
import android.text.InputType;
import android.text.method.DigitsKeyListener;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.widget.ImageButton;
import android.widget.FrameLayout;
import androidx.compose.ui.platform.ComposeView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import androidx.activity.OnBackPressedCallback;
import androidx.appcompat.app.AppCompatActivity;
import androidx.core.graphics.Insets;
import androidx.core.view.ViewCompat;
import androidx.core.view.WindowInsetsCompat;
import androidx.lifecycle.Lifecycle;
import com.google.android.material.button.MaterialButton;
import com.google.android.material.checkbox.MaterialCheckBox;
import com.google.android.material.textfield.TextInputEditText;
import com.google.android.material.textfield.TextInputLayout;

import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;
import bridge.Bridge;
import bridge.Panel;
import bridge.Report;
import org.json.JSONObject;

public final class MainActivity extends AppCompatActivity {
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Handler ui = new Handler(Looper.getMainLooper());
    private ScrollView scroll;
    private FrameLayout root;
    private ComposeView catalogView;
    private RouterPickerState catalogState;
    // The user's choice is NOT an assertion of compatibility: compare with the authenticated report.
    private String selectedBoard = "";
    private boolean connectionEntry;
    private LinearLayout content;
    private TextInputEditText passwordInput;
    private androidx.appcompat.app.AlertDialog keyDialog;
    private OwnerStore owners;
    private String host, fingerprint, credential;
    private int port = 22;
    private Network wifi, displayedWifi;
    private WifiGateway gateway;
    private String suggested = "";
    private boolean selecting, manual, confirming, anotherRouter, savedPicker, reviewingUpgrade;
    private boolean busy, initial, revealed, opening, switching;
    private final androidx.activity.result.ActivityResultLauncher<Intent> panelLauncher = registerForActivityResult(
            new androidx.activity.result.contract.ActivityResultContracts.StartActivityForResult(), result -> {
                opening = false;
                switching = result.getResultCode() == RESULT_OK;
                String update = result.getData() == null ? null : result.getData().getStringExtra("checkUpgrade");
                showPicker();
                if (switching && update != null && update.equals(fingerprint) && owners.tls(update) != null) {
                    checkUpgrade(owners.tls(update));
                }
            });
    private long checkedAt;
    private final Runnable expire = () -> {
        if (credential != null && !busy) {
            credential = null;
            login("Время подтверждения истекло. Введите пароль ещё раз.");
        }
    };

    @Override protected void onCreate(Bundle state) {
        androidx.activity.EdgeToEdge.enable(this);
        super.onCreate(state);
        if (!HomeLock.allowCreate(this)) return;
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        gateway = new WifiGateway(getSystemService(ConnectivityManager.class), ui, this::refreshGateway);
        owners = new OwnerStore(this);
        scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setGravity(Gravity.CENTER_HORIZONTAL);
        content.setPadding(dp(22), dp(28), dp(22), dp(32));
        scroll.addView(content);
        root = new FrameLayout(this);
        root.addView(scroll,new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);
        ViewCompat.setOnApplyWindowInsetsListener(scroll, (v, insets) -> {
            Insets safe = insets.getInsets(WindowInsetsCompat.Type.systemBars()
                    | WindowInsetsCompat.Type.displayCutout() | WindowInsetsCompat.Type.ime());
            int side = Math.max(0, (v.getWidth() - dp(580)) / 2);
            v.setPadding(safe.left + side, safe.top, safe.right + side, safe.bottom);
            return insets;
        });
        getOnBackPressedDispatcher().addCallback(this, new OnBackPressedCallback(true) {
            @Override public void handleOnBackPressed() {
                if (busy) hint("Дождитесь завершения операции.");
                else if (catalogView != null) {
                    if (owners.latest() != null) showPicker();
                    else finish();
                } else if (connectionEntry && selecting) {
                    showCatalog("");
                } else if (initial) {
                    if (anotherRouter) showPicker();
                    else if (!switching || !openRemembered()) finish();
                } else if (reviewingUpgrade || (selecting && !manual && owners.latest() != null)) {
                    showPicker();
                } else {
                    if (selecting) manual = false;
                    start("");
                }
            }
        });
        switching = state != null && state.getBoolean("switching");
        if (state != null && state.getBoolean("catalogConnection")) {
            connectionEntry=true;
            manual=state.getBoolean("catalogManual");
            selectedBoard=state.getString("catalogBoard","");
            start("");
        } else if (state != null || !openRemembered()) showPicker();
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        state.putBoolean("switching", switching);
        state.putBoolean("catalogConnection", connectionEntry && selecting);
        state.putBoolean("catalogManual",manual);
        state.putString("catalogBoard",selectedBoard);
        super.onSaveInstanceState(state);
    }

    private boolean openRemembered() {
        String target = getSharedPreferences("navigation", MODE_PRIVATE).getString("target", "");
        String latest = owners.latest();
        if ("demo".equals(target)) {
            // Migrate old installations. A demo never counts as a paired router.
            getSharedPreferences("navigation", MODE_PRIVATE).edit().remove("target").apply();
            target = latest;
        }
        if (latest == null || !latest.equals(target) || owners.host(latest) == null
                || owners.tls(latest) == null || localWifi() == null || !owners.canOpen(latest,BuildConfig.IMAGE_BENCH)) return false;
        openPanelActivity(new Intent(this, PanelActivity.class).putExtra("router", latest));
        return true;
    }

    private void openPanelActivity(Intent intent) {
        if (opening) return;
        opening = true;
        panelLauncher.launch(intent);
    }

    private void showPicker() {
        String linked = owners.latest();
        if (linked != null && owners.host(linked) != null && owners.tls(linked) != null) {
            host = owners.host(linked);
            fingerprint = linked;
            ready(owners.tls(linked), false);
        } else start("");
    }

    private Network localWifi() {
        return gateway.network();
    }

    private boolean sameWifi() {
        return wifi != null && wifi.equals(localWifi())
                && (manual || host.equals(gateway.address(wifi)));
    }

    private void refreshGateway() {
        if (catalogState != null) {
            displayedWifi=localWifi();
            suggested=gateway.address(displayedWifi);
            catalogState.update(displayedWifi!=null,suggested);
            return;
        }
        if (savedPicker && !java.util.Objects.equals(localWifi(), displayedWifi)) {
            showPicker();
            return;
        }
        if (confirming && !sameWifi()) {
            if (reviewingUpgrade) {
                showPicker();
                hint("Сеть изменилась. Подключитесь к домашнему Wi-Fi и повторите проверку.");
            } else start("Сеть Wi-Fi изменилась. Подключитесь заново.");
            return;
        }
        if (!selecting || busy || manual) return;
        Network current = localWifi();
        if (!java.util.Objects.equals(current, displayedWifi)
                || !gateway.address(current).equals(suggested)) start("");
    }

    private void showCatalog(String error) {
        beginScreen();
        connectionEntry=manual=false;
        selectedBoard="";
        credential=fingerprint=null;
        wifi=null;
        host=null;
        port=22;
        anotherRouter=owners.latest()!=null;
        displayedWifi=localWifi();
        suggested=gateway.address(displayedWifi);
        initial=true;
        catalogState=new RouterPickerState(displayedWifi!=null,suggested,owners.latest()!=null,error);
        catalogView=RouterPickerHost.create(this,catalogState,new RouterPickerActions() {
            @Override public void choose(String board,boolean useManual) { selectRouter(board,useManual); }
            @Override public void profile() { startActivity(new Intent(MainActivity.this,AccountActivity.class).putExtra("accountOnly",true)); }
            @Override public void wifi() { openWifiSettings(); }
            @Override public void reference(String url) { MainActivity.this.reference(url); }
            @Override public void back() { showPicker(); }
        });
        scroll.setVisibility(View.GONE);
        root.addView(catalogView,new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,ViewGroup.LayoutParams.MATCH_PARENT));
    }

    // Package-private for connection-screen tests, same entry point as Compose.
    void selectRouter(String board, boolean useManual) {
        if (busy) return;
        if (board==null || (!board.isEmpty() && RouterCatalog.find(board)==null)) { showCatalog("Неизвестная модель.");return; }
        selectedBoard=board;
        connectionEntry=true;
        manual=useManual;
        host=null;
        port=22;
        start("");
    }

    private void start(String error) {
        if (!connectionEntry && !manual) { showCatalog(error);return; }
        credential = fingerprint = null;
        wifi = null;
        heading("Добавить роутер", "1 из 3  ·  Подключение");
        initial = !manual && error.isEmpty();
        selecting = true;
        displayedWifi = localWifi();
        suggested = gateway.address(displayedWifi);
        RouterCatalog.Profile selection=RouterCatalog.find(selectedBoard);
        if (selection!=null) {
            text(selection.brand+" "+selection.title,19,R.color.ink,14,true);
            note(selection.variant+" · "+selection.board);
        } else note("Автоматическая проверка модели. Совместимость определим после входа.");
        if (manual) {
            note("Укажите адрес, по которому открывается LuCI.");
            TextInputEditText address = field("Адрес роутера", host == null ? suggested : host, false);
            address.setKeyListener(DigitsKeyListener.getInstance("0123456789."));
            address.setRawInputType(InputType.TYPE_CLASS_PHONE);
            TextInputEditText portField = field("Порт SSH", Integer.toString(port), false);
            portField.setInputType(InputType.TYPE_CLASS_NUMBER);
            TextView message = warning(error);
            action("Проверить роутер", true, () -> {
                String addressText = address.getText().toString().trim();
                if (addressText.isEmpty()) {
                    explain(message, "Введите адрес роутера или выберите автоматический поиск.");
                    return;
                }
                try {
                    int value = Integer.parseInt(portField.getText().toString());
                    if (value < 1 || value > 65535) throw new NumberFormatException();
                    connect(addressText, value);
                } catch (NumberFormatException e) {
                    explain(message, "Укажите порт SSH от 1 до 65535.");
                }
            });
        } else if (suggested.isEmpty()) {
            note(displayedWifi == null
                ? "Подключитесь к домашнему Wi-Fi и отключите VPN на телефоне. Адрес появится автоматически."
                : "Телефон подключён к Wi-Fi, но адрес роутера пока неизвестен. Проверьте сеть или введите адрес вручную.");
            warning(error);
            action("Настройки Wi-Fi", true, this::openWifiSettings);
        } else {
            note("Шлюз Wi-Fi  ·  " + suggested + "\nМодель и версию OpenWrt проверим после входа.");
            warning(error);
            action("Проверить роутер", true, () -> connect(suggested, 22));
        }
        action(manual ? "Найти автоматически" : "Ввести вручную", false, () -> {
            manual = !manual;
            host = null;
            port = 22;
            start("");
        });
        if (selection!=null && selection.legacyPackage)
            action("У меня заводская прошивка Cudy", false, this::stockInfo);
        else if (selection!=null) action("Сведения о модели",false,()->reference(selection.reference));
        action("К выбору модели",false,()->showCatalog(""));
        if (owners.latest() != null) action("К моей панели", false, () -> {
            fingerprint = owners.latest();
            host = owners.host(fingerprint);
            ready(owners.tls(fingerprint), false);
        });
    }

    private void stockInfo() {
        new HomeAlert(this)
                .setTitle("Cudy WR3000S v1")
                .setMessage("Для установки iDrug Home нужен OpenWrt. Заводская система Cudy требует отдельного перехода.\n\nУ WR3000S v1 встречаются разные чипы памяти. Старый переходный образ может помешать загрузке. Сначала сверьте ревизию и партию с Cudy и подготовьте восстановление по кабелю.\n\nПриложение не записывает прошивку. Если OpenWrt уже установлен, вернитесь и нажмите «Проверить роутер».")
                .setPositiveButton("Инструкция Cudy", (d,w) -> reference("https://www.cudy.com/blogs/faq/openwrt-software-download"))
                .setNeutralButton("Восстановление", (d,w) -> reference("https://docs.cudy.com/faq/10002_How_to_recover_Cudy_devices%27_firmware_via_TFTP/"))
                .setNegativeButton("Назад",null).show();
    }

    private void reference(String address) {
        try {
            startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(address)).addCategory(Intent.CATEGORY_BROWSABLE));
        } catch (android.content.ActivityNotFoundException e) { hint("Для открытия ссылки нужен браузер."); }
    }

    private void engineNotice(boolean missing) {
        note((missing ? "На роутере нет совместимого движка. Загрузим" :
                "Если на роутере нет совместимого движка, загрузим")
                + " с GitHub sing-box-extended " + EngineRelease.VERSION
                + " (15,5 МиБ). До установки проверим размер и SHA-256 архива.");
        action("Исходный код и лицензия", false, () -> new HomeAlert(this)
                .setTitle("sing-box-extended")
                .setMessage("GitHub · shtorm-7/sing-box-extended\nВерсия " + EngineRelease.VERSION
                        + "\nGNU GPL версии 3 или новее")
                .setPositiveButton("Исходный код", (d,w) -> reference(EngineRelease.SOURCE))
                .setNeutralButton("Лицензия", (d,w) -> reference(EngineRelease.LICENSE))
                .setNegativeButton("Назад", null).show());
    }

    private void openWifiSettings() {
        try {
            startActivity(new Intent(android.provider.Settings.ACTION_WIFI_SETTINGS));
        } catch (android.content.ActivityNotFoundException e) {
            hint("Выберите домашнюю сеть в настройках Wi-Fi телефона.");
        }
    }

    private void connect(String address, int selectedPort) {
        Network current = localWifi();
        if (current == null) {
            start("Для подключения нужен домашний Wi-Fi без VPN.");
            return;
        }
        if (!manual && (!current.equals(displayedWifi) || !address.equals(gateway.address(current)))) {
            start("Адрес роутера изменился. Проверьте новое подключение.");
            return;
        }
        wifi = current;
        host = address;
        port = selectedPort;
        run("Проверяем подключение", "Запрашиваем только отпечаток ключа SSH.",
            () -> Bridge.probe(host, port), fp -> {
                if (!sameWifi()) { start("Сеть Wi-Fi изменилась. Подключитесь заново."); return; }
                String old = owners.latest();
                if (!anotherRouter && old != null && host.equals(owners.host(old)) && !fp.equals(old)) {
                    start("Ключ SSH по этому адресу изменился. Проверьте роутер перед подключением.");
                    return;
                }
                fingerprint = fp;
                login("");
            }, this::start);
    }

    private void login(String error) {
        credential = null;
        if (!sameWifi()) { start("Сеть Wi-Fi изменилась. Подключитесь заново."); return; }
        heading("Вход в OpenWrt", "2 из 3  ·  " + host);
        confirming = true;
        String old = owners.latest();
        if (anotherRouter && old != null && host.equals(owners.host(old)) && !fingerprint.equals(old)) {
            warning("У этого роутера другой ключ SSH. Продолжайте только если вы подключились к другому роутеру и сверили его ключ.");
        }
        note("Сверьте отпечаток SSH с ключом вашего роутера, прежде чем отправлять пароль.");
        code(fingerprint);
        MaterialCheckBox confirmed = check("Это ключ моего роутера", fingerprint.equals(owners.latest()));
        TextInputEditText password = field("Пароль root от OpenWrt", "", true);
        passwordInput = password;
        note("Обычно это пароль для входа в LuCI. Телефон его не сохраняет.");
        TextView message = warning(error);
        RouterCatalog.Profile selection=RouterCatalog.find(selectedBoard);
        boolean legacyChoice=selection!=null && selection.legacyPackage;
        note(legacyChoice ? "Приложение проверит точную плату. На уже совместимой Cudy можно установить прежний пакет без замены прошивки."
                : "Сначала читаем модель и версию OpenWrt. Никаких записей прошивки или установки пакета при диагностике.");
        if (legacyChoice) engineNotice(false);
        Consumer<Boolean> inspect = quickInstall -> {
            if (!confirmed.isChecked()) {
                explain(message, "Сначала подтвердите отпечаток SSH.");
                return;
            }
            if (!sameWifi()) { start("Сеть Wi-Fi изменилась. Подключитесь заново."); return; }
            String value = password.getText().toString();
            password.setText("");
            if (value.isEmpty()) { explain(message, "Введите пароль root."); return; }
            run("Проверяем OpenWrt", "Читаем модель, версию системы и свободное место.",
                () -> {
                    Report result = Bridge.inspect(host, port, fingerprint, value);
                    if (RouterCatalog.matchesSelection(selectedBoard,result.getBoard(),result.getModel())
                            && RouterCatalog.legacy(result.getBoard(),result.getModel()) && result.getImageBoard().isEmpty()
                            && result.getInstalled() && result.getOwner() && host.equals(result.getLan())
                            && owners.reveal(fingerprint) != null) {
                        String tls = Bridge.recover(host, port, fingerprint, value, owners.prepare(fingerprint));
                        owners.finish(fingerprint, host, tls,result.getBoard(),false);
                    }
                    return result;
                }, report -> {
                    if (!getLifecycle().getCurrentState().isAtLeast(Lifecycle.State.RESUMED) || !sameWifi()) {
                        start("Подключитесь к домашнему Wi-Fi и проверьте роутер ещё раз.");
                        return;
                    }
                    credential = value;
                    checkedAt = SystemClock.elapsedRealtime();
                    if (quickInstall && legacyChoice && RouterCatalog.matchesSelection(selectedBoard,report.getBoard(),report.getModel())
                            && !report.getInstalled() && report.getImageBoard().isEmpty()) {
                        try {
                            report.check(host, false);
                        } catch (Exception unsupported) {
                            review(report);
                            return;
                        }
                        install(report, false);
                    } else review(report);
                }, this::login);
        };
        if (legacyChoice) action("Установить iDrug Home", true, () -> inspect.accept(true));
        action("Сначала проверить", !legacyChoice, () -> inspect.accept(false));
        action("Назад", false, () -> start(""));
    }

    private void review(Report report) {
        heading("Проверка роутера", "3 из 3  ·  Перед установкой");
        text(report.getModel(), 19, R.color.ink, 20, true);
        note("OpenWrt " + report.getVersion() + "  ·  " + report.getManager()
                + "\nСвободно " + report.getFree() / 1024 + " МиБ для пакетов и "
                + report.getTmp() / 1024 + " МиБ для временных файлов."
                + (report.getLuci() ? "\nLuCI уже установлена." : "\nLuCI отсутствует."));
        note("Плата: "+report.getBoard());
        if (!RouterCatalog.matchesSelection(selectedBoard,report.getBoard(),report.getModel())) {
            credential=null;
            warning("Плата или ревизия не совпадает с выбранной моделью. Установка и привязка остановлены.");
            action("К выбору модели",false,()->showCatalog(""));
            return;
        }
        RouterCatalog.Profile actual=RouterCatalog.exact(report.getBoard(),report.getModel());
        if (!report.getImageBoard().isEmpty()) {
            try {
                if (!BuildConfig.IMAGE_BENCH) throw new IllegalStateException("Лабораторная привязка отключена в этой сборке.");
                report.checkImage(host);
            }
            catch (Exception e) { credential=null; warning(e.getMessage()); action("Назад", false, () -> start("")); return; }
            note("Это предустановленная лабораторная прошивка. Подтверди привязку только на своём стенде. Прошивка, маршруты и сохранённый ключ не заменяются.");
            if (report.getOwner() && owners.reveal(fingerprint)==null) {
                credential=null; note("Панель уже привязана. Для входа нужен ключ прежнего владельца.");
            } else {
                confirming=true;
                ui.postDelayed(expire,120_000L);
                MaterialCheckBox confirmed=check("Точная ревизия проверена, это мой изолированный стенд",false);
                MaterialButton claim=action("Привязать предустановленную панель",true,()->claimImage(report));
                claim.setEnabled(false);
                confirmed.setOnCheckedChangeListener((box,on)->claim.setEnabled(on));
            }
            action("Назад", false, () -> start("")); return;
        }
        if (!actual.legacyPackage) {
            credential=null;
            note("Для этой платы доступна только диагностика и лабораторная привязка заранее установленного точного образа. Пакеты Cudy сюда не устанавливаются.");
            action("К выбору модели",false,()->showCatalog(""));
            return;
        }
        if (report.getInstalled() && report.getOwner() && host.equals(report.getLan())) {
            credential = null;
            if (host.equals(owners.host(fingerprint)) && owners.tls(fingerprint) != null) {
                if ("opkg".equals(report.getManager()) && !report.getNeedsEngine()) {
                    checkUpgrade(owners.tls(fingerprint));
                } else verifyPanel(owners.tls(fingerprint), false);
                return;
            }
            note("iDrug Home уже установлен. Ключ есть у владельца панели. Существующие настройки оставлены без изменений.");
            action("Открыть в браузере", true, () -> openPanel(host));
            action("Назад", false, () -> start(""));
            return;
        }
        try {
            report.check(host, false);
        } catch (Exception e) {
            credential = null;
            warning(e.getMessage());
            action("Назад", false, () -> start(""));
            return;
        }
        confirming = true;
        ui.postDelayed(expire, 120_000L);
        MaterialCheckBox luci = report.getLuci() ? null : check("Установить ещё и LuCI по HTTPS", true);
        if (luci != null) note("Для загрузки LuCI нужен интернет на роутере. Вы можете установить только iDrug Home.");
        note("Для загрузки iDrug Home нужен интернет. Установим панель и включим её автозапуск. "
                + "Прошивка и действующие настройки сети сохранятся.");
        note("После установки подключите подписку во вкладке «Профиль».");
        if (report.getNeedsEngine()) engineNotice(true);
        else note("Совместимый движок уже есть. Повторная загрузка не нужна.");
        TextView message = warning("");
        MaterialButton install = action("Установить iDrug Home", true, () -> install(report, luci != null && luci.isChecked()));
        Runnable validate = () -> {
            boolean withLuci = luci != null && luci.isChecked();
            install.setText(withLuci ? "Установить iDrug Home и LuCI" : "Установить iDrug Home");
            try {
                report.check(host, withLuci);
                install.setEnabled(true);
                explain(message, "");
            } catch (Exception e) {
                install.setEnabled(false);
                explain(message, e.getMessage());
            }
        };
        if (luci != null) luci.setOnCheckedChangeListener((box, on) -> validate.run());
        validate.run();
        action("Отмена", false, () -> start(""));
    }

    private void claimImage(Report report) {
        if (!BuildConfig.IMAGE_BENCH || !RouterCatalog.matchesSelection(selectedBoard,report.getBoard(),report.getModel())) { start("Лабораторная привязка недоступна.");return; }
        if (credential==null || !sameWifi() || SystemClock.elapsedRealtime()-checkedAt>120000L) { login("Повтори вход и сверку SSH.");return; }
        String password=credential;credential=null;
        run("Привязка панели","Проверяем плату через тот же ключ SSH и отправляем только хеш ключа владельца.",()->{
            if (!sameWifi() || SystemClock.elapsedRealtime()-checkedAt>120_000L) throw new IllegalStateException("Сеть изменилась или подтверждение устарело.");
            String digest=owners.prepare(fingerprint);
            String pin=Bridge.claimImage(host,port,fingerprint,password,report.getBoard(),digest);
            if (!sameWifi()) throw new IllegalStateException("Сеть изменилась. Повтори проверку, не сбрасывай ключ.");
            String old=owners.tls(fingerprint);
            if(old!=null && !old.equalsIgnoreCase(pin)) throw new IllegalStateException("Сертификат панели изменился. Повторная привязка остановлена.");
            Panel panel=Bridge.openPanel(host,pin,owners.reveal(fingerprint));
            try {
                JSONObject reply=new JSONObject(panel.request("GET","/api/v1/snapshot",""));
                if(reply.getInt("status")!=200) throw new IllegalStateException("Панель не ответила.");
                JSONObject system=new JSONObject(reply.getString("body")).getJSONObject("system");
                if(!RouterCatalog.matchesSelection(report.getBoard(),system.optString("board"),system.optString("model"))
                        || !RouterCatalog.SYSTEM.equals(system.optString("release")) || !ReleaseApi.VERSION.equals(system.optString("panelVersion")))
                    throw new IllegalStateException("Панель не подтверждает точную плату и версию образа.");
                if(!validPlan(panel.request("GET","/api/v1/plan","")))
                    throw new IllegalStateException("Панель не смогла прочитать настройки.");
            } finally { panel.close(); }
            if(!sameWifi()) throw new IllegalStateException("Сеть изменилась.");
            owners.finish(fingerprint,host,pin,report.getBoard(),true);return pin;
        }, pin -> verifyPanel(pin,true), err -> start("Привязка не подтверждена. Ключ сохранён на телефоне. "+err));
    }

    private static final class DownloadFailure extends Exception {
        DownloadFailure(String message) { super(message); }
    }

    private void install(Report info, boolean luci) {
        if (!RouterCatalog.matchesSelection(selectedBoard,info.getBoard(),info.getModel())
                || !RouterCatalog.legacy(info.getBoard(),info.getModel()) || !info.getImageBoard().isEmpty()) {
            start("Установка пакета запрещена для этой платы.");return;
        }
        if (credential == null || SystemClock.elapsedRealtime() - checkedAt > 120_000L) {
            login("Войдите заново."); return;
        }
        if (!sameWifi()) { start("Сеть Wi-Fi изменилась. Повторите проверку."); return; }
        String password = credential;
        credential = null;
        java.util.concurrent.atomic.AtomicBoolean installing = new java.util.concurrent.atomic.AtomicBoolean();
        boolean needsEngine = info.getNeedsEngine();
        String source = needsEngine ? "Скачиваем панель с idrug.pw и движок с GitHub (15,5 МиБ)."
                : "Скачиваем панель с idrug.pw.";
        run("Устанавливаем панель", source + " Проверяем SHA-256 перед установкой. Не отключайте Wi-Fi.", () -> {
            ReleaseApi.Packages files;
            byte[] archive;
            try {
                files = ReleaseApi.open(this).packages(info.getBoard(), info.getManager());
                archive = needsEngine ? EngineRelease.download() : null;
            } catch (java.io.IOException e) {
                throw new DownloadFailure(e.getMessage());
            }
            if (!sameWifi() || SystemClock.elapsedRealtime() - checkedAt > 120_000L)
                throw new DownloadFailure("Сеть изменилась или проверка устарела. Проверьте роутер ещё раз.");
            installing.set(true);
            String digest = owners.prepare(fingerprint);
            String tls = needsEngine
                    ? Bridge.installWithEngine(host, port, fingerprint, password, info.getBoard(),
                            info.getVersion(), info.getManager(), luci, digest, files.pkg(), files.key(), archive)
                    : Bridge.install(host, port, fingerprint, password, info.getBoard(),
                            info.getVersion(), info.getManager(), luci, digest, files.pkg(), files.key());
            owners.finish(fingerprint, host, tls,info.getBoard(),false);
            return tls;
        }, tls -> verifyPanel(tls, true), error -> {
            if (!installing.get()) {
                heading("Установка не началась", host);
                warning(error);
                note("Настройки роутера не изменились.");
                action("Попробовать ещё раз", true, () -> login(""));
                action("Назад", false, () -> start(""));
                return;
            }
            heading("Проверьте установку", host);
            warning(error);
            note("Если соединение прервалось, часть пакетов могла установиться. Повторная проверка не заменит ключ владельца.");
            action("Проверить заново", true, () -> start(""));
            action("Показать ключ панели", false, this::showKey);
        });
    }

    // A package and a certificate alone do not prove that the phone can use
    // the service. Check the actual owner login and a read-only API request.
    private void verifyPanel(String tls, boolean fresh) {
        if (!owners.canOpen(fingerprint,BuildConfig.IMAGE_BENCH)) { showPicker();hint("Нужна лабораторная сборка.");return; }
        if (localWifi() == null) {
            panelUnavailable(tls, fresh, "Подключитесь к домашнему Wi-Fi и отключите VPN на телефоне.");
            return;
        }
        run("Проверяем панель", "Проверяем защищённое соединение и читаем настройки дома.", () -> {
            String key = owners.reveal(fingerprint);
            if (key == null) throw new IllegalStateException("Ключ владельца недоступен на этом телефоне.");
            Panel panel = Bridge.openPanel(host, tls, key);
            try {
                if (!validPlan(panel.request("GET", "/api/v1/plan", ""))) {
                    throw new IllegalStateException("Панель не смогла прочитать настройки дома.");
                }
            } finally {
                panel.close();
            }
            return tls;
        }, verified -> {
            ready(verified, fresh);
            if (fresh && getLifecycle().getCurrentState().isAtLeast(Lifecycle.State.RESUMED)
                    && localWifi() != null) {
                hint("Панель установлена. Ключ владельца доступен в «Мои роутеры» → «Дополнительно».");
                openVerifiedPanel(true);
            }
        }, error -> panelUnavailable(tls, fresh, error));
    }

    static boolean validPlan(String raw) {
        try {
            JSONObject reply = new JSONObject(raw);
            if (reply.getInt("status") != 200) return false;
            JSONObject plan = new JSONObject(reply.getString("body"));
            return plan.getLong("version") >= 0 && plan.optJSONObject("config") != null;
        } catch (org.json.JSONException e) {
            return false;
        }
    }

    private void panelUnavailable(String tls, boolean fresh, String error) {
        heading("Нет связи с панелью", host);
        warning(error);
        note("Панель уже находится на роутере, ключ сохранён. Можно повторить проверку без переустановки.");
        action("Повторить проверку", true, () -> verifyPanel(tls, fresh));
        action("Показать ключ панели", false, this::showKey);
        action("Проверить роутер по SSH", false, () -> start(""));
        accountRow();
    }

    private void openVerifiedPanel(boolean fresh) {
        if (!owners.canOpen(fingerprint,BuildConfig.IMAGE_BENCH)) { hint("Нужна лабораторная сборка.");return; }
        Intent intent = new Intent(this, PanelActivity.class).putExtra("router", fingerprint);
        if (fresh) intent.putExtra("setup", true);
        openPanelActivity(intent);
    }

    private void ready(String tls, boolean fresh) {
        credential = null;
        manual = anotherRouter = connectionEntry = false;
        selectedBoard="";
        pickerHeading(fresh);
        initial = savedPicker = true;
        displayedWifi = localWifi();
        String savedBoard=owners.board(fingerprint);
        RouterCatalog.Profile saved=RouterCatalog.find(savedBoard);
        boolean lab=owners.isImage(fingerprint);
        boolean allowed=owners.canOpen(fingerprint,BuildConfig.IMAGE_BENCH);
        add(new RouterCard(this,saved==null?"Ваш роутер":saved.brand+" "+saved.title,RouterArtwork.resource(savedBoard),
                "OpenWrt  ·  " + host+(lab?"\nЛабораторный образ":""),
                !allowed ? "Лабораторная сборка нужна" : displayedWifi == null ? "Настройки Wi-Fi" : "Открыть панель", !revealed, () -> {
            if(!allowed){hint("Нужна лабораторная сборка.");return;}
            if (localWifi() == null) openWifiSettings();
            else openVerifiedPanel(fresh);
        }), 16);
        revealed = true;
        if (displayedWifi == null) pickerHint("Для входа в панель подключитесь к домашнему Wi-Fi и отключите VPN на телефоне.");
        accountRow();

        LinearLayout management = pickerGroup();
        pickerRow(management,"Добавить роутер",R.drawable.hp_plus,()->showCatalog(""));
        if(lab) pickerHint("Лабораторный образ обновляется только отдельно на стенде. Пакетное обновление недоступно.");
        else pickerRow(management, "Проверить обновления", R.drawable.pref_reset, () -> checkUpgrade(tls));
        if(allowed) pickerRow(management, "Доступ через браузер", R.drawable.np_globe, () ->
            new HomeAlert(this)
                .setTitle("Панель в браузере")
                .setMessage("https://" + host + ":9443/\n\nСертификат панели самоподписанный. Сверьте SHA-256 в браузере. Если проверить не удалось, не вводите ключ.\n\n" + tls
                        + "\n\nКлюч панели доступен в разделе «Дополнительно».")
                .setPositiveButton("Открыть", (d, i) -> openPanel(host))
                .setNegativeButton("Назад", null).show());

        TextView more = pickerRow(management, "Дополнительно", R.drawable.ic_settings, null);
        LinearLayout extra = new LinearLayout(this);
        extra.setOrientation(LinearLayout.VERTICAL);
        extra.setVisibility(View.GONE);
        management.addView(extra);
        pickerRow(extra, "Проверить подключение", R.drawable.ic_network, () -> verifyPanel(tls, false));
        pickerRow(extra, "Показать ключ панели", R.drawable.np_shield, this::showKey);
        pickerRow(extra, "Другой роутер", R.drawable.hp_plus, () -> showCatalog(""));
        ViewCompat.setStateDescription(more, "Свернуто");
        more.setOnClickListener(v -> {
            boolean expand = extra.getVisibility() == View.GONE;
            extra.setVisibility(expand ? View.VISIBLE : View.GONE);
            more.setText(expand ? "Свернуть" : "Дополнительно");
            ViewCompat.setStateDescription(more, expand ? "Развернуто" : "Свернуто");
            more.setCompoundDrawablesRelative(more.getCompoundDrawablesRelative()[0], null,
                    expand ? null : pickerIcon(R.drawable.ic_traffic_period, R.color.muted, 20), null);
            if (expand) extra.post(() -> {
                if (extra.isShown()) extra.requestRectangleOnScreen(new android.graphics.Rect(0, 0, extra.getWidth(), extra.getHeight()));
            });
        });
    }

    private void pickerHeading(boolean fresh) {
        beginScreen();
        content.setPadding(dp(16), dp(12), dp(16), dp(24));
        LinearLayout bar = add(new LinearLayout(this), 0);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        bar.setMinimumHeight(dp(48));
        if (switching) {
            ImageButton back = new ImageButton(this);
            back.setImageDrawable(pickerIcon(R.drawable.ic_back, R.color.ink, 24));
            back.setContentDescription("Вернуться в панель");
            back.setBackground(new RippleDrawable(ColorStateList.valueOf(getColor(R.color.accent)), null, null));
            back.setOnClickListener(v -> {
                if (localWifi() == null) openWifiSettings();
                else openVerifiedPanel(false);
            });
            bar.addView(back, dp(48), dp(48));
        }
        TextView title = new TextView(this);
        title.setText(fresh ? "Панель установлена" : "Мои роутеры");
        title.setTextSize(26);
        title.setLetterSpacing(-0.025f);
        title.setTextColor(getColor(R.color.ink));
        title.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        title.setAccessibilityHeading(true);
        bar.addView(title);
    }

    private Drawable pickerIcon(int id, int color, int size) {
        Drawable icon = androidx.appcompat.content.res.AppCompatResources.getDrawable(this, id).mutate();
        icon.setTint(getColor(color));
        icon.setBounds(0, 0, dp(size), dp(size));
        return icon;
    }

    private LinearLayout pickerGroup() {
        LinearLayout rows = new LinearLayout(this);
        rows.setOrientation(LinearLayout.VERTICAL);
        GradientDrawable surface = new GradientDrawable();
        surface.setCornerRadius(dp(20));
        surface.setColor(getColor(R.color.surface));
        rows.setBackground(surface);
        rows.setClipToOutline(true);
        return add(rows, 16);
    }

    private TextView pickerRow(LinearLayout rows, String label, int icon, Runnable click) {
        if (rows.getChildCount() != 0 || rows.getParent() != content) {
            View line = new View(this);
            line.setBackgroundColor(getColor(R.color.background));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(1));
            lp.setMarginStart(dp(52));
            rows.addView(line, lp);
        }
        TextView row = new TextView(this);
        row.setText(label);
        row.setTextSize(16);
        row.setTextColor(getColor(R.color.ink));
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setMinHeight(dp(54));
        row.setPaddingRelative(dp(16), dp(12), dp(12), dp(12));
        row.setCompoundDrawablePadding(dp(14));
        row.setCompoundDrawablesRelative(pickerIcon(icon, R.color.primary, 22), null,
                pickerIcon(click == null ? R.drawable.ic_traffic_period : R.drawable.hp_next, R.color.muted, 20), null);
        row.setBackground(new RippleDrawable(ColorStateList.valueOf(getColor(R.color.accent)), null, null));
        row.setFocusable(true);
        if (click != null) row.setOnClickListener(v -> click.run());
        rows.addView(row);
        return row;
    }

    private void pickerHint(String message) {
        TextView hint = text(message, 14, R.color.muted, 10, false);
        hint.setPadding(dp(8), 0, dp(8), 0);
    }

    private void accountRow() {
        pickerRow(pickerGroup(), "Профиль iDrug", R.drawable.ic_account, () ->
                startActivity(new Intent(this, AccountActivity.class).putExtra("accountOnly", true)));
    }

    private void checkUpgrade(String tls) {
        if (owners.isImage(fingerprint)) { ready(tls,false);hint("Пакетное обновление для лабораторного образа запрещено.");return; }
        wifi = localWifi();
        if (wifi == null || !sameWifi()) { hint("Подключитесь к домашнему Wi-Fi роутера без VPN."); return; }
        run("Проверяем обновления", "Узнаём версию панели на вашем роутере.", () -> {
            String key = owners.reveal(fingerprint);
            if (key == null) throw new IllegalStateException("Нет сохранённого ключа владельца.");
            Panel panel = Bridge.openPanel(host, tls, key);
            try {
                JSONObject reply = new JSONObject(panel.request("GET", "/api/v1/snapshot", ""));
                if (reply.getInt("status") != 200) throw new IllegalStateException("Не удалось прочитать версию панели.");
                return new JSONObject(reply.getString("body")).getJSONObject("system");
            } finally { panel.close(); }
        }, system -> {
            String version = system.optString("panelVersion");
            String board = system.optString("board");
            if (!sameWifi()) {
                ready(tls, false);
                hint("Сеть изменилась. Подключитесь к домашнему Wi-Fi и повторите проверку.");
                return;
            }
            if (!("0.13.0".equals(version) || "0.14.0".equals(version) || "0.14.1".equals(version) || "0.14.2".equals(version) || "0.16.0".equals(version) || "0.16.1".equals(version) || "0.17.0".equals(version)) || !system.optString("release").startsWith("24.10.")
                    || !(ReleaseApi.BOARD.equals(board) || (ReleaseApi.BOARD + "-ubootmod").equals(board))) {
                ready(tls, false);
                hint(ReleaseApi.VERSION.equals(version) ? "Установлена актуальная версия."
                        : "Для этой версии роутера обновление недоступно.");
                return;
            }
            heading("Обновление панели", version + " → " + ReleaseApi.VERSION + "  ·  " + host);
            reviewingUpgrade = confirming = true;
            note("Обновим панель iDrug Home по SSH. Прошивка, настройки Wi-Fi и ключ владельца сохранятся. Панель и VPN могут ненадолго отключиться.");
            note("Оставьте приложение открытым и не отключайте Wi-Fi. Если новая панель не ответит, роутер попробует вернуть прежнюю версию.");
            code(fingerprint);
            MaterialCheckBox confirmed = check("Подтверждаю обновление этого роутера", false);
            TextInputEditText password = field("Пароль root от OpenWrt", "", true);
            passwordInput = password;
            TextView message = warning("");
            action("Обновить по SSH", true, () -> {
                if (!confirmed.isChecked()) { explain(message, "Подтвердите обновление роутера."); return; }
                String secret = password.getText().toString();
                if (secret.isEmpty()) { explain(message, "Введите пароль root."); return; }
                password.setText("");
                upgrade(tls, board, secret);
            });
            action("Отмена", false, () -> ready(tls, false));
        }, error -> panelUnavailable(tls, false, error));
    }

    private void upgrade(String tls, String board, String password) {
        if (!sameWifi()) { ready(tls, false); hint("Проверьте домашний Wi-Fi."); return; }
        run("Обновляем iDrug Home", "Проверяем пакет и запуск панели. Не отключайте роутер.", () -> {
            byte[] pkg;
            try {
                pkg = ReleaseApi.open(this).packages(board, "opkg").pkg();
            } catch (java.io.IOException e) {
                throw new DownloadFailure(e.getMessage());
            }
            if (!sameWifi() || owners.reveal(fingerprint) == null)
                throw new IllegalStateException("Изменилось подключение или ключ владельца.");
            String pin = Bridge.upgrade(host, port, fingerprint, password, owners.prepare(fingerprint),
                    ReleaseApi.sha(pkg), pkg);
            if (!tls.equalsIgnoreCase(pin)) throw new IllegalStateException("Изменился сертификат панели. Проверьте подключение по SSH.");
            return pin;
        }, pin -> {
            hint("Панель обновлена до " + ReleaseApi.VERSION);
            verifyPanel(pin, false);
        }, error -> {
            heading("Обновление не подтверждено", host);
            warning(error);
            action("Проверить подключение", true, () -> verifyPanel(tls, false));
            action("Мои роутеры", false, () -> ready(tls, false));
        });
    }

    private void openPanel(String address) {
        if (localWifi() == null) { hint("Подключитесь к Wi-Fi роутера без VPN."); return; }
        Intent browser = new Intent(Intent.ACTION_VIEW, Uri.parse("https://" + address + ":9443/"));
        browser.addCategory(Intent.CATEGORY_BROWSABLE);
        try {
            startActivity(browser);
        } catch (android.content.ActivityNotFoundException e) { hint("Откройте адрес в браузере."); }
    }

    private void showKey() {
        String id = fingerprint;
        worker.execute(() -> {
            String secret;
            try { secret = owners.reveal(id); }
            catch (RuntimeException e) { secret = null; }
            String key = secret;
            ui.post(() -> {
                if (isFinishing() || isDestroyed() || !hasWindowFocus() || !id.equals(fingerprint)
                        || keyDialog != null || !getLifecycle().getCurrentState().isAtLeast(Lifecycle.State.RESUMED)) return;
                if (key == null) { hint("На телефоне нет доступного ключа для этого роутера."); return; }
                androidx.appcompat.app.AlertDialog dialog = new HomeAlert(this)
                    .setTitle("Ключ владельца")
                    .setMessage(key + "\n\nЭтот ключ открывает настройки дома. Не отправляйте его другим людям. Сохраните его в менеджере паролей. При удалении приложения копия на телефоне пропадёт.")
                    .setPositiveButton("Копировать", (d, i) -> copyKey(key))
                    .setNegativeButton("Закрыть", null).create();
                dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
                keyDialog = dialog;
                dialog.setOnDismissListener(ignored -> { if (keyDialog == dialog) keyDialog = null; });
                dialog.show();
            });
        });
    }

    private void copyKey(String key) {
        ClipboardManager cb = getSystemService(ClipboardManager.class);
        ClipData data = ClipData.newPlainText("iDrug Home", key);
        PersistableBundle extras = new PersistableBundle();
        extras.putBoolean("android.content.extra.IS_SENSITIVE", true);
        data.getDescription().setExtras(extras);
        cb.setPrimaryClip(data);
        if (Build.VERSION.SDK_INT < 33) hint("Ключ скопирован");
        ui.postDelayed(() -> {
            if (!hasWindowFocus()) return;
            ClipData current = cb.getPrimaryClip();
            if (current != null && current.getItemCount() == 1
                    && key.equals(current.getItemAt(0).getText())) cb.clearPrimaryClip();
        }, 60_000L);
    }

    private <T> void run(String title, String info, Callable<T> operation,
                         Consumer<T> success, Consumer<String> failure) {
        if (busy) return;
        busy = true;
        heading(title, host);
        add(new ProgressBar(this), 24);
        note(info);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        worker.execute(() -> {
            try {
                T result = operation.call();
                ui.post(() -> done(() -> success.accept(result)));
            } catch (Exception e) {
                String text = e instanceof java.io.IOException ? "Не удалось прочитать пакет приложения."
                        : e.getMessage() == null ? "Операция прервалась. Проверьте подключение." : e.getMessage();
                ui.post(() -> done(() -> failure.accept(text)));
            } catch (LinkageError e) {
                ui.post(() -> done(() -> failure.accept("Модуль установки недоступен на этом телефоне.")));
            }
        });
    }

    private void done(Runnable update) {
        if (isFinishing() || isDestroyed()) return;
        busy = false;
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        update.run();
    }

    @Override protected void onStart() {
        super.onStart();
        if (gateway != null) gateway.observe();
    }

    @Override protected void onStop() {
        if (gateway != null) gateway.stop();
        if (keyDialog != null) keyDialog.dismiss();
        if (passwordInput != null) {
            passwordInput.setText("");
            passwordInput.setTransformationMethod(android.text.method.PasswordTransformationMethod.getInstance());
        }
        super.onStop();
        if (!busy && credential != null) expire.run();
    }

    @Override protected void onDestroy() {
        credential = null;
        ui.removeCallbacksAndMessages(null);
        worker.shutdown();
        super.onDestroy();
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private <T extends View> T add(T view, int gap) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                view instanceof ProgressBar ? dp(48) : ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(gap);
        content.addView(view, lp);
        return view;
    }

    private TextView text(String value, int sp, int color, int gap, boolean bold) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextColor(getColor(color));
        view.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        view.setLineSpacing(dp(2), 1.05f);
        if (bold) view.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        return add(view, gap);
    }

    private void beginScreen() {
        if(catalogView!=null){
            root.removeView(catalogView);
            catalogView=null;
            catalogState=null;
            scroll.setVisibility(View.VISIBLE);
            androidx.core.view.WindowInsetsControllerCompat bars=androidx.core.view.WindowCompat.getInsetsController(getWindow(),getWindow().getDecorView());
            boolean dark=(getResources().getConfiguration().uiMode & android.content.res.Configuration.UI_MODE_NIGHT_MASK)==android.content.res.Configuration.UI_MODE_NIGHT_YES;
            bars.setAppearanceLightStatusBars(!dark);
            bars.setAppearanceLightNavigationBars(!dark);
        }
        if (passwordInput != null) {
            passwordInput.setText("");
            passwordInput = null;
        }
        reviewingUpgrade = savedPicker = initial = selecting = confirming = false;
        ui.removeCallbacks(expire);
        getSystemService(InputMethodManager.class).hideSoftInputFromWindow(scroll.getWindowToken(), 0);
        content.removeAllViews();
        scroll.scrollTo(0, 0);
    }

    private void heading(String title, String caption) {
        beginScreen();
        content.setPadding(dp(22), dp(28), dp(22), dp(32));
        TextView brand = text("iDrug Home", 20, R.color.primary, 0, true);
        android.graphics.drawable.Drawable logo = androidx.appcompat.content.res.AppCompatResources.getDrawable(this, R.drawable.home);
        logo.setBounds(0, 0, dp(36), dp(36));
        brand.setCompoundDrawables(logo, null, null, null);
        brand.setCompoundDrawablePadding(dp(12));
        brand.setGravity(Gravity.CENTER_VERTICAL);
        if (caption != null) text(caption, 14, R.color.primary, 26, true);
        TextView h = text(title, 30, R.color.ink, caption == null ? 24 : 6, true);
        h.setLetterSpacing(-0.025f);
        h.setAccessibilityHeading(true);
        scroll.scrollTo(0, 0);
    }

    private void code(String value) {
        TextView v = text(value, 15, R.color.on_accent, 14, true);
        v.setTypeface(Typeface.MONOSPACE);
        v.setPadding(dp(18), dp(16), dp(18), dp(16));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(getColor(R.color.accent));
        bg.setCornerRadius(dp(20));
        v.setBackground(bg);
        v.setTextIsSelectable(true);
    }

    private TextInputEditText field(String title, String value, boolean secret) {
        TextInputLayout box = new TextInputLayout(this, null, com.google.android.material.R.attr.textInputOutlinedStyle);
        box.setHint(title);
        box.setBoxCornerRadii(dp(16), dp(16), dp(16), dp(16));
        TextInputEditText input = new TextInputEditText(box.getContext());
        input.setSingleLine(true);
        input.setSaveEnabled(false);
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        if (secret) {
            input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
            box.setEndIconMode(TextInputLayout.END_ICON_PASSWORD_TOGGLE);
        }
        input.setText(value);
        input.setTextSize(17);
        box.addView(input);
        add(box, 16);
        return input;
    }

    private MaterialCheckBox check(String label, boolean on) {
        MaterialCheckBox box = new MaterialCheckBox(this);
        box.setText(label);
        box.setMinHeight(dp(52));
        box.setChecked(on);
        box.setTextSize(16);
        return add(box, 12);
    }

    private MaterialButton action(String label, boolean primary, Runnable fn) {
        MaterialButton button = new MaterialButton(this);
        button.setText(label);
        button.setAllCaps(false);
        button.setTextSize(16);
        button.setMinHeight(dp(60));
        button.setCornerRadius(dp(28));
        if (!primary) {
            button.setBackgroundTintList(ColorStateList.valueOf(getColor(R.color.accent)));
            button.setTextColor(getColor(R.color.on_accent));
        }
        button.setOnClickListener(v -> fn.run());
        return add(button, primary ? 18 : 6);
    }

    private void hint(String value) { Toast.makeText(this, value, Toast.LENGTH_LONG).show(); }
    private void note(String value) { text(value, 16, R.color.muted, 14, false); }
    private TextView warning(String message) {
        TextView view = text("", 15, R.color.danger, 12, true);
        view.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        explain(view, message);
        return view;
    }
    private void explain(TextView view, String message) {
        view.setText(message);
        view.setVisibility(message == null || message.isEmpty() ? View.GONE : View.VISIBLE);
    }
}
