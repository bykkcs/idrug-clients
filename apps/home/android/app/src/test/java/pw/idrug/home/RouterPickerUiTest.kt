package pw.idrug.home

import androidx.compose.runtime.*
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import org.junit.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(qualifiers="ru-rRU-w392dp-h824dp-port-notnight-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class RouterPickerUiTest {
    @get:Rule val compose=createComposeRule()
    val state=RouterPickerState(true,"192.168.7.1",false,"")
    var selection:Pair<String,Boolean>?=null
    var profile=0
    var wifi=0
    private val actions=object:RouterPickerActions {
        override fun choose(board:String,manual:Boolean){selection=board to manual}
        override fun profile(){profile++}
        override fun wifi(){wifi++}
        override fun reference(url:String){error("No external page in UI test")}
        override fun back(){error("No paired router")}
    }
    private fun start(bench:Boolean=false,dark:Boolean=false) {
        compose.setContent {
            IDrugExpressiveTheme(dark,false){RouterPickerScreen(state,bench,actions)}
        }
        compose.waitForIdle()
    }
    @Test fun autoAndManualDoNotSelectAFalseModel() {
        start()
        compose.onNodeWithText("Проверить роутер").performClick()
        Assert.assertEquals("" to false,selection)
        compose.onNodeWithText("Ввести адрес вручную").performClick()
        Assert.assertEquals("" to true,selection)
        compose.onNodeWithContentDescription("Профиль iDrug").performClick()
        Assert.assertEquals(1,profile)
        compose.runOnIdle{state.update(false,"")}
        compose.onNodeWithText("Настройки Wi-Fi").performClick()
        Assert.assertEquals(1,wifi)
    }
    @Test fun exactRegionChoiceAndSearchStaySeparate() {
        start()
        val list=compose.onNodeWithTag("router-list")
        list.performScrollToNode(hasText("Модель, марка, ревизия"))
        compose.onNode(hasSetTextAction()).performTextInput("AX80 EU")
        list.performScrollToNode(hasTestTag("router-tplink,archer-ax80-v1-eu"))
        compose.onNodeWithTag("router-tplink,archer-ax80-v1-eu").performClick()
        compose.onNodeWithText("Проверить эту модель").performScrollTo().performClick()
        Assert.assertEquals("tplink,archer-ax80-v1-eu" to false,selection)
    }
    @Test fun labModeExplainsHardwareLimitsAndNoMatch() {
        start(bench=true,dark=true)
        val list=compose.onNodeWithTag("router-list")
        list.performScrollToNode(hasText("Лабораторный режим включён"))
        compose.onNodeWithText("Лабораторный режим включён").assertIsDisplayed()
        list.performScrollToNode(hasText("Модель, марка, ревизия"))
        compose.onNode(hasSetTextAction()).performTextInput("AX3000T RD03v2")
        list.performScrollToNode(hasText("Модель не найдена"))
        compose.onNodeWithText("Модель не найдена").assertIsDisplayed()
        Assert.assertNull(selection)
    }
}
