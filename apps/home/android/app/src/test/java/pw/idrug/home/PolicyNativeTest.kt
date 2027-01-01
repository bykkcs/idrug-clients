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
import kotlinx.coroutines.*
import android.content.Intent
import android.os.Bundle
import org.junit.Assert.*
import org.robolectric.Shadows.shadowOf
import android.os.Looper
import kotlin.math.*

@RunWith(RobolectricTestRunner::class)
class PolicyNativeTest {
    private val lab=LabRouter()
    private val plan=Plan.parse(lab.plan())
    private val scope=CoroutineScope(SupervisorJob()+Dispatchers.Main.immediate)
    private fun draft(mac:String=ALL)=Draft(plan,lab.catalog,true,mac)
    private fun idle(condition:()->Boolean) {
        for(i in 0..400) {
            shadowOf(Looper.getMainLooper()).idle()
            if(condition())return
            Thread.sleep(10)
        }
        fail("No result")
    }
    @After fun close(){scope.cancel()}

    @Test fun smartHomeInheritedByNewClients() {
        val home=draft()
        val personal=draft(mobile)
        assertFalse(home.on("discord"))
        assertTrue(personal.on("youtube"))
        for (service in lab.catalog.entries) assertEquals(home.on(service.id),personal.on(service.id))
        val change=home.toggle("youtube").toggle("telegram")
        assertEquals(2,change.pending)
        assertFalse(change.on("youtube"))
        assertEquals(0,change.toggle("telegram").toggle("youtube").pending)
        val out=change.config()
        assertTrue(personal.on("youtube"))
        val next=Plan(2,out)
        assertFalse(Draft(next,lab.catalog,true,mobile).on("youtube"))
        assertTrue(Draft(next,lab.catalog,true,computer).on("youtube"))
        assertEquals(3,next.overrides[ALL]?.size)
        assertEquals(0,change.clearRules().changes)
    }

    @Test fun arbitrarySitesAndExplicitSmartExceptions() {
        val s=draft()
        val unset=lab.catalog.entries.first{!lab.catalog.standard.getJSONObject("services").has(it.id)}
        assertTrue(s.on(unset.id))
        assertFalse(s.copy(geo=false).on(unset.id))
        assertFalse(s.toggle(unset.id).on(unset.id))
        assertEquals(0,s.toggle(unset.id).toggle(unset.id).pending)
        assertFalse(s.copy(geo=false).on("steam"))
    }

    @Test fun onlyTwoServicesCanBypassAndResume() {
        val computerOnly=draft(computer)
        assertEquals(DeviceMode.SELECTED,computerOnly.mode)
        assertEquals(setOf("youtube","telegram"),lab.catalog.ids.filter(computerOnly::on).toSet())
        val direct=computerOnly.changeMode(DeviceMode.DIRECT)
        assertFalse(lab.catalog.ids.any(direct::on))
        assertEquals(computerOnly.value.selected,Plan(2,direct.config()).scope(computer).selected)
        val back=direct.changeMode(DeviceMode.SELECTED)
        assertEquals(0,back.pending)
        val empty=back.clearRules()
        assertEquals(0,Plan(2,empty.config()).scope(computer).selected?.size)
        assertEquals(0,computerOnly.changeMode(DeviceMode.SMART).changeMode(DeviceMode.SELECTED).pending)
        assertFalse(Plan(2,computerOnly.copy(forget=true).config()).known.contains(computer))
    }

    @Test fun uncommittedPlanSurvivesConcurrentChange() {
        val store=lab.store(scope)
        val old=store.plan!!
        lab.version++
        runBlocking {store.refresh(dirty=true,force=true)}
        assertTrue(store.conflict)
        assertSame(old,store.plan)
        store.save(old,draft().config(),"blocked")
        assertTrue(lab.writes.isEmpty())
        runBlocking{store.refresh(force=true)}
        assertEquals(2L,store.plan!!.version)
        assertFalse(store.conflict)
        lab.offline=true
        runBlocking{store.refresh()}
        assertTrue(store.stale)
        store.power()
        assertTrue(lab.writes.isEmpty())
    }

    @Test fun singleWriteDoubleTapUndoRedo() {
        val store=lab.store(scope)
        val old=store.plan!!
        val config=draft().toggle("youtube").config()
        store.save(old,config,"test")
        store.save(old,config,"test")
        idle{!store.busy}
        assertEquals(1,lab.writes.size)
        assertEquals(1,store.undo.size)
        assertEquals(2L,store.plan!!.version)
        store.restore(false)
        idle{!store.busy}
        assertEquals(plan.config.toString(),store.plan!!.config.toString())
        store.restore(true)
        idle{!store.busy}
        assertEquals(config.toString(),store.plan!!.config.toString())
        assertEquals(4L,store.plan!!.version)
        store.power();store.power()
        idle{!store.busy && store.sample?.pilot?.optBoolean("active")==false}
        assertEquals(1,lab.writes.count{it=="pilot"})
    }

    @Test fun statsFilterGapsLeaseChangesAndWraps() {
        val read=Reading(4000,2000,1100,10,"wan")
        assertEquals(Throughput(4000.0,400.0),read.delta(Reading(2000,1000,1000,10,"wan")))
        assertNull(read.delta(read))
        assertNull(read.copy(source="lan").delta(Reading(2000,0,0,10,"wan")))
        assertNull(read.copy(at=66000).delta(read,31000))
        assertNull(read.copy(rx=1,at=8000).delta(read))
        val a=NetworkSample.parse(lab.network(1))
        val b=NetworkSample.parse(lab.network(2),a)
        assertNotNull(b.speed);assertNotNull(b.leases[computer]?.speed)
        val another=lab.network(3)
        another.getJSONArray("clients").getJSONObject(3).put("ip","192.168.1.82")
        val c=NetworkSample.parse(another,b)
        assertNull(c.leases[computer]?.speed)
        val graph=Graph.local(4000,listOf(Reading(2000,1000,1000,10,"wan"),read))
        assertEquals(2000L,graph.duration);assertEquals(1000L,graph.rx)
        assertEquals(59,graph.points.count{it.ms==0L})
        for(window in listOf(300,3600,86400)) {
            val result=Graph.parse(lab.series(window),window)
            assertEquals(window.toLong()*1000,result.duration)
        }
        lab.legacy=true
        val old=lab.store(scope)
        assertEquals(5000L,old.graph?.duration)
    }

    @Test fun clientRateSurvivesTwoSecondWanPollingButExpiresOnStaleCounter() {
        val a=NetworkSample.parse(lab.network(1))
        val current=lab.network(4)
        val b=NetworkSample.parse(current,a,10_000)
        assertNull(b.speed)
        val rate=b.leases[computer]?.speed
        assertEquals(Throughput(10240000.0,704000.0),rate)
        current.put("at",lab.base+22_000)
        val c=NetworkSample.parse(current,b,10_000)
        assertEquals(rate,c.leases[computer]?.speed)
        current.put("at",lab.base+55_000)
        assertNull(NetworkSample.parse(current,c,10_000).leases[computer]?.speed)
    }

    @Test fun cancelledWanPollDoesNotHideTheFirstClientSample() {
        val started=java.util.concurrent.CountDownLatch(1)
        val unblock=java.util.concurrent.CountDownLatch(1)
        val transport=object:RouterTransport {
            var block=false
            override fun request(method:String,path:String,body:String):String {
                if(block && path.endsWith("/snapshot")) {
                    block=false
                    started.countDown()
                    check(unblock.await(4,java.util.concurrent.TimeUnit.SECONDS))
                }
                return lab.request(method,path,body)
            }
        }
        val store=RouterStore("192.168.1.1","fixture",transport,scope){}
        runBlocking {
            store.selectGraph(ALL,300)
            store.refresh()
            assertNotNull(store.graphFor(ALL,300))
            assertNull(store.graphFor(computer,300))
            assertNull(store.graphFor(ALL,3600))
            transport.block=true
            val old=launch(start=CoroutineStart.UNDISPATCHED){store.refresh()}
            check(started.await(3,java.util.concurrent.TimeUnit.SECONDS))
            old.cancel()
            store.selectGraph(computer,3600)
            val first=launch(start=CoroutineStart.UNDISPATCHED){store.refresh(force=true)}
            unblock.countDown()
            first.join();old.join()
            assertNotNull(store.graphFor(computer,3600))
            assertNull(store.graphFor(ALL,300))
            assertFalse(store.stale)
        }
    }

    @Test fun missingOrCorruptHistoryIsNotZeroTraffic() {
        fun rejects(v:JSONObject)=assertThrows(Exception::class.java){Graph.parse(v,300)}
        val invalid=lab.series(300)
        invalid.getJSONArray("points").getJSONObject(1).put("rx",-1)
        rejects(invalid)
        rejects(lab.series(3600))
        rejects(lab.series(300).put("step",5))
        assertEquals("—",rate(null))
        assertEquals("—",bytes(null))
        assertEquals("0 Б",bytes(0))
    }

    @Test fun exportPickerWritesOnlySelectedRevision() {
        val pick=DocumentSelection()
        val first=plan
        val second=Plan(first.version+1,first.config.cloneConfig())
        assertTrue(pick.begin(first::backup))
        assertFalse(pick.begin(second::backup))
        assertEquals(first.version,JSONObject(pick.take()!!().decodeToString()).getLong("version"))
        assertNull(pick.take())
        assertTrue(pick.begin(second::backup))
        pick.take() // picker cancelled
        assertNull(pick.take())
        assertNull(DocumentSelection().take()) // process/activity recreated
    }

    @Test fun validateBackupBeforePreview() {
        val first=plan.backup()
        val file=JSONObject(first.decodeToString())
        val read=PolicyBackup.read(first,lab.catalog,true)
        assertEquals(1L,read.version)
        assertTrue(read.summary().contains("Только выбранные · 1"))
        assertTrue(read.summary().contains("Правил сервисов · 1"))
        assertEquals(plan.config.toString(),read.config.toString())
        assertFalse(file.has("snapshot"))
        assertFalse(file.has("token"))
        val v1=JSONObject().put("format","idrug-home-v1").put("config",plan.config)
        assertEquals(plan.config.toString(),Plan.restore(v1.toString().toByteArray(),lab.catalog,true).toString())
        fun bad(s:String)=assertThrows(Exception::class.java){Plan.restore(s.toByteArray(),lab.catalog,true)}
        bad(file.cloneConfig().put("createdAt","2026").toString())
        bad(file.cloneConfig().put("version",2.5).toString())
        bad(file.cloneConfig().put("jwt","example").toString())
        bad(file.toString()+" {}")
        bad(file.toString().replaceFirst("{","{\"version\":1,"))
        bad("[".repeat(4000)+"]".repeat(4000))
        for((k,value) in listOf("password" to "unsafe","aliases" to JSONObject().put(computer,""),
            "devices" to JSONObject().put("bad","block"),"only" to JSONObject().put(computer, JSONArray(listOf("steam","steam"))),
            "bypass" to JSONObject().put(computer,false),"services" to JSONArray(listOf(plan.config.getJSONArray("services").get(0),plan.config.getJSONArray("services").get(0))))) {
            bad(file.cloneConfig().put("config",plan.config.cloneConfig().put(k,value)).toString())
        }
        assertThrows(Exception::class.java){Plan.restore(first,lab.catalog,false)}
        assertThrows(Exception::class.java){Plan.restore(ByteArray(258*1024+1),lab.catalog,true)}
    }

    @Test fun wifiChangesAreSparseAndLocal() {
        val profile=WifiProfile.parse(sampleWifi())
        assertTrue(profile.high.advanced)
        assertEquals(1,profile.low.actualChannel)
        assertEquals("auto",profile.low.draft.channel)
        val next=profile.change(Band.HIGH){it.copy(channel="44",power="auto",hidden=true)}
        assertEquals(setOf("ssid24","ssid5","revision","channel5","power5","hidden5"),next.payload().namesSet())
        assertEquals("36",profile.high.draft.channel)
        assertTrue(next.snapshot()==profile)
        assertThrows(Exception::class.java){profile.change(Band.HIGH){it.copy(channel="165")}.payload()}
        assertThrows(Exception::class.java){profile.change(Band.LOW){it.copy(security="WPA3")}.payload()}
        val legacy=WifiProfile.parse(sampleWifi(false))
        assertFalse(legacy.high.advanced)
        assertThrows(Exception::class.java){legacy.change(Band.HIGH){it.copy(channel="44")}.payload()}
        assertTrue(legacy.change(Band.HIGH){it.copy(ssid="Новая")}.payload().getString("ssid5")=="Новая")
        assertTrue("я".repeat(16).validSsid())
        assertFalse("я".repeat(17).validSsid())
        assertFalse("bad\nname".validSsid())
        assertFalse(" lead".validSsid())
        assertFalse("1234567".validPassword())
        assertTrue("a'bc $?!".validPassword())
        assertFalse("secret\t123".validPassword())
    }

    @Test fun setupIsOneShotOnly() {
        val intent=Intent().putExtra("router","test").putExtra("setup",true)
        assertFalse(PanelActivity.takeSetup(Intent(intent),Bundle()))
        assertFalse(PanelActivity.takeSetup(Intent(intent).putExtra("demo",true),null))
        assertTrue(PanelActivity.takeSetup(intent,null))
        assertFalse(PanelActivity.takeSetup(intent,null))
        assertEquals(Page.HOME,Page.DEVICE.parent)
        assertEquals(Page.PROFILE,Page.PREFERENCES.parent)
        assertEquals(Page.NETWORK,Page.LOW.parent)
        assertEquals(Page.HOME,Page.NETWORK.parent)
        assertEquals(Page.EXIT,Page.HOME.parent)
    }
}
