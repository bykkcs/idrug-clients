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
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.graphics.asAndroidBitmap
import android.graphics.Bitmap
import androidx.compose.ui.platform.LocalContext
import org.junit.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File
import org.json.JSONObject
import org.json.JSONArray
import androidx.appcompat.app.AppCompatActivity
import androidx.compose.ui.unit.Density
import androidx.compose.ui.platform.testTag
import kotlinx.coroutines.*
import org.robolectric.Robolectric

@RunWith(RobolectricTestRunner::class)
@Config(qualifiers="ru-rRU-w392dp-h824dp-port-notnight-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class HouseUiTest {
    @get:Rule val compose=createComposeRule()
    private val job=SupervisorJob()
    private val scope=CoroutineScope(job+Dispatchers.Main.immediate)
    private lateinit var lab:LabRouter
    private lateinit var store:RouterStore
    private lateinit var account:ProfileController
    private var switches=0
    private var exits=0
    private val activity=lazy {
        Robolectric.buildActivity(AppCompatActivity::class.java).also {
            it.get().setTheme(R.style.HomeTheme)
            it.create()
        }
    }
    private fun start(dark:Boolean=false,scale:Float=1f,api:AccountApi?=null) {
        lab=LabRouter()
        store=lab.store(scope)
        val host=activity.value.get()
        AccountSession.clear(host)
        if(api!=null) Assert.assertTrue(AccountSession.store(host,"example.payload.signature",false,AccountSession.generation()))
        account=ProfileController(host,{},api ?: AccountApi())
        val display=DisplaySettings(host).also{it.animate(false)}
        val feedback=SnackbarHostState()
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density,scale)) {
                IDrugExpressiveTheme(dark,false) {
                    HousePanel(host,store,account,display,feedback,false,{switches++},{exits++},{error("unexpected upgrade")})
                }
            }
        }
        compose.waitForIdle()
    }
    @After fun done(){
        if(this::account.isInitialized)account.close()
        job.cancel()
        if(activity.isInitialized()) {
            AccountSession.clear(activity.value.get())
            activity.value.destroy()
        }
    }
    private fun text(label:String)=compose.onNodeWithText(label)
    private fun tab(label:String){text(label).performClick();compose.waitForIdle()}
    private fun shot(name:String) {compose.waitForIdle();compose.onRoot().shot(name)}
    private fun scrollTo(label:String) {
        compose.onNode(hasScrollToIndexAction()).performScrollToNode(hasText(label))
    }
    private fun up(){compose.onNodeWithContentDescription("Назад").performClick();compose.waitForIdle()}
    private fun root(){compose.onNodeWithContentDescription("Назад").assertDoesNotExist()}

    @Test fun overviewSmartWifiAndProfileShareOneBar() {
        start()
        root()
        shot("overview")
        compose.onNodeWithTag("speed-graph").performTouchInput {click(center)}
        compose.waitForIdle()
        text("Сейчас").assertIsDisplayed()
        shot("inspector")
        tab("Сейчас")
        tab("Smart")
        root()
        shot("smart")
        tab("YouTube")
        text("Применить").assertIsDisplayed()
        shot("changes")
        tab("Сеть")
        text("Выйти без сохранения?").assertIsDisplayed()
        tab("Остаться")
        text("Применить").assertIsDisplayed()
        tab("Сеть")
        tab("Выйти")
        root()
        compose.waitUntil(7500){compose.onAllNodesWithText("Разные имена для 2,4 и 5 ГГц").fetchSemanticsNodes().isNotEmpty()}
        shot("network")
        tab("5 ГГц")
        text("Канал").assertIsDisplayed()
        shot("radio")
        tab("Канал")
        text("44").assertIsDisplayed()
        tab("44")
        up()
        text("Применить").assertIsDisplayed()
        tab("Отменить")
        Assert.assertEquals(emptyList<String>(),lab.writes.toList())
        tab("Профиль")
        root()
        text("Продолжить в iDrug").assertIsDisplayed()
        shot("guest-shell")
        compose.onNodeWithContentDescription("Настройки").performClick()
        shot("preferences")
        up()
        text("Продолжить в iDrug").assertIsDisplayed()
        Assert.assertEquals(0,switches)
    }

    @Test fun deviceNavigationAndSingleSave() {
        start(dark=true)
        shot("overview-dark")
        scrollTo("Игровой ПК")
        shot("devices")
        tab("Игровой ПК")
        compose.waitUntil(8000){store.graph!=null}
        text("Режим VPN").assertIsDisplayed()
        shot("client")
        scrollTo("YouTube")
        shot("client-rules")
        text("Telegram").assertIsDisplayed()
        tab("Telegram")
        tab("Discord")
        Assert.assertEquals(0,lab.writes.size)
        tab("Применить")
        compose.waitUntil(7500){store.plan?.version==2L}
        Assert.assertEquals(listOf("plan"),lab.writes.toList())
        Assert.assertEquals(setOf("discord","youtube"),store.plan!!.scope(computer).selected)
        up()
        text("Игровой ПК").assertIsDisplayed()
        root()
        Assert.assertEquals(0,switches)
    }

    @Config(qualifiers="ru-rRU-w320dp-h640dp-port-notnight-xhdpi")
    private fun waitForApi(ready:()->Boolean) {
        repeat(300) {
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
            if(ready()) {
                compose.waitForIdle()
                return
            }
            Thread.sleep(10)
        }
        error("API state logged=${account.ui.loggedIn} loading=${account.ui.loading} busy=${account.busy} error=${account.ui.error}")
    }

    private fun awaitProfile() = waitForApi { account.ui.devices.snapshot!=null && !account.busy }

    @Test fun signedInShellAndProfileAreOneDestination() {
        val calls=java.util.concurrent.CopyOnWriteArrayList<String>()
        val state=JSONObject().put("model","Cudy WR3000S v1").put("release","24.10.5")
        val id=RouterBinding.from(RouterBinding.attach(android.content.Intent(),"fixture",state)).slotName()
        val api=AccountApi { _,path,_,_,_ ->
            calls.add(path)
            when(path) {
                "/api/v1/me" -> memberJson()
                "/api/v1/me/devices" -> slotsJson().also{it.getJSONArray("devices").getJSONObject(0).put("model",id)}
                else -> error("Unrequested call")
            }
        }
        start(api=api)
        tab("Профиль")
        awaitProfile()
        root()
        text("Подписка активна").assertIsDisplayed()
        shot("profile-shell")
        scrollTo("Перейти к оплате")
        text("Перейти к оплате").performScrollTo()
        shot("profile-plans")
        tab("Перейти к оплате")
        text("Продлить подписку?").assertIsDisplayed()
        tab("Отмена")
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(0)
        compose.onNodeWithContentDescription("Открыть устройства подписки").performClick()
        compose.waitForIdle()
        text("Google Pixel 9").assertIsDisplayed()
        text("Игровой ПК").assertDoesNotExist()
        text("Этот роутер").assertIsDisplayed()
        text("Заменить ключ").assertIsDisplayed()
        compose.onNode(isRoot() and hasAnyDescendant(hasText("Google Pixel 9"))).shot("profile-devices",window=true)
        Assert.assertEquals(listOf("/api/v1/me","/api/v1/me/devices"),calls.toList())
    }

    @Test fun stalePricesAndExpiredSessionCannotStartPayment() {
        var expired=false
        var price=249
        val api=AccountApi { _,path,_,_,_ ->
            if(expired) throw AccountApi.Expired()
            when(path) {
                "/api/v1/me" -> memberJson().also{it.getJSONObject("prices").put("30",price)}
                "/api/v1/me/devices" -> slotsJson()
                "/api/promos/validate" -> JSONObject("""{"ok":true,"promo":{"code":"TEST","bonus_days":1,"final_price_rub":150}}""")
                else -> error("Unrequested call")
            }
        }
        start(api=api)
        tab("Профиль")
        awaitProfile()
        var checked:ProfileController.Order?=null
        compose.runOnIdle {
            scope.launch {
                account.validatePromo(30,"TEST")
                checked=account.preparePayment(30,"TEST")
            }
        }
        waitForApi{checked!=null}
        Assert.assertEquals(150,checked?.amount)
        compose.runOnIdle {account.refresh()}
        awaitProfile()
        Assert.assertEquals(checked,account.preparePayment(30,"TEST"))
        compose.runOnIdle {price=299;account.refresh()}
        awaitProfile()
        Assert.assertNull(account.preparePayment(30,"TEST"))
        compose.runOnIdle {account.pay(checked!!);Assert.assertFalse(account.busy)}
        compose.runOnIdle {expired=true;account.refresh()}
        waitForApi{!account.ui.loggedIn}
        text("Продолжить в iDrug").assertIsDisplayed()
        Assert.assertNull(AccountSession.current())
    }

    @Test fun wifiUnificationAsksForSharedKeyThenShowsSummary() {
        start()
        tab("Сеть")
        compose.waitUntil(8000){compose.onAllNodesWithText("Объединить сети").fetchSemanticsNodes().isNotEmpty()}
        tab("Объединить сети")
        compose.onNode(isRoot() and hasAnyDescendant(hasText("Готово"))).shot("wifimerge",window=true)
        tab("Готово")
        tab("Применить")
        text("Новый пароль").assertIsDisplayed()
        compose.onNode(isRoot() and hasAnyDescendant(hasText("Новый пароль"))).shot("wifipassword",window=true)
        val inputs=compose.onAllNodes(hasSetTextAction())
        for(i in 0..1) inputs[i].performTextInput("example-only")
        tab("Готово")
        text("Применить Wi-Fi?").assertIsDisplayed()
        text("example-only").assertDoesNotExist()
        tab("Отмена")
        tab("Отменить")
        text("Объединить сети").assertIsDisplayed()
        Assert.assertTrue(lab.writes.isEmpty())
    }

    @Test fun largeFontOnNarrowWindow() {
        start(scale=1.5f)
        shot("compact")
        tab("Сеть")
        compose.waitUntil(8500){compose.onAllNodesWithText("Разные имена для 2,4 и 5 ГГц").fetchSemanticsNodes().isNotEmpty()}
        scrollTo("Резервные копии")
        tab("Резервные копии")
        scrollTo("Повторить действие")
        up()
        root()
    }
}
