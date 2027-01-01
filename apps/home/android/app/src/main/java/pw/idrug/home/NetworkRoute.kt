@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)
package pw.idrug.home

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
import android.content.Intent
import androidx.compose.material.icons.automirrored.rounded.CallSplit
import android.provider.Settings
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.platform.LocalContext
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import org.json.JSONObject

@Composable
internal fun NetworkRoute(store:RouterStore,editor:WifiEditor,list:LazyListState,open:(Page)->Unit) {
    val net=store.sample ?: return
    val profile=editor.profile
    val status=net.system.optJSONObject("wifi")
    var showNames by remember { mutableStateOf(false) }
    Pane(list) {
        item("wifi") {
            Section("Wi-Fi") {
                if(editor.loading) CircularProgressIndicator(Modifier.padding(12.dp).size(20.dp),strokeWidth=2.dp)
                else IconButton(enabled=!editor.dirty && !editor.applying && !editor.waiting,onClick=editor::read){
                    Icon(Icons.Rounded.Refresh,"Обновить Wi-Fi")
                }
            }
            if(editor.firmwareImage) Hint("Лабораторный образ: параметры Wi-Fi только для чтения. Настройте сеть через LuCI на стенде.")
            Band.entries.forEachIndexed { index,band->
                val radio=profile?.band(band)
                val ssid=radio?.draft?.ssid ?: status?.optString("ssid"+band.suffix).orEmpty()
                val channel=radio?.actualChannel?.takeIf{it>0} ?: status?.optInt("channel"+band.suffix,0) ?: 0
                val security=radio?.draft?.security ?: status?.optString("security"+band.suffix).orEmpty()
                val info=if(ssid.isBlank()) "Нет данных" else listOfNotNull(
                    if(channel!=0) "Канал $channel" else null,
                    radio?.actualMode?.width()?.takeIf{it.isNotBlank()}?.let {"$it МГц"},
                    security.takeIf{it.isNotBlank()}).joinToString(" · ")
                MenuRow(band.title, listOf(ssid,info).filter { it.isNotBlank() }.joinToString("\n"),
                    if(index==0) Icons.Rounded.Wifi else Icons.Rounded.WifiTethering,index,3,radio!=null && !editor.loading) {
                    open(if(index==0)Page.LOW else Page.HIGH)
                }
            }
            MenuRow(when(profile?.same){true->"Разделить сети";false->"Объединить сети";null->"Диапазоны Wi-Fi"},when(profile?.same){
                true->"Одно имя для двух диапазонов"
                false->"Разные имена для 2,4 и 5 ГГц"
                null->"Объединить или разделить"
            }, Icons.AutoMirrored.Rounded.CallSplit,2,3,editor.editable){showNames=true}
            if(profile!=null && !profile.editable && !editor.loading) Hint("Настройки доступны для чтения. Проверьте обе сети и несохранённые изменения в LuCI.")
            if(editor.problem!=null && profile==null) Hint(editor.problem!!,true)
        }
        item("router") {
            Section("Роутер")
            MenuRow(net.model,"OpenWrt "+net.system.optString("release","—"),Icons.Rounded.Router,0,4){open(Page.INFO)}
            MenuRow("Резервные копии","Правила Smart и имена устройств",Icons.Rounded.SettingsBackupRestore,1,4){open(Page.BACKUP)}
            MenuRow("Журнал событий",net.events.firstOrNull()?.let { timeLabel(it.optLong("time"),"d MMM, HH:mm") },
                Icons.Rounded.History,2,4){open(Page.EVENTS)}
            MenuRow("Сменить роутер",store.address,Icons.Rounded.SwapHoriz,3,4,!store.busy){open(Page.PICKER)}
        }
    }
    if(showNames && profile!=null) BandsDialog(profile,{showNames=false},editor::update)
}

@Composable
private fun SsidInput(name:String,title:String,update:(String)->Unit) {
    OutlinedTextField(name,{ if(it.length<=64)update(it) },Modifier.fillMaxWidth(),singleLine=true,
        isError=!name.validSsid(),label={Text(title)},supportingText={
            Text(if(name.trim()!=name)"Уберите пробелы по краям" else "${name.toByteArray().size} из 32 байт")
        })
}

@Composable
private fun BandsDialog(w:WifiProfile,close:()->Unit,save:(WifiProfile)->Unit) {
    val merging=!w.same
    var name by remember { mutableStateOf(w.low.draft.ssid) }
    var high by remember { mutableStateOf(w.high.draft.ssid) }
    val ok=name.validSsid() && (if(merging) w.sharedCompatible else high.validSsid() && high!=name)
    FormSheet(if(merging)"Объединить сети" else "Разделить сети",Icons.Rounded.Wifi,close,ok,{
        fun Radio.changedTo(ssid:String)=copy(draft=draft.copy(ssid=ssid,password=""))
        save(w.copy(low=w.low.changedTo(name),high=w.high.changedTo(if(merging)name else high)));close()
    }) {
        Text(if(merging)"Устройства смогут сами выбирать между 2,4 и 5 ГГц." else
                "Для каждого диапазона можно будет выбрать сеть вручную. Пароли сохранятся.")
            SsidInput(name,if(merging)"Общее имя Wi-Fi" else "2,4 ГГц"){name=it}
            if(!merging) {
                SsidInput(high,"5 ГГц"){high=it}
                if(name==high) Hint("Укажите разные имена.")
            } else if(!w.sharedCompatible) Hint("Сначала выберите одинаковую защиту для обоих диапазонов.",true)
            else if(w.low.canPassword) Hint("При применении потребуется общий пароль.")
            if(w.low.draft.password.isNotEmpty() || w.high.draft.password.isNotEmpty())
                Hint("Ранее введённые пароли в черновике будут сброшены.")
    }
}

@Composable
private fun RenameWifi(w:WifiProfile,band:Band,close:()->Unit,save:(WifiProfile)->Unit) {
    val old=w.band(band).draft.ssid
    var name by remember { mutableStateOf(old) }
    val other=if(band==Band.LOW) w.high else w.low
    val conflict=!w.same && name==other.draft.ssid
    FormSheet("Имя сети",Icons.Rounded.Wifi,close,old!=name && name.validSsid() && !conflict,{
        save(w.change(band,w.same){it.copy(ssid=name)});close()
    }) {
            SsidInput(name,if(w.same)"2,4 и 5 ГГц" else band.title){name=it}
            if(conflict) Hint("Это имя занято. Для одной сети выберите «Объединить сети» на вкладке «Сеть».",true)
    }
}

@Composable
private fun PasswordInput(subtitle:String,initial:String,required:Boolean,close:()->Unit,dismissOnSave:Boolean=true,save:(String)->Unit) {
    // Deliberately remember only in process. Passwords must never enter saved instance state.
    var text by remember { mutableStateOf(initial) }
    var check by remember { mutableStateOf("") }
    var reveal by remember { mutableStateOf(false) }
    val transform=if(reveal)VisualTransformation.None else PasswordVisualTransformation()
    val options=KeyboardOptions(keyboardType=KeyboardType.Password,autoCorrectEnabled=false)
    val valid=if(text.isEmpty()) !required && initial.isNotEmpty() && check.isEmpty()
        else text.validPassword() && check==text
    FormSheet("Новый пароль",Icons.Rounded.Key,close,valid,{save(text);if(dismissOnSave)close()}) {
            Text(subtitle)
            OutlinedTextField(text,{text=it.take(80)},Modifier.fillMaxWidth(),label={Text("Пароль")},singleLine=true,
                isError=text.isNotEmpty() && !text.validPassword(),visualTransformation=transform,keyboardOptions=options,
                trailingIcon={IconButton(onClick={reveal=!reveal}) {
                    Icon(if(reveal) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility,if(reveal)"Скрыть" else "Показать")
                }},supportingText={Text("8–63 символа. Латиница, цифры и знаки.")})
            OutlinedTextField(check,{check=it.take(80)},Modifier.fillMaxWidth(),label={Text("Повторите пароль")},
                keyboardOptions=options,singleLine=true,visualTransformation=transform,isError=check.isNotEmpty() && check!=text,
                supportingText={Text(if(check.isNotEmpty() && check!=text)"Пароли различаются" else " ")})
            if(initial.isNotEmpty() && !required) TextButton(onClick={save("");close()}) {Text("Оставить прежний пароль")}
    }
}

@Composable
internal fun RadioRoute(editor:WifiEditor,band:Band) {
    val wifi=editor.profile
    if(wifi==null) {
        Pane {item { Hint(editor.problem ?: "Получаем настройки…") }}
        return
    }
    val radio=wifi.band(band)
    val v=radio.draft
    val enabled=editor.editable
    var choose by remember(band) { mutableStateOf("") }
    val close={choose=""}
    fun change(shared:Boolean=false, fn:(RadioValues)->RadioValues)=editor.update(wifi.change(band,shared,fn))
    val sharing=wifi.same
    val selectable=if(sharing) radio.securities.filter { it in wifi.low.securities && it in wifi.high.securities } else radio.securities
    val credentials=radio.canPassword && (!sharing || wifi.sharedCompatible)
    val modes=radio.modes[v.channel].orEmpty()
    val channels=radio.modes.filterValues{v.mode in it}.keys.toList()
    val label=if(sharing)"2,4 и 5 ГГц" else band.title
    Pane {
        item {
            Section(if(sharing)"Доступ · оба диапазона" else "Доступ")
            MenuRow("Имя сети",v.ssid,Icons.Rounded.Wifi,0,3,enabled){choose="name"}
            MenuRow("Пароль",when {
                v.password.isNotEmpty()->"Задан новый пароль"
                radio.needsKey -> "Требуется новый пароль"
                !radio.canPassword -> "Недоступно для этой защиты"
                else -> "••••••••"
            },Icons.Rounded.Key,1,3,enabled && credentials){choose="password"}
            MenuRow("Защита",v.security,Icons.Rounded.Shield,2,3,enabled && selectable.size>1){choose="security"}
            if(radio.needsKey && v.password.isEmpty()) Hint("Задайте новый пароль после смены защиты.",true)
        }
        item {
            Section("Радиомодуль")
            if(!radio.advanced) {
                Hint("Для выбора канала и мощности нужен пакет iDrug Home 0.18 и доступ к данным радиомодуля.")
            } else {
                val channelHint=if(radio.actualChannel>0 && v.channel!=radio.actualChannel.toString()) " · сейчас ${radio.actualChannel}" else ""
                val powerHint=radio.actualPower?.takeIf{it.toString()!=v.power}?.let{" · сейчас $it дБм"}.orEmpty()
                MenuRow("Канал",v.channel.channelName()+channelHint,Icons.Rounded.Tune,0,5,enabled && channels.size>1){choose="channel"}
                MenuRow("Стандарт и ширина",v.mode.modeName(),Icons.Rounded.SettingsInputAntenna,1,5,enabled && modes.size>1){choose="mode"}
                MenuRow("Мощность передатчика",v.power.dbm()+powerHint,Icons.Rounded.NetworkCheck,2,5,enabled && radio.powers.size>1){choose="power"}
                ToggleRow("Скрыть имя сети","При первом подключении имя придётся ввести вручную",
                    Icons.Rounded.VisibilityOff,v.hidden,3,5,enabled){checked->change {it.copy(hidden=checked)}}
                ToggleRow("Изоляция клиентов","Запретить прямой обмен между устройствами на этой точке доступа",
                    Icons.Rounded.DeviceHub,v.isolate,4,5,enabled){checked->change {it.copy(isolate=checked)}}
                if(radio.country.isNotEmpty()) Hint("Регион ${radio.country} · доступны совместимые каналы для выбранной ширины.")
            }
        }
        if(!wifi.editable) item {Hint("Только чтение. Обновите Wi-Fi на вкладке «Сеть».",true)}
    }
    when(choose) {
        "name"->RenameWifi(wifi,band,close,editor::update)
        "password"->PasswordInput(label,v.password,radio.needsKey,close){p->change(sharing){it.copy(password=p)}}
        "security"->ChoiceSheet("Защита Wi-Fi",selectable.map {
            it to when(it) {"WPA3"->"Требуется поддержка WPA3 на всех устройствах"
                "WPA2/WPA3"->"Подходит для новых и старых устройств"
                else->"Для совместимости со старыми устройствами"}
        },selectable.indexOf(v.security),close,"После смены защиты понадобится новый пароль.") {i->
            if(v.security!=selectable[i]) change(sharing){it.copy(security=selectable[i],password="")}
        }
        "channel"->ChoiceSheet("Канал",channels.map{it.channelName() to if(it==radio.actualChannel.toString())"Сейчас" else null},
            channels.indexOf(v.channel),close,band.title+" · "+v.mode.modeName()){i->change {it.copy(channel=channels[i])}}
        "mode"->ChoiceSheet("Стандарт и ширина",modes.map{it.modeName() to null},modes.indexOf(v.mode),close,
            "Канал ${v.channel.channelName()}. Для большей ширины может потребоваться другой канал.") {i-> change {it.copy(mode=modes[i])}}
        "power"->ChoiceSheet("Мощность передатчика",radio.powers.map {it.dbm() to null},radio.powers.indexOf(v.power),close,
            "Верхняя граница. Реальную мощность выбирает радиомодуль."){i->change {it.copy(power=radio.powers[i])}}
    }
}

@Composable
internal fun WifiConfirmation(editor:WifiEditor,close:()->Unit) {
    val profile=editor.profile ?:return
    val merge=profile.same && profile.low.initial.ssid!=profile.high.initial.ssid
    val required=listOf(profile.low,profile.high).firstOrNull {
        (it.needsKey || (merge && it.canPassword)) && it.draft.password.isEmpty()
    }
    if(required!=null) {
        key(required.band) {
            PasswordInput(if(profile.same)"2,4 и 5 ГГц" else required.band.title,"",true,close,dismissOnSave=false){
                editor.update(profile.change(required.band,profile.same){v->v.copy(password=it)})
            }
        }
    } else {
        val changes=listOf(profile.low,profile.high).filter { it.dirty }.joinToString("\n") {
            it.band.title+" · "+it.changes().joinToString(", ")
        }
        Confirm("Применить Wi-Fi?",changes+"\n\nСвязь на время прервётся. Подключитесь снова и подтвердите настройки за 2 минуты, иначе роутер вернёт прежние.",
            "Применить",close,ok=editor::apply)
    }
}

@Composable
internal fun Reconnect(editor:WifiEditor) {
    val context=LocalContext.current
    val allowed=editor.canConfirm
    AlertDialog(modifier=Modifier.width(352.dp),onDismissRequest={},title={Text("Подключитесь к Wi-Fi")},text={
        Column(Modifier.verticalScroll(rememberScrollState()),verticalArrangement=Arrangement.spacedBy(12.dp)) {
            Text("Вернитесь в домашнюю сеть. Если не подтвердить подключение, роутер восстановит предыдущие настройки.")
            LinearProgressIndicator(progress={editor.remaining/120f},modifier=Modifier.fillMaxWidth())
            Text("До отката · ${editor.remaining} с",style=MaterialTheme.typography.titleMediumEmphasized)
            editor.problem?.let{Hint(it,true)}
        }
    },confirmButton={ Button(onClick=editor::confirm,enabled=allowed){Text("Подтвердить")} },
    dismissButton={OutlinedButton(onClick={
        runCatching {context.startActivity(Intent(Settings.ACTION_WIFI_SETTINGS))}
    }){Text("Открыть Wi-Fi")}})
}
