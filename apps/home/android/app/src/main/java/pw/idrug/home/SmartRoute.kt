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
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.foundation.selection.selectableGroup
import kotlinx.coroutines.launch

@Composable
internal fun ChoiceSheet(title:String,options:List<Pair<String,String?>>,current:Int,close:()->Unit,
    description:String?=null, pick:(Int)->Unit) {
    ProfileSheetScaffold(title=title,subtitle=description,onDismiss=close) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).selectableGroup()
            .padding(start=16.dp,end=16.dp,bottom=18.dp)) {
            options.forEachIndexed { index,(label,hint) ->
                SegmentedListItem(selected=index==current,onClick={close();pick(index)},
                    shapes=ListItemDefaults.segmentedShapes(index,options.size),
                    modifier=Modifier.semantics{role=Role.RadioButton},
                    colors=ListItemDefaults.segmentedColors(containerColor=MaterialTheme.colorScheme.surfaceContainer),
                    supportingContent=if(hint.isNullOrBlank()) null else { {Text(hint,style=MaterialTheme.typography.bodyMedium)} },
                    trailingContent={RadioButton(selected=index==current,onClick=null)}) {
                    Text(label,style=MaterialTheme.typography.titleMediumEmphasized)
                }
                if(index<options.lastIndex) GroupDivider()
            }
        }
    }
}

private val marks=mapOf("youtube" to R.drawable.ic_service_youtube, "telegram" to R.drawable.ic_service_telegram,
    "steam" to R.drawable.ic_service_steam, "discord" to R.drawable.ic_service_discord,
    "twitch" to R.drawable.ic_service_twitch, "spotify" to R.drawable.ic_service_spotify,
    "netflix" to R.drawable.ic_service_netflix, "playstation" to R.drawable.ic_service_playstation)

@Composable
private fun ServiceLogo(service:Service) {
    val mark=marks[service.id]
    when {
        mark!=null -> Image(painterResource(mark),null,Modifier.size(32.dp))
        service.id=="blocked" -> Icon(Icons.Rounded.Public,null,Modifier.size(32.dp),MaterialTheme.colorScheme.primary)
        else -> Surface(Modifier.size(32.dp),shape=CircleShape,color=MaterialTheme.colorScheme.secondaryContainer) {
            Box(contentAlignment=Alignment.Center) {
                Text(service.name.take(1).uppercase(),Modifier.clearAndSetSemantics{},style=MaterialTheme.typography.titleMediumEmphasized)
            }
        }
    }
}

@Composable
private fun ServiceRow(draft:Draft,service:Service,index:Int,count:Int,enabled:Boolean,toggle:()->Unit) {
    val selected=draft.on(service.id)
    val changed=draft.edited(service.id)
    val description=when {
        draft.mode==DeviceMode.SELECTED -> if(selected) "Через VPN" else "Напрямую"
        changed -> if(selected) "Изменено · через VPN" else "Изменено · напрямую"
        selected -> "Через VPN"
        else -> "Напрямую"
    }
    SegmentedListItem(checked=selected,onCheckedChange={toggle()},enabled=enabled,
        shapes=ListItemDefaults.segmentedShapes(index,count),
        colors=ListItemDefaults.segmentedColors(containerColor=MaterialTheme.colorScheme.surfaceContainerLow,
            selectedContainerColor=MaterialTheme.colorScheme.surfaceContainerLow),
        leadingContent={ ServiceLogo(service) },
        supportingContent={Text(description,style=MaterialTheme.typography.bodyMedium,
            color=if(changed) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)},
        trailingContent={Switch(checked=selected,onCheckedChange=null,enabled=enabled)}) {
        Text(service.name,style=MaterialTheme.typography.titleMediumEmphasized)
    }
    if(index<count-1) GroupDivider()
}

@Composable
private fun DeviceSettings(store:RouterStore,draft:Draft,update:(Draft)->Unit) {
    val s=store.sample ?: return
    val plan=draft.plan
    val lease=s.leases[draft.target]
    val value=draft.value
    var dialog by remember { mutableStateOf("") }
    val close={dialog=""}
    val editable=!store.busy && !store.conflict
    val remembered=draft.target in plan.known
    val count=if(remembered)4 else 3
    val name=value.alias.ifBlank {lease?.name?.ifBlank { null } ?: lease?.ip ?: draft.target}
    val enabled=s.pilot?.optBoolean("active")==true
    Section("Настройки устройства")
    MenuRow("Название",name,Icons.Rounded.Edit,0,count,editable){dialog="rename"}
    MenuRow("Режим VPN",draft.mode.title,Icons.Rounded.Route,1,count,editable && !value.blocked){dialog="mode"}
    ToggleRow("Заблокировать интернет","Действует, пока включён VPN на роутере",
        Icons.Rounded.Block,value.blocked,2,count,editable) { check ->
        if (check) dialog="block" else update(draft.copy(value=value.copy(blocked=false)))
    }
    if(remembered) MenuRow("Забыть настройки",null,Icons.Rounded.DeleteOutline,3,count,editable){dialog="forget"}
    if (value.blocked && !enabled) Hint("Блокировка начнёт действовать после включения VPN.",true)
    if (!value.blocked && draft.mode==DeviceMode.DIRECT) Hint("Все сайты и приложения открываются напрямую. Выбор сервисов сохранён.")
    when(dialog) {
        "rename" -> InputName("Название устройства",value.alias,close) {
            update(draft.copy(value=value.copy(alias=it)))
        }
        "mode" -> {
            val modes=DeviceMode.entries.filter { it!=DeviceMode.SELECTED || s.selective }
            ChoiceSheet("Режим VPN",modes.map { it.title to it.hint },modes.indexOf(draft.mode),close,
                if(s.selective) null else "Обновите пакет для выбора отдельных сервисов.") {
                update(draft.changeMode(modes[it]))
            }
        }
        "block" -> Confirm("Заблокировать интернет?", "После применения $name потеряет доступ к интернету через этот роутер при включённом VPN.",
            "Заблокировать",close,true) { update(draft.copy(value=value.copy(blocked=true))) }
        "forget" -> Confirm("Забыть настройки?", "Имя, блокировка и правила для $name будут сброшены. Если устройство подключено, оно останется в Обзоре.",
            "Сбросить",close,true) { update(draft.copy(forget=true)) }
    }
}

@Composable
internal fun SmartRoute(
    store:RouterStore, draft:Draft, update:(Draft)->Unit,
    list:LazyListState,period:Int,selectPeriod:(Int)->Unit
) {
    val network=store.sample ?: return
    val catalog=draft.catalog
    val personal=!draft.home
    val mac=draft.target
    val lease=network.leases[mac]
    val selected=draft.mode==DeviceMode.SELECTED
    val enabled=!store.busy && !store.conflict
    var query by rememberSaveable(mac) { mutableStateOf("") }
    var changed by rememberSaveable(mac,selected) { mutableStateOf(false) }
    var reset by remember { mutableStateOf(false) }
    val services=remember(draft,query,changed) {
        val key=query.lowercase().trim()
        catalog.entries.filter { it.search.contains(key) && (!changed || draft.edited(it.id)) }
    }
    Pane(list) {
        if(personal) {
            item("details") {
                val summary=listOfNotNull(lease?.ip ?: "Вне сети",mac).joinToString(" · ")
                Text(summary,Modifier.padding(horizontal=4.dp,vertical=8.dp),style=MaterialTheme.typography.bodyMedium,
                    color=MaterialTheme.colorScheme.onSurfaceVariant)
                if (lease!=null || network.history) {
                    val chart=store.graphFor(mac,period)
                    TrafficGraph(chart,lease?.speed.takeUnless { store.stale },network.history,period,selectPeriod,
                        lease?.sample==null && chart?.duration==null,store.chartError,"Трафик IPv4")
                    lease?.sample?.let { sample ->
                        Hint("С ${timeLabel(sample.since,"d MMM, HH:mm")}   ↓ ${bytes(sample.rx)}   ↑ ${bytes(sample.tx)}")
                    }
                }
            }
            if (draft.forget) {
                item {Hint("Настройки будут сброшены после применения.")}
                return@Pane
            }
            item("controls") { DeviceSettings(store,draft,update) }
            if (draft.mode==DeviceMode.DIRECT || draft.value.blocked) return@Pane
        }
        item("services") {
            if(personal) Section(if(selected) "Через VPN" else "Сервисы")
            Text(when {
                selected -> "Включите VPN для нужных сервисов. Остальной трафик пойдёт напрямую."
                personal -> "Устройство использует Smart для дома. Изменения здесь действуют только на нём."
                network.geo -> "Для всего дома и новых устройств. Российские сайты открываются напрямую, остальные через VPN."
                else -> "Для всего дома и новых устройств. Остальной трафик идёт напрямую."
            },modifier=Modifier.padding(start=4.dp,end=4.dp,bottom=10.dp),style=MaterialTheme.typography.bodyLarge)
            if (network.pilot?.optBoolean("active")!=true) Hint("VPN выключен. Правила начнут работать при включении.",true)
            SearchField(query,"Найти сервис"){query=it}
            FlowRow(horizontalArrangement=Arrangement.spacedBy(8.dp),modifier=Modifier.padding(bottom=6.dp).fillMaxWidth()) {
                FilterChip(selected=!changed,onClick={changed=false},label={Text("Все · ${catalog.entries.size}")})
                FilterChip(selected=changed,onClick={changed=true},label={
                    Text((if(selected)"Выбрано" else "Изменения")+" · "+draft.changes)
                })
                if(draft.changes>0) IconButton(onClick={reset=true},enabled=enabled) {
                    Icon(Icons.Rounded.RestartAlt,if(selected)"Очистить выбор" else "Сбросить изменения")
                }
            }
            if(services.isEmpty()) Hint(when {
                query.isNotBlank() -> "Сервис не найден"
                selected -> "Ещё ничего не выбрано"
                personal -> "Сейчас всё как дома"
                else -> "Действуют стандартные правила iDrug Smart"
            })
        }
        itemsIndexed(services,key={_,service-> "service/"+service.id}) {index,service->
            ServiceRow(draft,service,index,services.size,enabled) {update(draft.toggle(service.id))}
        }
    }
    if(reset) Confirm(if(selected)"Очистить выбор?" else "Сбросить изменения?",when {
        selected -> "Все сервисы будут идти напрямую."
        personal -> "Для сервисов этого устройства будут действовать правила дома."
        else -> "Восстановим стандартные правила iDrug Smart. Личные настройки устройств сохранятся."
    },if(selected)"Очистить" else "Сбросить",{reset=false}) {
        changed=false;query="";update(draft.clearRules())
    }
}

@Composable
internal fun ApplyBar(enabled:Boolean,busy:Boolean,discard:()->Unit,save:()->Unit) {
    Surface(tonalElevation=4.dp,color=MaterialTheme.colorScheme.surfaceContainer) {
        Row(Modifier.fillMaxWidth().padding(horizontal=16.dp,vertical=10.dp),verticalAlignment=Alignment.CenterVertically,
            horizontalArrangement=Arrangement.spacedBy(8.dp)) {
            OutlinedButton(onClick=discard,enabled=!busy,modifier=Modifier.weight(1f).heightIn(min=48.dp)) {Text("Отменить",textAlign=TextAlign.Center)}
            Button(onClick=save,enabled=enabled,modifier=Modifier.weight(1.25f).heightIn(min=48.dp)) {
                if (busy) CircularProgressIndicator(Modifier.size(22.dp),color=MaterialTheme.colorScheme.onPrimary,strokeWidth=2.dp)
                else Text("Применить",textAlign=TextAlign.Center)
            }
        }
    }
}
