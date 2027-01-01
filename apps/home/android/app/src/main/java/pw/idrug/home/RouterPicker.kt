@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)
package pw.idrug.home

import androidx.appcompat.app.AppCompatActivity
import androidx.compose.foundation.Image
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.platform.ViewCompositionStrategy
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat

/** Local illustrations only. Art is decorative, never evidence of a compatible board. */
object RouterArtwork {
    @JvmStatic fun resource(board: String?): Int = when(RouterCatalog.find(board)?.art) {
        "keenetic_sprinter" -> R.drawable.keenetic_sprinter
        "keenetic_hopper" -> R.drawable.keenetic_hopper
        "keenetic_challenger" -> R.drawable.keenetic_challenger
        "wr3000s" -> R.drawable.wr3000s
        "cudy_h" -> R.drawable.cudy_h
        "cudy_p" -> R.drawable.cudy_p
        "asus_ax52" -> R.drawable.asus_ax52
        "asus_ax59u" -> R.drawable.asus_ax59u
        "asus_tuf4200" -> R.drawable.asus_tuf4200
        "asus_tuf6000" -> R.drawable.asus_tuf6000
        "mercusys_80" -> R.drawable.mercusys_80
        "mercusys_90" -> R.drawable.mercusys_90
        "xiaomi_3000t" -> R.drawable.xiaomi_3000t
        "redmi_6000" -> R.drawable.redmi_6000
        "gl_beryl" -> R.drawable.gl_beryl
        "gl_flint" -> R.drawable.gl_flint
        "netis_nx31" -> R.drawable.netis_nx31
        "tplink_eu" -> R.drawable.tplink_eu
        "tplink_ru" -> R.drawable.tplink_ru
        else -> R.drawable.hp_router
    }
}

/** MainActivity retains the existing SSH/password flow; this view only chooses intent. */
class RouterPickerState(wifi: Boolean, gateway: String, hasSaved: Boolean, error: String) {
    var online by mutableStateOf(wifi)
        private set
    var address by mutableStateOf(gateway)
        private set
    val hasSavedRouter = hasSaved
    val initialError = error
    fun update(wifi: Boolean, gateway: String) { online=wifi; address=gateway }
}

interface RouterPickerActions {
    fun choose(board:String, manual:Boolean)
    fun profile()
    fun wifi()
    fun reference(url:String)
    fun back()
}

object RouterPickerHost {
    @JvmStatic fun create(activity:AppCompatActivity, state:RouterPickerState, actions:RouterPickerActions):ComposeView {
        val settings=DisplaySettings(activity)
        return ComposeView(activity).apply {
            setViewCompositionStrategy(ViewCompositionStrategy.DisposeOnDetachedFromWindow)
            setContent {
                val dark=when(settings.theme){1->false;2->true;else->isSystemInDarkTheme()}
                SideEffect {
                    val bars=WindowCompat.getInsetsController(activity.window,activity.window.decorView)
                    bars.isAppearanceLightStatusBars=!dark
                    bars.isAppearanceLightNavigationBars=!dark
                }
                IDrugExpressiveTheme(dark,settings.dynamic) {
                    RouterPickerScreen(state,BuildConfig.IMAGE_BENCH,actions)
                }
            }
        }
    }
}

@Composable
internal fun RouterPickerScreen(state:RouterPickerState, bench:Boolean, actions:RouterPickerActions) {
    var query by rememberSaveable { mutableStateOf("") }
    var brand by rememberSaveable { mutableStateOf("") }
    var details by rememberSaveable { mutableStateOf<String?>(null) }
    val brands=remember{RouterCatalog.ALL.map{it.brand}.distinct()}
    val result=remember(query,brand){RouterCatalog.search(query,brand)}
    val groups=remember(result){result.groupBy{it.brand}}
    Scaffold(
        topBar={
            TopAppBar(
                title={Text("Мои роутеры")},
                navigationIcon={
                    if(state.hasSavedRouter) IconButton(onClick=actions::back) {
                        Icon(Icons.AutoMirrored.Rounded.ArrowBack,"Назад к панели")
                    }
                },
                actions={
                    IconButton(onClick=actions::profile){Icon(Icons.Rounded.AccountCircle,"Профиль iDrug")}
                }
            )
        },
        contentWindowInsets=WindowInsets.safeDrawing
    ) { padding ->
        Box(Modifier.fillMaxSize().padding(padding),contentAlignment=Alignment.TopCenter) {
            LazyColumn(
                Modifier.widthIn(max=760.dp).fillMaxSize().testTag("router-list"),
                contentPadding=PaddingValues(start=16.dp,end=16.dp,top=8.dp,bottom=28.dp),
                verticalArrangement=Arrangement.spacedBy(10.dp)
            ) {
                item {
                    Text("Подключить роутер",style=MaterialTheme.typography.headlineMedium)
                    Text("Выбери модель или проверь домашний шлюз.",Modifier.padding(top=6.dp),
                        style=MaterialTheme.typography.bodyMedium,color=MaterialTheme.colorScheme.onSurfaceVariant)
                }
                item {
                    Surface(color=MaterialTheme.colorScheme.primaryContainer,shape=MaterialTheme.shapes.extraLarge) {
                        Column(Modifier.fillMaxWidth().padding(16.dp),verticalArrangement=Arrangement.spacedBy(9.dp)) {
                            Icon(Icons.Rounded.Wifi,null,Modifier.size(28.dp))
                            Text(if(state.online && state.address.isNotEmpty()) "Домашняя сеть найдена" else "Подключись к Wi-Fi роутера",
                                style=MaterialTheme.typography.titleLarge)
                            Text(if(state.online && state.address.isNotEmpty()) "Шлюз · ${state.address}\nМодель и версию определим только после подтверждения ключа SSH."
                                 else "Для проверки нужен локальный Wi-Fi без VPN. Если адрес неизвестен, введи его вручную.",
                                style=MaterialTheme.typography.bodyMedium)
                            Button(onClick={
                                if(state.online && state.address.isNotEmpty()) actions.choose("",false) else actions.wifi()
                            },modifier=Modifier.fillMaxWidth().heightIn(min=48.dp)) {
                                Text(if(state.online && state.address.isNotEmpty()) "Проверить роутер" else "Настройки Wi-Fi")
                            }
                            OutlinedButton(onClick={actions.choose("",true)},modifier=Modifier.fillMaxWidth().heightIn(min=48.dp)) {
                                Text("Ввести адрес вручную")
                            }
                        }
                    }
                }
                if(state.initialError.isNotEmpty()) item {
                    Text(state.initialError,color=MaterialTheme.colorScheme.error,
                        modifier=Modifier.semantics{liveRegion=LiveRegionMode.Polite})
                }
                item {
                    Surface(color=MaterialTheme.colorScheme.surfaceContainer,shape=MaterialTheme.shapes.large) {
                        Row(Modifier.fillMaxWidth().padding(14.dp),horizontalArrangement=Arrangement.spacedBy(12.dp)) {
                            Icon(Icons.Rounded.Science,null,tint=MaterialTheme.colorScheme.primary)
                            Column(Modifier.weight(1f)) {
                                Text(if(bench) "Лабораторный режим включён" else "Лабораторные образы",style=MaterialTheme.typography.titleMediumEmphasized)
                                Text("19 профилей · 18 моделей · физическая проверка не пройдена. "+
                                     if(bench) "Привязка только на проверенном стенде." else "Обычная сборка не активирует эти образы.",
                                     style=MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }
                item {
                    SearchField(query,"Модель, марка, ревизия"){query=it}
                    LazyRow(horizontalArrangement=Arrangement.spacedBy(8.dp),modifier=Modifier.fillMaxWidth()) {
                        item { FilterChip(selected=brand.isEmpty(),onClick={brand=""},label={Text("Все")}) }
                        items(brands,key={it}) { name ->
                            FilterChip(selected=brand==name,onClick={brand=if(brand==name)"" else name},label={Text(name)})
                        }
                    }
                }
                if(result.isEmpty()) item {
                    Column(Modifier.fillMaxWidth().padding(vertical=24.dp),horizontalAlignment=Alignment.CenterHorizontally,
                        verticalArrangement=Arrangement.spacedBy(8.dp)) {
                        Icon(Icons.Rounded.SearchOff,null,Modifier.size(40.dp),tint=MaterialTheme.colorScheme.onSurfaceVariant)
                        Text("Модель не найдена",style=MaterialTheme.typography.titleLarge)
                        Text("Другие ревизии не считаются совместимыми. Проверь наклейку или используй диагностику.",
                            style=MaterialTheme.typography.bodyMedium)
                        TextButton(onClick={query="";brand=""}){Text("Сбросить фильтры")}
                    }
                }
                groups.forEach { (name, profiles) ->
                    item(key="section-$name") {
                        Text(name,Modifier.padding(start=4.dp,top=10.dp).semantics{heading()},
                            style=MaterialTheme.typography.titleLarge,color=MaterialTheme.colorScheme.primary)
                    }
                    items(profiles,key={it.board}) { profile ->
                        RouterOption(profile) { details=profile.board }
                    }
                }
                item {
                    Text("Изображения для ориентира: фотографии и иллюстрации не определяют аппаратную ревизию. Приложение не прошивает роутеры.",
                         Modifier.padding(4.dp),style=MaterialTheme.typography.bodySmall,color=MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
    details?.let{board ->
        RouterCatalog.find(board)?.let { profile ->
            RouterDetails(profile,bench,state,actions,{details=null})
        }
    }
}

@Composable
private fun RouterOption(profile:RouterCatalog.Profile,click:()->Unit) {
    Card(onClick=click,modifier=Modifier.fillMaxWidth().testTag("router-${profile.board}"),
        shape=MaterialTheme.shapes.large,
        colors=CardDefaults.cardColors(containerColor=MaterialTheme.colorScheme.surfaceContainerLow)) {
        Row(Modifier.fillMaxWidth().padding(12.dp),verticalAlignment=Alignment.CenterVertically,
            horizontalArrangement=Arrangement.spacedBy(14.dp)) {
            Surface(Modifier.width(102.dp).height(90.dp),shape=MaterialTheme.shapes.medium,color=MaterialTheme.colorScheme.surfaceContainerHighest) {
                Image(painterResource(RouterArtwork.resource(profile.board)),contentDescription=null,
                    modifier=Modifier.fillMaxSize().padding(5.dp),contentScale=ContentScale.Fit)
            }
            Column(Modifier.weight(1f),verticalArrangement=Arrangement.spacedBy(4.dp)) {
                Text(profile.title,style=MaterialTheme.typography.titleMediumEmphasized)
                Text(profile.variant,style=MaterialTheme.typography.bodySmall,color=MaterialTheme.colorScheme.onSurfaceVariant)
                Text(if(profile.legacyPackage && !profile.lab) "Прежняя установка пакета" else if(profile.legacyPackage) "Пакет / лабораторный образ" else "Лабораторная поддержка",
                    style=MaterialTheme.typography.labelMedium,color=MaterialTheme.colorScheme.primary)
            }
            Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight,null)
        }
    }
}

@Composable
private fun RouterDetails(p:RouterCatalog.Profile,bench:Boolean,state:RouterPickerState,a:RouterPickerActions,close:()->Unit) {
    ModalBottomSheet(onDismissRequest=close) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(start=20.dp,end=20.dp,bottom=30.dp),
            verticalArrangement=Arrangement.spacedBy(12.dp)) {
            Text(p.brand+" "+p.title,Modifier.semantics{heading()},style=MaterialTheme.typography.headlineSmall)
            Text(p.variant,style=MaterialTheme.typography.titleMedium,color=MaterialTheme.colorScheme.onSurfaceVariant)
            Surface(Modifier.fillMaxWidth().height(166.dp),shape=MaterialTheme.shapes.extraLarge,color=MaterialTheme.colorScheme.surfaceContainerHigh) {
                Image(painterResource(RouterArtwork.resource(p.board)),null,Modifier.padding(10.dp).fillMaxSize(),contentScale=ContentScale.Fit)
            }
            Text("Идентификатор платы: ${p.board}",style=MaterialTheme.typography.bodyMedium)
            if(p.lab) {
                Text("OpenWrt ${RouterCatalog.SYSTEM} · ${p.ramMiB} МиБ RAM / ${p.flashMiB} МиБ flash (номинально)",
                    style=MaterialTheme.typography.bodyMedium)
                Text(if(bench) "Лабораторная привязка. Физические тесты не пройдены." else "В обычной сборке новая прошивка доступна только для диагностики.",
                    style=MaterialTheme.typography.bodyMedium,color=MaterialTheme.colorScheme.primary)
            }
            if(p.legacyPackage) Text("Прежняя установка iDrug Home на Cudy поддерживается отдельно.",style=MaterialTheme.typography.bodyMedium)
            Text(p.warning,style=MaterialTheme.typography.bodyMedium)
            Text("Не загружай sysupgrade из заводского интерфейса. Сначала сверка модели, исходной системы и восстановления на стенде.",
                style=MaterialTheme.typography.bodySmall,color=MaterialTheme.colorScheme.onSurfaceVariant)
            Button(onClick={close();a.choose(p.board,false)},modifier=Modifier.fillMaxWidth().heightIn(min=50.dp)) {
                Text("Проверить эту модель")
            }
            OutlinedButton(onClick={close();a.choose(p.board,true)},modifier=Modifier.fillMaxWidth().heightIn(min=48.dp)){
                Text("Ввести адрес вручную")
            }
            TextButton(onClick={a.reference(p.reference)},modifier=Modifier.fillMaxWidth()){
                Text("Сведения о модели")
            }
        }
    }
}
