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

@OptIn(androidx.compose.ui.ExperimentalComposeUiApi::class)
internal fun SemanticsNodeInteraction.shot(name: String, window: Boolean = false) {
    val directory = System.getenv("IDRUG_HOME_PREVIEW") ?: return
    File(directory).mkdirs()
    val picture = if (window) {
        val root = (fetchSemanticsNode().root as androidx.compose.ui.platform.ViewRootForTest).view.rootView
        Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888).also { root.draw(android.graphics.Canvas(it)) }
    } else captureToImage().asAndroidBitmap()
    require(picture.width > 240 && picture.height > 260)
    File(directory, "$name.png").outputStream().use { check(picture.compress(Bitmap.CompressFormat.PNG, 100, it)) }
}

internal fun memberJson() = JSONObject("""{"user":{"first_name":"Елена","last_name":"Иванова","email":"example@example.invalid","auth_provider":"google"},"subscription":{"ready":true,"subscription_url":"https://idrug.pw/sub/test-fixture","days_left":24,"expires_at":"2027-01-23","status":"active"},"prices":{"30":249,"90":649,"180":1190},"durations":{"30":"1 месяц","90":"3 месяца","180":"6 месяцев"}}""")
internal fun slotsJson() = JSONObject("""{"scope":"account","limit":5,"used":2,"available":3,"devices":[{"id":"dev_00000000000000000000000000000001","os":"OpenWrt","name":"Cudy WR3000S / Home a123456789ab","state":"active","can_delete":true},{"id":"dev_00000000000000000000000000000002","os":"Android","name":"Google Pixel 9","state":"active","can_delete":false}]}""")
internal fun profileData(): AccountUiState {
    val me = AccountApi.Profile(memberJson())
    val slots = AccountApi.Devices(slotsJson())
    return AccountUiState(loggedIn = true, snapshot = me.view(), paymentVisible = true, devices = AccountDevicesUiState(slots.view(null)))
}

@Composable
internal fun ProfileTestScene(data: AccountUiState, login: () -> Unit = {}, remove: (String) -> Unit = {}, pay: (Int, String) -> Unit = { _,_ -> }) {
    val behavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()
    val tools = remember { ProfileTools() }
    Surface(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().nestedScroll(behavior.nestedScrollConnection)) {
            ProfileBar(data, false, behavior, {}, {}, null, tools)
            AccountScreen(data, false, login, {}, {}, remove, pay, {}, { _, _ -> error("no promo") }, {}, 0.dp,tools) {
                RouterSubscriptionRow(BindingLine("Cudy WR3000S", "Привязан к этой подписке", "Заменить ключ", true), false) {}
            }
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(qualifiers="ru-rRU-w392dp-h824dp-port-notnight-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ProfileUiTest {
    @get:Rule val compose = createComposeRule()

    @Test fun guestCanStartOneSignInAndHasNoSubscriptions() {
        var count = 0
        compose.setContent {
            IDrugExpressiveTheme(darkTheme = true, dynamicColor = false) {
                ProfileTestScene(AccountUiState(), login = { count++ })
            }
        }
        compose.onNodeWithText("Войти в iDrug").assertIsDisplayed()
        compose.onNodeWithContentDescription("Назад").assertDoesNotExist()
        compose.onNodeWithContentDescription("Настройки").assertIsDisplayed()
        compose.onRoot().shot("profile-guest")
        compose.onNodeWithText("Продолжить в iDrug").performClick()
        compose.runOnIdle { Assert.assertEquals(1, count) }
    }

    @Test fun profileShowsIdentityAndOnlyConfirmsChosenDevice() {
        val data = profileData()
        val removed = mutableListOf<String>()
        compose.setContent {
            IDrugExpressiveTheme(darkTheme = false, dynamicColor = false) { ProfileTestScene(data, remove = { removed.add(it) }) }
        }
        compose.onNodeWithContentDescription("Выйти").assertIsDisplayed()
        compose.onNodeWithText("Подписка активна").assertIsDisplayed()
        compose.onRoot().shot("profile")
        compose.onNodeWithContentDescription("Открыть устройства подписки").performClick()
        compose.waitForIdle()
        compose.onNodeWithText("Google Pixel 9").assertIsDisplayed()
        compose.onNodeWithText("Отвязать").performClick()
        compose.runOnIdle { Assert.assertTrue(removed.isEmpty()) }
        compose.onNodeWithText("Отвязать устройство").performClick()
        compose.runOnIdle { Assert.assertEquals(listOf("dev_00000000000000000000000000000001"), removed) }
    }
}
