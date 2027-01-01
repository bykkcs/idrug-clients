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
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.appcompat.app.AppCompatActivity
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.ui.unit.sp
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.core.view.WindowCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.*

class PanelActivity:AppCompatActivity() {
    private var router:RouterStore?=null
    private var account:ProfileController?=null
    override fun onCreate(savedInstanceState:Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        if (!HomeLock.allowCreate(this)) return
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.isNavigationBarContrastEnforced=false
        val id=intent.getStringExtra("router")
        if(id.isNullOrBlank() || intent.getBooleanExtra("demo",false) || !OwnerStore(this).canOpen(id,BuildConfig.IMAGE_BENCH)) { finish();return }
        val link=try { LocalTransport(this,id) } catch (_:Exception){finish();return}
        val setup=takeSetup(intent,savedInstanceState)
        val feedback=SnackbarHostState()
        val message:(String)->Unit={text->
            lifecycleScope.launch {
                feedback.currentSnackbarData?.dismiss()
                feedback.showSnackbar(text)
            }
        }
        val store=RouterStore(link.address,id,link,lifecycleScope,message)
        val profile=ProfileController(this,message)
        val display=DisplaySettings(this)
        router=store
        account=profile
        setContent {
            val dark=when(display.theme){1->false;2->true;else->isSystemInDarkTheme()}
            SideEffect {
                val bars=WindowCompat.getInsetsController(window,window.decorView)
                bars.isAppearanceLightStatusBars=!dark
                bars.isAppearanceLightNavigationBars=!dark
            }
            IDrugExpressiveTheme(dark,display.dynamic) {
                HousePanel(this,store,profile,display,feedback,setup,
                    {setResult(Activity.RESULT_OK);finish()},
                    {if(!moveTaskToBack(true))finishAffinity()},
                    {setResult(Activity.RESULT_OK,Intent().putExtra("checkUpgrade",id));finish()})
            }
        }
    }
    override fun onDestroy() {
        account?.close()
        router?.close()
        super.onDestroy()
    }
    companion object {
        @JvmStatic fun takeSetup(intent:Intent,saved:Bundle?):Boolean {
            val first=saved==null && intent.getBooleanExtra("setup",false) &&
                !intent.getBooleanExtra("demo",false) && !intent.getStringExtra("router").isNullOrBlank()
            intent.removeExtra("setup")
            return first
        }
    }
}

internal enum class Page(val title:String, val icon:ImageVector?=null) {
    HOME("Обзор",Icons.Rounded.Home), SMART("Smart",Icons.Rounded.Route),
    NETWORK("Сеть",Icons.Rounded.Wifi), PROFILE("Профиль",Icons.Rounded.AccountCircle),
    DEVICE("Устройство"), LOW("2,4 ГГц"), HIGH("5 ГГц"), INFO("О роутере"), BACKUP("Резервные копии"),
    EVENTS("Журнал событий"), PREFERENCES("Настройки"), PICKER(""), UPGRADE(""), EXIT("");
    val root get()=when(this){
        DEVICE->HOME
        LOW,HIGH,INFO,BACKUP,EVENTS->NETWORK
        PREFERENCES->PROFILE
        else->this
    }
    val parent get()=when{
        root!=this->root
        this==HOME->EXIT
        else->HOME
    }
    val radio get()=this==LOW || this==HIGH
}

@Composable
private fun PanelError(text:String,retry:()->Unit,picker:(()->Unit)?=null) {
    Surface(Modifier.fillMaxWidth(),color=MaterialTheme.colorScheme.errorContainer) {
        Column(Modifier.padding(horizontal=16.dp,vertical=10.dp)) {
            Text(text,Modifier.semantics{liveRegion=LiveRegionMode.Polite},style=MaterialTheme.typography.bodyMedium)
            FlowRow(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                if(picker!=null) OutlinedButton(onClick=picker){Text("Сменить роутер")}
                Button(onClick=retry){Text("Обновить")}
            }
        }
    }
}

@Composable
internal fun HousePanel(
    host:AppCompatActivity,store:RouterStore,account:ProfileController,display:DisplaySettings,
    feedback:SnackbarHostState,setup:Boolean,picker:()->Unit,exit:()->Unit,checkUpgrade:()->Unit
) {
    var page by rememberSaveable { mutableStateOf(Page.HOME) }
    var device by rememberSaveable { mutableStateOf("") }
    var period by rememberSaveable { mutableIntStateOf(300) }
    var setupPending by rememberSaveable {mutableStateOf(setup)}
    var leaving by remember { mutableStateOf<Page?>(null) }
    var confirmWifi by remember { mutableStateOf(false) }
    val imageRouter=remember(store.fingerprint){OwnerStore(host).isImage(store.fingerprint)}
    val wifi=remember(store,imageRouter){WifiEditor(store,imageRouter)}
    val p=store.plan
    val s=store.sample
    val catalog=store.catalog
    val compatible=remember(catalog,p){p!=null && catalog?.compatible(p.config)==true}
    val target=if(page==Page.DEVICE)device else ALL
    val haptic=LocalHapticFeedback.current
    var pending by remember { mutableStateOf<Draft?>(null) }
    val draft=pending ?: remember(p,catalog,target,s?.geo) {
        if(p!=null && catalog!=null && s!=null && compatible) Draft(p,catalog,s.geo,target) else null
    }
    val routing=pending!=null
    val dirty=routing || wifi.dirty
    val locked=store.busy || wifi.applying || wifi.waiting
    val history=s?.history
    val selection=if(history==false)300 else period
    val graph=when(page) { Page.HOME -> ALL; Page.DEVICE ->device;else->"" }
    val owner=LocalLifecycleOwner.current
    val currentDirty by rememberUpdatedState(routing)
    val hold by rememberUpdatedState(wifi.applying || wifi.waiting)
    val sceneState=rememberSaveableStateHolder()
    fun reset() {
        store.editing=false
        pending=null
        wifi.reset()
        if(store.conflict)store.retry()
    }
    fun go(dest:Page) {
        leaving=null
        when(dest) {
            Page.PICKER->picker()
            Page.EXIT->exit()
            Page.UPGRADE->checkUpgrade()
            else->{
                if(dest!=page) haptic.performHapticFeedback(HapticFeedbackType.SegmentTick)
                if(page==Page.DEVICE && dest!=page) sceneState.removeState("device-"+device)
                page=dest
            }
        }
    }
    fun navigate(dest:Page) {
        if(locked || page==dest) return
        if(dirty && !(wifi.dirty && dest.root==Page.NETWORK && (dest.radio || dest==Page.NETWORK))) leaving=dest
        else go(dest)
    }
    val back={navigate(page.parent)}
    BackHandler(onBack=back)
    val pollSeconds=if(graph.isEmpty()) maxOf(15,display.interval) else display.interval
    LaunchedEffect(store,graph,selection,pollSeconds,owner) {
        store.selectGraph(graph,selection)
        owner.lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            var first=true
            while(isActive) {
                if(!hold) store.refresh(currentDirty,pollSeconds*2500L+5000,first)
                first=false
                delay(pollSeconds*1000L)
            }
        }
    }
    LaunchedEffect(store.ready) {
        if(store.ready) {
            host.getSharedPreferences("navigation",Context.MODE_PRIVATE).edit {putString("target",store.fingerprint)}
            if(s?.pilot!=null) setupPending=false
        }
    }
    LaunchedEffect(page,store.ready) {
        if(store.ready && (page==Page.NETWORK || page.radio && wifi.profile==null)) wifi.read()
    }
    val active=page.root
    NavigationSuiteScaffold(modifier=Modifier.fillMaxSize(),navigationSuiteItems={
        Page.entries.filter{it.icon!=null}.forEach { tab->
            item(selected=active==tab,onClick={navigate(tab)},enabled=!locked,
                icon={Icon(tab.icon!!,null)},label={Text(tab.title,Modifier.padding(horizontal=4.dp),maxLines=1,autoSize=TextAutoSize.StepBased(8.sp,12.sp,.25.sp))})
        }
    }) {
        val behavior=key(page){ TopAppBarDefaults.exitUntilCollapsedScrollBehavior() }
        val settings=page==Page.PROFILE
        val title=if(page==Page.DEVICE && p!=null) p.label(device,s?.leases?.get(device)) else page.title
        Scaffold(Modifier.fillMaxSize().imePadding().then(if(settings)Modifier else Modifier.nestedScroll(behavior.nestedScrollConnection)),
            containerColor=MaterialTheme.colorScheme.surface,
            snackbarHost={SnackbarHost(feedback)},
            topBar={
                if(!settings) {
                    MediumFlexibleTopAppBar(title={ Text(title,maxLines=1,overflow=TextOverflow.Ellipsis) },
                        navigationIcon= { if(page.root!=page) IconButton(onClick=back,enabled=!locked) {
                            Icon(Icons.AutoMirrored.Rounded.ArrowBack,"Назад")
                        } },
                        scrollBehavior=behavior, colors=TopAppBarDefaults.topAppBarColors(
                            containerColor=MaterialTheme.colorScheme.surface,scrolledContainerColor=MaterialTheme.colorScheme.surfaceContainer))
                }
            },
            bottomBar={
                if(dirty && !wifi.waiting) ApplyBar(store.writable && !locked && (!wifi.dirty || wifi.editable),locked,
                    discard=::reset,save={
                        if(wifi.dirty) confirmWifi=true else pending?.let { edit ->
                            val next=runCatching{edit.config()}.getOrElse {store.message("Проверьте настройки.");return@let}
                            val description=when {
                                edit.home -> "Smart для дома"
                                edit.forget -> "Сброс настроек устройства"
                                else -> "Настройки устройства"
                            }
                            store.save(edit.plan,next,description) {
                                pending=null;store.editing=false
                                if(edit.forget)go(Page.HOME)
                            }
                        }
                    })
            }
        ) { insets->
            Column(Modifier.fillMaxSize().padding(insets).consumeWindowInsets(insets)) {
                if(!settings && (store.busy || wifi.applying)) LinearProgressIndicator(Modifier.fillMaxWidth())
                if(!settings && (store.stale || store.conflict)) {
                    if (store.conflict) PanelError("Правила изменились на другом устройстве. Обновление очистит черновик.",{
                        if(dirty) leaving=page else store.retry()
                    }) else PanelError(store.issue ?: "Нет связи с роутером.",{store.retry(routing)},{navigate(Page.PICKER)})
                }
                if(active==Page.NETWORK && wifi.problem!=null && wifi.profile!=null) Hint(wifi.problem!!,true)
                val scene=if(page==Page.DEVICE)"device-"+device else page.name
                val enter=remember(scene){Animatable(if(display.motion)0f else 1f)}
                LaunchedEffect(enter,display.motion) {
                    if(display.motion)enter.animateTo(1f,tween(185)) else enter.snapTo(1f)
                }
                Box(Modifier.fillMaxSize().graphicsLayer {
                    alpha=.6f+enter.value*.4f
                    translationY=(1f-enter.value)*8.dp.toPx()
                }) {
                    sceneState.SaveableStateProvider(scene) {
                        val list=rememberLazyListState()
                        when {
                            page==Page.PROFILE-> {
                                val access=remember(store.stale,store.conflict,p,s?.model,s?.version,s?.pilot!=null,s?.system?.optBoolean("vpnHome")){
                                    store.access(host)
                                }
                                ProfileRoute(account,access,onSettings={navigate(Page.PREFERENCES)})
                            }
                            page==Page.PREFERENCES-> Preferences(account,display,host)
                            !store.ready || p==null || s==null -> {
                                if(!store.stale) Box(Modifier.fillMaxSize(),contentAlignment=Alignment.Center) {LoadingIndicator()}
                            }
                            page==Page.HOME -> Overview(store,list,selection,{period=it},{navigate(Page.PROFILE)}) {
                                if(!locked){device=it;navigate(Page.DEVICE)}
                            }
                            page==Page.DEVICE || page==Page.SMART -> {
                                if(draft==null) BackupRoute(store,true)
                                else SmartRoute(store,draft,{next->
                                    if(!locked && next.plan===store.plan && !store.conflict) {
                                        pending=next.takeIf{it.pending>0}
                                        store.editing=pending!=null
                                    }
                                },list,selection,{period=it})
                            }
                            page==Page.NETWORK -> NetworkRoute(store,wifi,list,::navigate)
                            page.radio -> RadioRoute(wifi,if(page==Page.LOW)Band.LOW else Band.HIGH)
                            page==Page.INFO -> Maintenance(store,imageRouter){navigate(Page.UPGRADE)}
                            page==Page.EVENTS -> Journal(s)
                            page==Page.BACKUP -> BackupRoute(store,!compatible)
                        }
                    }
                }
            }
        }
    }
    leaving?.let { next ->
        Confirm("Выйти без сохранения?","Изменения не будут отправлены на роутер.","Выйти",
            {leaving=null},true,"Остаться") {reset();go(next)}
    }
    if(setupPending && store.ready && s?.pilot==null && page==Page.HOME) {
        Confirm("Подключить iDrug?", "Войдите в профиль, чтобы привязать роутер к подписке и включить VPN.",
            "К профилю",{setupPending=false}){navigate(Page.PROFILE)}
    }
    if(confirmWifi) WifiConfirmation(wifi){confirmWifi=false}
    if(wifi.waiting) Reconnect(wifi)
}
