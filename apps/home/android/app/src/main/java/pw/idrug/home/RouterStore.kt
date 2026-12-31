package pw.idrug.home

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import androidx.compose.runtime.*
import bridge.Bridge
import bridge.Panel
import java.io.IOException
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

internal class RouterError(val code: Int, val hint: String) : IOException(hint)
internal interface RouterTransport {
    fun request(method: String, path: String, body: String): String
    fun close() {}
}

/** Called only under RouterStore's IO mutex. Close expired sessions without
 * replaying the action that failed. Only a new read is allowed to reopen one. */
internal class LocalTransport(context: Context, private val fingerprint: String) : RouterTransport {
    private val store = OwnerStore(context.applicationContext)
    val address: String = store.host(fingerprint) ?: throw IOException()
    private var active: Panel? = null
    override fun request(method:String,path:String,body:String):String {
        if (active == null) {
            if (method!="GET") throw RouterError(401,"Подключитесь к роутеру заново.")
            active = Bridge.openPanel(address,store.tls(fingerprint) ?: throw IOException(),store.reveal(fingerprint) ?: throw IOException())
        }
        val text = active!!.request(method,path,body)
        if (JSONObject(text).optInt("status")==401) active=null
        return text
    }
    override fun close() {
        val old = active
        active = null
        old?.close()
    }
}

internal data class Revision(val title: String, val config: JSONObject, val version: Long)
private enum class Edit { SAVE, UNDO, REDO }
internal class RouterStore(
    val address: String,
    val fingerprint: String,
    private val wire: RouterTransport,
    val scope: CoroutineScope,
    val message: (String) -> Unit
) {
    private val mutex = Mutex()
    private var closed = false
    private var lastPlanRead = 0L
    private var lastGraph = 0L
    var sample by mutableStateOf<NetworkSample?>(null)
        private set
    var stale by mutableStateOf(false)
        private set
    var issue by mutableStateOf<String?>(null)
        private set
    var plan by mutableStateOf<Plan?>(null)
        private set
    var catalog by mutableStateOf<Catalog?>(null)
        private set
    var working by mutableStateOf<String?>(null)
        private set
    var editing=false
    var conflict by mutableStateOf(false)
        private set
    var graph by mutableStateOf<Graph?>(null)
        private set
    var chartError by mutableStateOf(false)
        private set
    private var plotTarget = ""
    private var plotWindow = 300
    private var live = ArrayDeque<Reading>()
    private var graphRemote = false
    private val refreshLock = Mutex()
    val undo = mutableStateListOf<Revision>()
    val redo = mutableStateListOf<Revision>()
    val ready get() = plan!=null && catalog!=null && sample!=null
    val writable get() = ready && !stale && working==null && !conflict
    val busy get() = working != null
    private fun read(method:String, endpoint:String, body:String=""):String {
        val reply = JSONObject(wire.request(method,"/api/v1/"+endpoint,body))
        val code = reply.getInt("status")
        if (code != 200) {
            val info = if (code in listOf(400,409,410,425,503)) runCatching {
                JSONObject(reply.getString("body")).optString("error").takeIf { it.isNotBlank() && it.length<320 }
            }.getOrNull() else null
            throw RouterError(code,info ?: when (code) {
                401 -> "Сеанс завершён. Обновите данные роутера."
                403 -> "Нужен доступ владельца роутера."
                404,405,501 -> "Обновите пакет iDrug Home на роутере."
                else -> "Нет ответа от роутера. Проверьте Wi-Fi."
            })
        }
        return reply.getString("body")
    }
    private suspend fun <T> io(action: () -> T): T = withContext(Dispatchers.IO) {
        mutex.withLock {
            if (closed) throw CancellationException()
            try { action() } catch (_: LinkageError) { throw IOException() }
        }
    }
    private fun get(path: String) = JSONObject(read("GET",path))
    private fun post(path:String,data:JSONObject) = JSONObject(read("POST",path,data.toString()))
    private fun fetchPlan() = Plan.parse(get("plan"))
    private fun fail(e:Exception) {
        if (e is CancellationException) throw e
        stale = true
        issue = (e as? RouterError)?.hint ?: "Роутер недоступен. Проверьте домашний Wi-Fi."
    }
    private fun addLive(s:NetworkSample) {
        val counter=s.reading(plotTarget)
        if (counter==null) {
            live.clear()
            if (!graphRemote) graph=null
            return
        }
        val last=live.lastOrNull()
        if (last!=null && (last.since!=counter.since || last.source!=counter.source ||
                    last.at>counter.at || last.rx>counter.rx || last.tx>counter.tx)) {
            live.clear()
            graph=null
            graphRemote=false
            lastGraph=0
        }
        if (live.lastOrNull()?.at!=counter.at) live.addLast(counter)
        while (live.size>2 && (counter.at-live[1].at>300_000 || live.size>165)) live.removeFirst()
        if (!graphRemote && plotWindow==300) graph=Graph.local(counter.at,live)
    }
    fun graphFor(target: String, window: Int) = graph?.takeIf { target==plotTarget && window==plotWindow }
    fun selectGraph(target: String, window: Int) {
        require(target==ALL || canonicalMac(target)==target || target.isEmpty())
        require(window in listOf(300,3600,86400))
        if (target==plotTarget && plotWindow==window) return
        if (target!=plotTarget) live.clear()
        plotTarget=target;plotWindow=window
        lastGraph=0;graph=null;graphRemote=false;chartError=false
        if (target.isNotEmpty()) sample?.let(::addLive)
    }
    private suspend fun fetchGraph(s:NetworkSample, now:Long) {
        if (plotTarget.isEmpty() || !s.history || lastGraph!=0L && now-lastGraph<14_000 || busy) return
        val target=plotTarget
        val period=plotWindow
        lastGraph=now
        try {
            val data=io {
                val query=JSONObject().put("window",period)
                if (target!=ALL) query.put("device",target)
                Graph.parse(post("traffic",query),period)
            }
            if (period!=plotWindow || target!=plotTarget) return
            graphRemote=data.duration>0 || period!=300
            if (graphRemote) graph=data
            chartError=false
        } catch (cancel:CancellationException) { throw cancel }
          catch (e:Exception) {
            if (period!=plotWindow || target!=plotTarget) return
            chartError = e !is RouterError || e.code!=404
            graphRemote=false
            graph=null
            addLive(s)
        }
    }
    suspend fun refresh(dirty:Boolean=false, maxMs:Long=65_000, force:Boolean=false) {
        if (busy) return
        // Navigation cancels old polls, but a blocking HTTPS read can still be
        // finishing. The first draw of the new range must not skip its fetch.
        if (force) refreshLock.lock() else if (!refreshLock.tryLock()) return
        try {
            if (busy) return
            val now=SystemClock.elapsedRealtime()
            val old=sample
            val base=plan
            val syncPlan=base==null || force || stale || conflict || now-lastPlanRead>30_000
            val result=io {
                val snapshot=NetworkSample.parse(get("snapshot"),old,maxMs)
                val version=snapshot.pilot?.optLong("version",0) ?: 0
                val next=if (syncPlan || (version>0 && version!=base.version)) fetchPlan() else null
                val list=if (catalog==null || old?.version!=snapshot.version)
                    Catalog.parse(JSONArray(read("GET","services")),get("presets?builtin=1")) else null
                Triple(snapshot,next,list)
            }
            if (working!=null || base!==plan) return
            val (network,current,layout)=result
            if (current!=null) {
                lastPlanRead=now
                if (base==null) plan=current
                else if (current.version!=base.version || current.config.toString()!=base.config.toString()) {
                    undo.clear();redo.clear()
                    if (dirty || editing) conflict=true else { plan=current;conflict=false }
                } else if (!dirty && !editing) conflict=false
            }
            if (layout!=null) catalog=layout
            sample=network
            stale=false;issue=null
            if (old!=null && (network.uptime<old.uptime || network.iface!=old.iface)) {
                graph=null;lastGraph=0;live.clear();graphRemote=false
            }
            if (plotTarget.isNotEmpty()) {
                addLive(network)
                fetchGraph(network,now)
            }
        } catch (e:Exception) { fail(e) }
        finally { refreshLock.unlock() }
    }

    fun retry(dirty:Boolean=false) { scope.launch { refresh(dirty,force=true) } }

    fun power() {
        if (!writable) return
        val s=sample ?: return
        val p=s.pilot ?: return
        val enable=!p.optBoolean("active") && !p.optBoolean("auto")
        if (enable && !p.optBoolean("homeAvailable") && !s.system.optBoolean("vpnHome")) {
            message("Обновите пакет на роутере."); return
        }
        working=if (enable) "Включаем VPN…" else "Выключаем VPN…"
        scope.launch {
            try {
                val status=io { post("pilot",JSONObject().put("enable",enable).put("scope","home")) }
                if (status.opt("active")!=enable || (enable && status.optString("scope")!="home") ||
                    (!enable && status.optBoolean("auto"))) throw IOException()
                val raw=s.raw.cloneConfig()
                raw.getJSONObject("system").put("vpnPilot",status)
                sample=s.copy(raw=raw, system=raw.getJSONObject("system"))
            } catch (e:Exception) {
                if (e is CancellationException) throw e
                message((e as? RouterError)?.hint ?: "Состояние VPN не подтверждено. Проверяем роутер.")
            } finally { working=null }
            refresh(force=true)
        }
    }

    fun save(base:Plan, next:JSONObject, title:String, success:()->Unit={}) = edit(base,next,title,Edit.SAVE,success)
    fun restore(redoStep:Boolean) {
        val next=(if (redoStep) redo else undo).lastOrNull() ?: return
        edit(plan ?: return,next.config,next.title,if (redoStep) Edit.REDO else Edit.UNDO) {}
    }
    private fun edit(base:Plan,next:JSONObject,title:String,action:Edit,success:()->Unit) {
        if (plan!==base || !writable) { message("Данные изменились. Обновите настройки."); return }
        val payload=base.payload(next)
        if (payload.toByteArray().size>256*1024) { message("Настройки занимают больше 256 КиБ.");return }
        working="Применяем настройки…"
        scope.launch {
            try {
                val saved=io { Plan.parse(JSONObject(read("PUT","plan",payload))) }
                require(saved.version==base.version || saved.version==base.version+1)
                if (saved.version!=base.version) {
                    if (action==Edit.SAVE) redo.clear()
                    if (action==Edit.UNDO) undo.removeAt(undo.lastIndex)
                    if (action==Edit.REDO) redo.removeAt(redo.lastIndex)
                    val stack=if (action==Edit.UNDO) redo else undo
                    stack.add(Revision(title,base.config,base.version))
                    if (stack.size>10) stack.removeAt(0)
                }
                plan=saved
                success()
                message("Настройки сохранены")
            } catch (e:Exception) {
                if (e is CancellationException) throw e
                if (e is RouterError && e.code==409) { conflict=true;lastPlanRead=0 }
                else if (e !is RouterError || e.code==401) fail(e)
                message((e as? RouterError)?.hint ?: "Не удалось подтвердить сохранение. Проверьте связь с роутером.")
            } finally { working=null }
        }
    }

    suspend fun wifi() = io { get("wifi") }
    suspend fun applyWifi(body:JSONObject) = io { post("wifi/apply",body) }
    suspend fun confirmWifi(token:String) = io { post("wifi/confirm",JSONObject().put("token",token)).getBoolean("ok") }

    fun access(context: Context): RouterAccess? {
        val s=sample ?: return null
        val p=plan ?: return null
        if (stale || conflict || catalog?.compatible(p.config)!=true) return null
        val router=RouterBinding.from(RouterBinding.attach(Intent(context,AccountActivity::class.java)
            .putExtra("router",fingerprint),fingerprint,s.system))
        return RouterAccess(router,s.pilot!=null,s.system.optBoolean("vpnHome")) { target,url,token,replace ->
            if (!writable || plan!==p) throw IOException()
            working="Подключаем роутер…"
            try {
                io {
                    fun valid() { if (token!=AccountSession.current() || !scope.isActive) throw IOException() }
                    valid()
                    AccountActivity.activate(wire::request, {
                        valid()
                        val connection=target.connection(url)
                        valid()
                        if (AccountApi().devices(token).slots.none(target::matches)) throw AccountActivity.ConnectionError("Привязка ещё не подтверждена.")
                        valid()
                        connection
                    }, replace)
                }
            } finally { working=null;retry() }
        }
    }
    fun close() {
        CoroutineScope(Dispatchers.IO).launch {
            mutex.withLock { closed=true;runCatching { wire.close() } }
        }
    }
}
