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
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.ui.res.painterResource
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.animation.AnimatedVisibility
import kotlin.math.roundToInt

internal fun NetworkSample.cpu() = system.optDouble("cpuPercent").takeIf { it in 0.0..100.0 }?.roundToInt()
internal fun NetworkSample.ram():Int? {
    val total=system.optLong("totalKiB")
    val free=system.optLong("availableKiB",-1)
    return if(total<=0L || free !in 0L..total) null else (100.0*(total-free)/total).roundToInt()
}

@Composable
private fun Health(label:String,value:String,modifier:Modifier) {
    Column(modifier.semantics(mergeDescendants=true){}) {
        Text(value,style=MaterialTheme.typography.titleMediumEmphasized)
        Text(label,style=MaterialTheme.typography.labelMedium,color=MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun PowerCard(store:RouterStore, openProfile:()->Unit) {
    val s=store.sample ?: return
    val p=s.pilot
    val colors=MaterialTheme.colorScheme
    val active=p?.optBoolean("active")==true
    val wanted=p?.optBoolean("auto")==true
    val large=LocalDensity.current.fontScale>1.3f
    val title=when {
        store.stale -> "Нет связи"
        p==null -> "Подключить VPN"
        active -> "VPN включён"
        wanted -> "Восстанавливаем VPN"
        else -> "VPN выключен"
    }
    val haptic=LocalHapticFeedback.current
    Surface(color=if(active && !store.stale) colors.secondaryContainer else colors.surfaceContainerHigh,
        shape=MaterialTheme.shapes.extraLarge,modifier=Modifier.fillMaxWidth()) {
        Column(Modifier.padding(18.dp),verticalArrangement=Arrangement.spacedBy(14.dp)) {
            Row(verticalAlignment=Alignment.CenterVertically,horizontalArrangement=Arrangement.spacedBy(10.dp)) {
                Column(Modifier.weight(1f)) {
                    Text(s.model,style=if(large)MaterialTheme.typography.labelMedium else MaterialTheme.typography.labelLarge)
                    Text(title,style=if(large)MaterialTheme.typography.titleLargeEmphasized else MaterialTheme.typography.headlineSmallEmphasized)
                    if(active && p.optString("scope")!="home") Text("Только одно устройство",style=MaterialTheme.typography.bodyMedium)
                }
                if (p==null) FilledIconButton(onClick=openProfile,modifier=Modifier.size(64.dp),enabled=!store.stale) {
                    Icon(Icons.Rounded.Add,"Подключить через профиль")
                } else FilledIconToggleButton(
                    checked=active||wanted,
                    onCheckedChange={
                        haptic.performHapticFeedback(if(it) HapticFeedbackType.ToggleOn else HapticFeedbackType.ToggleOff)
                        store.power()
                    },enabled=store.writable,
                    modifier=(if(large)Modifier.size(66.dp) else Modifier.size(IconButtonDefaults.largeContainerSize())).semantics { stateDescription=title },
                    shapes=IconButtonDefaults.toggleableShapes(
                        shape=IconButtonDefaults.largeSquareShape,pressedShape=IconButtonDefaults.largePressedShape,
                        checkedShape=IconButtonDefaults.largeRoundShape),
                    colors=IconButtonDefaults.filledIconToggleButtonColors(
                        containerColor=colors.surfaceContainerHighest,contentColor=colors.onSurface,
                        checkedContainerColor=colors.primary,checkedContentColor=colors.onPrimary)) {
                    if (store.busy) LoadingIndicator(Modifier.size(IconButtonDefaults.largeIconSize))
                    else Icon(Icons.Rounded.PowerSettingsNew,if(active||wanted)"Выключить VPN" else "Включить VPN",
                        Modifier.size(IconButtonDefaults.largeIconSize))
                }
            }
            if (!store.stale) {
                val cpu=s.cpu()?.let{"$it%"} ?: "—"
                val ram=s.ram()?.let{"$it%"} ?: "—"
                BoxWithConstraints(Modifier.fillMaxWidth()) {
                    if(maxWidth / LocalDensity.current.fontScale < 280.dp) {
                        Column(verticalArrangement=Arrangement.spacedBy(2.dp)) {
                            for ((label,v) in listOf("Процессор" to cpu,"Память" to ram,"Время работы" to elapsed(s.uptime))) {
                                Row(Modifier.fillMaxWidth().semantics(mergeDescendants=true){},horizontalArrangement=Arrangement.spacedBy(6.dp)) {
                                    Text(label,Modifier.weight(1f),style=MaterialTheme.typography.bodyMedium)
                                    Text(v,style=MaterialTheme.typography.labelLarge)
                                }
                            }
                        }
                    } else Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                        Health("Процессор",cpu,Modifier.weight(1f))
                        Health("Память",ram,Modifier.weight(.85f))
                        Health("Время работы",elapsed(s.uptime),Modifier.weight(1.35f))
                    }
                }
            }
        }
    }
    p?.optString("notice")?.takeIf{it.isNotBlank()}?.let {Hint(it,true)}
}

@Composable
internal fun Overview(store: RouterStore, list:LazyListState, period:Int, setPeriod:(Int)->Unit,
                      openProfile:()->Unit, openDevice:(String)->Unit) {
    val plan=store.plan ?: return
    val s=store.sample ?:return
    var adding by remember { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    var searching by rememberSaveable { mutableStateOf(false) }
    val macs=remember(plan,s.leases,query) {
        (s.leases.keys+plan.known).filter { mac ->
            val lease=s.leases[mac]
            listOf(mac,plan.alias(mac),lease?.name,lease?.ip).any { it?.contains(query.trim(),true)==true }
        }.sortedWith(compareBy({ it !in s.leases },{ plan.label(it,s.leases[it]).lowercase() },{it}))
    }
    Pane(list) {
        item("power") { PowerCard(store,openProfile) }
        item("graph") {
            Spacer(Modifier.height(12.dp))
            TrafficGraph(store.graphFor(ALL,period),s.speed.takeUnless{store.stale},s.history,period,setPeriod,s.wan==null,store.chartError)
        }
        item("devices") {
            Section("Устройства · ${macs.size}") {
                IconToggleButton(checked=searching,onCheckedChange={searching=it;query=""}) {
                    Icon(if(searching) Icons.Rounded.Close else Icons.Rounded.Search,
                        if(searching)"Закрыть поиск" else "Найти устройство")
                }
                IconButton(onClick={adding=true},enabled=store.writable) { Icon(Icons.Rounded.Add,"Добавить по MAC-адресу") }
            }
            AnimatedVisibility(searching) { SearchField(query,"Имя, IP или MAC"){query=it} }
            if (s.raw.optBoolean("missingDHCP")) Hint("Роутер не передал данные DHCP. Видны сохранённые настройки.",true)
            if (macs.isEmpty()) Hint(if(query.isNotBlank())"Совпадений нет" else "Подключите устройство к домашней сети.")
        }
        itemsIndexed(macs,key={_,key->key}) {i,mac->
            val lease=s.leases[mac]
            val name=plan.label(mac,lease)
            val preference=remember(plan,mac) { plan.scope(mac) }
            val icon=remember(name,lease?.name) { deviceIcon(name,lease?.name.orEmpty()) }
            val speed=lease?.speed.takeUnless { store.stale }
            val summary=listOfNotNull(if(lease==null) "Вне сети" else null,
                preference.mode.takeIf{ it!="Правила дома" || lease!=null },
                lease?.sample?.let { bytes(it.rx + it.tx) }).joinToString(" · ")
            val narrow=LocalDensity.current.fontScale>1.3f
            val sub=if (speed!=null && narrow) "$summary\n↓ ${rate(speed.down)}  ↑ ${rate(speed.up)}" else summary
            SegmentedListItem(onClick={openDevice(mac)},shapes=ListItemDefaults.segmentedShapes(i,macs.size),
                colors=ListItemDefaults.segmentedColors(containerColor=MaterialTheme.colorScheme.surfaceContainerLow),
                leadingContent={ Icon(painterResource(icon),null,Modifier.size(26.dp),MaterialTheme.colorScheme.primary) },
                supportingContent={Text(sub,style=MaterialTheme.typography.bodyMedium)},
                trailingContent={
                    if(speed==null || narrow) Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight,null)
                    else Column(horizontalAlignment=Alignment.End,modifier=Modifier.clearAndSetSemantics {
                        contentDescription="Загрузка ${rate(speed.down)}. Отдача ${rate(speed.up)}"
                    }) {
                        Text("↓ "+rate(speed.down),style=MaterialTheme.typography.labelLarge,color=MaterialTheme.colorScheme.primary)
                        Text("↑ "+rate(speed.up),style=MaterialTheme.typography.labelMedium,color=MaterialTheme.colorScheme.tertiary)
                    }
                }) {Text(name,maxLines=2,overflow=TextOverflow.Ellipsis,style=MaterialTheme.typography.titleMediumEmphasized)}
            if(i!=macs.lastIndex) GroupDivider()
        }
        if (s.partial) item { Hint("Часть устройств без счётчиков. В статистике устройств учитывается IPv4.") }
    }
    if (adding) {
        var input by remember { mutableStateOf("") }
        val mac=canonicalMac(input)
        FormSheet("Добавить устройство",Icons.Rounded.Devices,{adding=false},mac!=null,
            {if(mac!=null){adding=false;openDevice(mac)}},"Продолжить") {
            OutlinedTextField(input,{input=it.take(20)},Modifier.fillMaxWidth(),label={Text("MAC-адрес")},singleLine=true,
                placeholder={Text("02:11:22:33:44:55")},keyboardOptions=KeyboardOptions(capitalization=KeyboardCapitalization.Characters),
                supportingText={Text("Сохраните имя или персональное правило, чтобы устройство осталось в списке.")},
                isError=input.length>=12 && mac==null)
        }
    }
}
