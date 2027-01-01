@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)
package pw.idrug.home

import androidx.core.content.edit

import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import android.content.Context
import android.net.Uri
import android.os.Build
import androidx.compose.ui.platform.LocalContext
import androidx.appcompat.app.AppCompatActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.lazy.itemsIndexed
import kotlinx.coroutines.*
import org.json.JSONObject

internal class DisplaySettings(context:Context) {
    private val saved=context.getSharedPreferences("appearance",Context.MODE_PRIVATE)
    val intervals=listOf(2,5,10,30)
    val themes=listOf("Как в системе","Светлая","Тёмная")
    var interval by mutableIntStateOf(saved.getInt("seconds",5).takeIf { it in intervals } ?: 5)
        private set
    var theme by mutableIntStateOf(saved.getInt("theme",0).coerceIn(themes.indices))
        private set
    var dynamic by mutableStateOf(saved.getBoolean("dynamic",true))
        private set
    var motion by mutableStateOf(saved.getBoolean("motion",true))
        private set
    fun chooseInterval(i:Int) { interval=intervals[i];saved.edit { putInt("seconds",interval) } }
    fun chooseTheme(i:Int) { theme=i;saved.edit { putInt("theme",i) } }
    fun colors(value:Boolean) { dynamic=value;saved.edit { putBoolean("dynamic",value) } }
    fun animate(value:Boolean) { motion=value;saved.edit { putBoolean("motion",value) } }
}

@Composable
internal fun Preferences(account:ProfileController,display:DisplaySettings,host:AppCompatActivity) {
    var locked by remember { mutableStateOf(HomeLock.enabled(host)) }
    var choose by remember { mutableStateOf("") }
    val session=account.ui.loggedIn
    val hasColors=Build.VERSION.SDK_INT>=31
    Pane {
        item {
            Section("Вход в приложение")
            ToggleRow("Защита входа","Отпечаток, лицо или код телефона", Icons.Rounded.Fingerprint,
                locked,0,if(session)2 else 1,!account.busy) {
                HomeLock.settings(host) {
                    locked=HomeLock.enabled(host)
                    if(!locked) account.entered(null)
                }
            }
            if(session) ToggleRow("Запомнить вход в iDrug",if(!locked)"Сначала включите защиту входа" else "На этом телефоне",
                Icons.Rounded.Key,account.remember,1,2,!account.busy && locked,account::persist)
        }
        item {
            Section("Оформление")
            val count=if(hasColors)3 else 2
            MenuRow("Тема",display.themes[display.theme],Icons.Rounded.DarkMode,0,count){choose="theme"}
            if(hasColors) ToggleRow("Цвета Android","Использовать системную палитру",Icons.Rounded.Palette,display.dynamic,1,count,onToggle=display::colors)
            ToggleRow("Анимация переходов",null,Icons.Rounded.Animation,display.motion,count-1,count,onToggle=display::animate)
        }
        item {
            Section("Данные")
            MenuRow("Обновление показаний","Каждые ${display.interval} с",Icons.Rounded.Refresh,0,1){choose="time"}
            Hint("Интервал действует, пока открыта панель. Роутер записывает историю отдельно.")
            Section("О приложении")
            MenuRow("iDrug Home","Версия ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",Icons.Rounded.Info,0,1)
        }
    }
    when(choose) {
        "theme" -> ChoiceSheet("Тема",display.themes.map { it to null },display.theme,{choose=""},pick=display::chooseTheme)
        "time" -> ChoiceSheet("Обновление показаний",display.intervals.map { "$it с" to null },
            display.intervals.indexOf(display.interval),{choose=""},pick=display::chooseInterval)
    }
}

@Composable
internal fun Journal(network:NetworkSample) {
    var warnings by rememberSaveable { mutableStateOf(false) }
    val entries=network.events.filter { !warnings || it.optString("level")=="warn" }
    Pane {
        item {
            Row(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                FilterChip(selected=!warnings,onClick={warnings=false},label={Text("Все")})
                FilterChip(selected=warnings,onClick={warnings=true},label={Text("Предупреждения")})
            }
            Hint("Последние 64 события с запуска службы.")
            if(entries.isEmpty()) Hint(if(warnings)"Предупреждений нет" else "Событий пока нет")
        }
        itemsIndexed(entries){i,row->
            val warning=row.optString("level")=="warn"
            val date=row.optLong("time",0)
            MenuRow(row.optString("message"),if(date>0) timeLabel(date,"d MMM, HH:mm:ss") else null,
                if(warning) Icons.Rounded.WarningAmber else Icons.Rounded.Info,i,entries.size)
        }
    }
}

@Composable
private fun rememberDocument(store:RouterStore,type:String,finish:String,bytes:()->ByteArray):(String)->Unit {
    val context=LocalContext.current
    val scope=rememberCoroutineScope()
    var writing by remember { mutableStateOf(false) }
    val selection=remember(store,type) { DocumentSelection() }
    val launcher=rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(type)) { uri->
        val data=selection.take()
        if(uri!=null && uri.scheme=="content") {
            if(data==null) store.message("Выберите файл заново: исходные данные изменились.")
            else scope.launch {
                writing=true
                try {
                    withContext(Dispatchers.IO) {
                        val result=data()
                        require(result.isNotEmpty())
                        requireNotNull(context.contentResolver.openOutputStream(uri,"wt")).use { it.write(result) }
                    }
                    store.message(finish)
                } catch (cancel:CancellationException) {throw cancel}
                catch (_:Exception) { store.message("Не удалось проверить и сохранить файл.") }
                finally { writing=false }
            }
        }
    }
    if(writing) AlertDialog(onDismissRequest={},title={Text("Сохраняем файл")},text={LinearProgressIndicator(Modifier.fillMaxWidth())},confirmButton={})
    return {name-> if(!writing && selection.begin(bytes)) runCatching { launcher.launch(name) }.onFailure {
        selection.take()
        store.message("Выбор файла недоступен.")
    } }
}

@Composable
internal fun Maintenance(store:RouterStore,firmwareImage:Boolean=false,checkUpgrade:()->Unit) {
    val s=store.sample ?: return
    val stats=s.system
    val board=stats.optString("board")
    val context=LocalContext.current
    val firmware=rememberDocument(store,"application/octet-stream","Образ OpenWrt проверен и сохранён") {
        ReleaseApi.open(context).firmware(board)
    }
    var confirm by remember { mutableStateOf(false) }
    fun memory(key:String)=stats.optLong(key,-1).takeIf { it>=0L }?.let { bytes(it*1024) } ?: "—"
    val loads=listOf("load1","load5","load15").joinToString("  /  ") { key->
        stats.optDouble(key).takeIf { it.isFinite() }?.let { magnitude(it) } ?: "—"
    }
    Pane {
        item {
            Section(s.model)
            MenuRow("Адрес роутера",store.address,Icons.Rounded.Router,0,3)
            MenuRow("OpenWrt",stats.optString("release","—"),Icons.Rounded.Dns,1,3)
            val current=s.version==ReleaseApi.VERSION
            val upgrade=if(current || firmwareImage) null else checkUpgrade
            MenuRow("iDrug Home",if(firmwareImage) "${s.version} · лабораторный образ" else if(current) "${s.version} · версия из приложения" else "${s.version} · проверить обновление",
                Icons.Rounded.Widgets,2,3,!store.busy,click=upgrade)
            Section("Состояние")
            MenuRow("Время работы",elapsed(s.uptime),Icons.Rounded.Schedule,0,6)
            MenuRow("Загрузка процессора",s.cpu()?.let{"$it%"} ?: "—",Icons.Rounded.Memory,1,6)
            MenuRow("Нагрузка за 1, 5 и 15 минут",loads,Icons.Rounded.Timeline,2,6)
            MenuRow("Оперативная память","Свободно ${memory("availableKiB")} из ${memory("totalKiB")}",Icons.Rounded.Storage,3,6)
            MenuRow("Память iDrug Home",memory("agentRSSKiB"),Icons.Rounded.DataUsage,4,6)
            MenuRow("Хранилище","Свободно ${memory("diskAvailableKiB")} из ${memory("diskTotalKiB")}",Icons.Rounded.SdStorage,5,6)
        }
        if(!firmwareImage && board==ReleaseApi.BOARD) item {
            Section("Прошивка")
            MenuRow("Скачать образ OpenWrt","25.12.7 · WR3000S v1",Icons.Rounded.Download,0,1){confirm=true}
        }
        if(firmwareImage) item {
            Section("Прошивка")
            Hint("Обновление этого лабораторного образа и восстановление выполняются отдельно на стенде. Пакеты Cudy и автоматическая прошивка недоступны.")
        }
    }
    if(confirm) Confirm("Скачать OpenWrt?", "Проверим контрольную сумму образа для стандартной разметки WR3000S v1. Прошивка роутера останется прежней.",
        "Скачать",{confirm=false}) {firmware(ReleaseApi.FIRMWARE)}
}

@Composable
internal fun BackupRoute(store:RouterStore,convertOnly:Boolean=false) {
    val p=store.plan ?: return
    val catalog=store.catalog ?: return
    val s=store.sample ?: return
    val context=LocalContext.current
    val scope=rememberCoroutineScope()
    val export=rememberDocument(store,"application/json","Резервная копия сохранена"){p.backup()}
    var incoming by remember(p) { mutableStateOf<PolicyBackup?>(null) }
    var prompt by remember(p) {mutableStateOf("")}
    val import=rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) {uri:Uri?->
        if(uri!=null && uri.scheme=="content") scope.launch {
            try {
                val config=withContext(Dispatchers.IO) {
                    val data=requireNotNull(context.contentResolver.openInputStream(uri)).use {ReleaseApi.bounded(it,258*1024)}
                    PolicyBackup.read(data,catalog,s.selective)
                }
                if(store.plan===p) {incoming=config;prompt="import"}
                else store.message("Настройки изменились. Выберите файл заново.")
            } catch (cancel:CancellationException){throw cancel}
            catch (_:Exception){store.message("Файл повреждён или несовместим с этой версией Smart.")}
        }
    }
    val close={prompt="";incoming=null}
    Pane {
        item {
            if(convertOnly) {
                Section("Переход на Smart")
                Hint("В прежнем формате есть правила, которые нельзя изменить здесь. Сохраните копию перед переходом.")
            } else Section("Правила и имена устройств")
            MenuRow("Сохранить копию","Версия ${p.version} · JSON",Icons.Rounded.SaveAlt,0,2,!store.stale) {
                export("iDrug-Home-${p.version}.json")
            }
            if(convertOnly) MenuRow("Перейти на Smart",null,Icons.Rounded.AutoAwesome,1,2,store.writable){prompt="convert"}
            else MenuRow("Восстановить из файла",null,Icons.Rounded.RestorePage,1,2,store.writable) {
                runCatching {import.launch(arrayOf("application/json","application/octet-stream","text/plain"))}
                    .onFailure { store.message("Выбор файла недоступен.") }
            }
            Hint("В копии есть MAC-адреса и настройки Smart. Пароли Wi-Fi, ключи VPN и настройки OpenWrt в неё не входят.")
        }
        if(!convertOnly) item {
            val undo=store.undo.lastOrNull()
            val redo=store.redo.lastOrNull()
            Section("Изменения за сеанс")
            MenuRow("Отменить действие",undo?.title,Icons.Rounded.History,0,2,store.writable && undo!=null){prompt="undo"}
            MenuRow("Повторить действие",redo?.title,Icons.Rounded.Update,1,2,store.writable && redo!=null){prompt="redo"}
            Hint("Доступны 10 последних действий с правилами в этом сеансе. История сбрасывается, если настройки изменились на другом устройстве.")
        }
    }
    when(prompt) {
        "import" -> incoming?.let { next ->
            Confirm("Восстановить правила?", next.summary()+"\n\nЭти данные заменят текущие настройки Smart. VPN может ненадолго прерваться.",
                "Восстановить",close,true) {store.save(p,next.config,"Восстановление из файла")}
        }
        "convert" -> Confirm("Перейти на Smart?", "Сохраним имена, блокировки устройств и переключатели сервисов. Старые списки, правила для сайтов, режимы и запреты сервисов будут удалены.",
            "Перейти",close,true) {store.save(p,p.convert(catalog,s.geo),"Переход на Smart")}
        "undo","redo" -> {
            val redo=prompt=="redo"
            Confirm(if(redo)"Повторить действие?" else "Отменить действие?","Выбранные настройки будут применены к роутеру.",
                "Применить",close){store.restore(redo)}
        }
    }
}
