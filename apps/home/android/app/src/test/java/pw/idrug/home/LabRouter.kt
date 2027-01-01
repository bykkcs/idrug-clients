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
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.*
import kotlin.math.*

internal const val computer="02:00:00:00:00:04"
internal const val mobile="02:00:00:00:00:01"

internal fun sampleWifi(advanced:Boolean=true):JSONObject {
    val result=JSONObject().put("revision","a".repeat(64)).put("editable",true)
    for (band in Band.entries) {
        val b=band.suffix
        val lo=band==Band.LOW
        result.put("ssid"+b,if(lo)"Квартира" else "Квартира 5G")
            .put("enabled"+b,true).put("canPassword"+b,true).put("security"+b,"WPA2/WPA3")
        if(!advanced)continue
        val modes=JSONObject()
        for (c in if(lo) listOf(0)+(1..13) else listOf(0,36,40,44,48,149,153,157,161,165)) {
            val m=mutableListOf("HT20","HE20")
            if(c!=165)m.addAll(listOf("HT40","HE40"))
            if(!lo && c!=165) m.addAll(listOf("VHT20","VHT40","VHT80","HE80"))
            modes.put(if(c==0)"auto" else c.toString(),JSONArray(m))
        }
        result.put("radio"+b,JSONObject().put("channel",if(lo)"auto" else "36").put("mode",if(lo)"HT20" else "HE80")
            .put("power",if(lo)"10" else "20").put("country","RU").put("modes",modes)
            .put("actualChannel",if(lo)1 else 36).put("actualMode",if(lo)"HT20" else "HE80").put("actualPower",if(lo)10 else 20)
            .put("powers",JSONArray(listOf("auto")+(1..20).map{it.toString()}))
            .put("securities",JSONArray(listOf("WPA2","WPA2/WPA3","WPA3"))))
    }
    return result
}

internal class LabRouter:RouterTransport {
    val presets=JSONObject(File("../../presets.json").readText())
    val entries=JSONArray(File("../../internal/policy/catalog.json").readText())
    val catalog=Catalog.parse(entries,presets)
    val writes=CopyOnWriteArrayList<String>()
    var config=JSONObject().put("devices",JSONObject()).put("rules",JSONArray()).put("default","smart").put("smart",catalog.standard)
        .put("only",JSONObject().put(computer,JSONArray(listOf("youtube","telegram"))))
        .put("services",JSONArray().put(JSONObject().put("device",ALL).put("service","discord").put("route","direct")))
    var version=1L
    var tick=0
    var active=true
    var legacy=false
    var offline=false
    var stale=false
    var wifi=sampleWifi()
    val base=1_798_742_100_000L
    fun plan()=JSONObject().put("version",version).put("config",config)
    fun network(i:Int):JSONObject {
        val now=base+i*5000
        val status=JSONObject().put("active",active).put("auto",active).put("scope","home").put("version",version)
            .put("homeAvailable",true).put("secureDNS",true).put("udp",true)
        val system=JSONObject().put("model","Cudy WR3000S v1").put("release","24.10.5").put("board",ReleaseApi.BOARD)
            .put("vpnPilot",status).put("vpnHome",true).put("smartGeo",true).put("selectiveVPN",true)
            .put("uptimeSeconds",225000+i*5).put("totalKiB",240000).put("availableKiB",148000).put("load1",0.17)
            .put("cpuPercent",13).put("panelVersion",if(legacy)"0.17.0" else "0.18.0").put("load5",0.09).put("load15",0.05)
            .put("agentRSSKiB",8500).put("diskAvailableKiB",47000).put("diskTotalKiB",98000)
            .put("events",JSONArray().put(JSONObject().put("level","info").put("message","VPN включён.").put("time",now))
                .put(JSONObject().put("level","warn").put("message","Сеть временно недоступна.").put("time",now-100000)))
        val clients=JSONArray()
        for((k,name) in listOf("Pixel 9 Pro","MacBook Air","Телевизор","Игровой ПК","PlayStation 5","Умная колонка").withIndex()) {
            val traffic=JSONObject().put("at",now).put("since",base-3600000).put("rxBytes",259000000L+i*1600000L*(k+1))
                .put("txBytes",15000000L+i*110000L*(k+1))
            clients.put(JSONObject().put("name",name).put("mac","02:00:00:00:00:0"+(k+1)).put("ip","192.168.1."+(20+k)).put("traffic",traffic))
        }
        return JSONObject().put("system",system).put("clients",clients).put("demo",false).put("iface","wan")
            .put("at",now).put("history",!legacy).put("rxBytes",35_000_000_000L+34_150_000L*i)
            .put("txBytes",1000_000_000L+4_100_000L*i).put("clientTraffic","ok")
    }
    fun series(window:Int,personal:Boolean=false):JSONObject {
        val step=when(window){ 300->15;3600->60;else->900 }
        val points=JSONArray()
        repeat(window/step){i->
            val row=if(personal) i+9 else i
            val factor=step*125000L/(if(personal)4 else 1)
            val down=(44+15*sin(row*.87)+21*cos(row*.39)+11*sin(row*.33)+4*sin(row*2.35)).coerceAtLeast(1.0)
            val up=(7+2*sin(row*.72)+3.5*cos(row*.44)+1.4*cos(row*2.04))
            points.put(JSONObject().put("rx",(down*factor).toLong()).put("tx",(up*factor).toLong()).put("ms",step*1000))
        }
        return JSONObject().put("points",points).put("step",step).put("end",base)
    }

    @Synchronized override fun request(method:String,path:String,body:String):String {
        if(offline) throw java.io.IOException()
        val key=path.substringAfter("/api/v1/")
        if(method!="GET" && key!="traffic")writes.add(key)
        var code=200
        val result=when(key) {
            "snapshot"-> network(tick++)
            "plan"-> if(method=="PUT" && stale) {code=409;JSONObject()} else {
                if(method=="PUT"){config=JSONObject(body).getJSONObject("config");version++}
                plan()
            }
            "services"->entries
            "presets?builtin=1"->presets
            "traffic"->series(JSONObject(body).getInt("window"),JSONObject(body).has("device"))
            "pilot"->{active=JSONObject(body).getBoolean("enable");network(tick).getJSONObject("system").getJSONObject("vpnPilot")}
            "wifi"->wifi
            "wifi/apply"->JSONObject().put("token","b".repeat(64)).put("seconds",120)
            "wifi/confirm"->JSONObject().put("ok",true)
            else->throw java.io.IOException()
        }
        return JSONObject().put("status",code).put("body",result.toString()).toString()
    }
    fun store(scope:CoroutineScope, message:(String)->Unit={}):RouterStore {
        val store=RouterStore("192.168.1.1","fixture",this,scope,message)
        store.selectGraph(ALL,300)
        runBlocking {store.refresh();store.refresh()}
        check(store.ready){store.issue.orEmpty()}
        return store
    }
}
