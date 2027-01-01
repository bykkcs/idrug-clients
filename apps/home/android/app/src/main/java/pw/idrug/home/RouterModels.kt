package pw.idrug.home

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.DateTimeFormatterBuilder
import java.util.Locale
import kotlin.math.*

internal fun JSONArray?.objects() = if (this == null) emptyList() else List(length()) { getJSONObject(it) }
internal fun JSONArray?.strings() = if (this == null) emptyList() else List(length()) { getString(it) }
internal fun JSONObject?.namesSet(): Set<String> = this?.keys()?.asSequence()?.toSet().orEmpty()
internal fun JSONObject.cloneConfig() = JSONObject(toString())
internal fun JSONObject.section(name: String): JSONObject = optJSONObject(name) ?: JSONObject().also { put(name,it) }
internal fun JSONObject.dropEmpty(vararg names: String) {
    for (name in names) if (optJSONObject(name)?.length() == 0 || optJSONArray(name)?.length() == 0) remove(name)
}
internal const val ALL = "*"
internal val MAC = Regex("([A-F0-9]{2}:){5}[A-F0-9]{2}")
internal fun canonicalMac(input: String): String? {
    val raw = input.trim().uppercase(Locale.ROOT).replace('-', ':')
    val value = if (raw.length == 12) raw.chunked(2).joinToString(":") else raw
    return value.takeIf { MAC.matches(it) && it != "00:00:00:00:00:00" && it.take(2).toInt(16) and 1 == 0 }
}
internal fun labelAllowed(value: String) = value.trim() == value && value.codePointCount(0, value.length) in 1..40 &&
    value.matches(Regex("""[ \p{L}\p{M}\p{N}\p{P}\p{S}]+"""))

private val ru = Locale.forLanguageTag("ru-RU")
internal fun magnitude(value: Double): String = when {
    value >= 100 || value % 1.0 == 0.0 -> "%.0f".format(ru,value)
    value >= 10 -> "%.1f".format(ru,value)
    else -> "%.2f".format(ru,value).trimEnd('0').trimEnd(',')
}
internal fun bytes(count: Long?): String {
    if (count == null || count < 0) return "—"
    val i = when {
        count >= 1_000_000_000_000 -> 4
        count >= 1_000_000_000 -> 3
        count >= 1_000_000 -> 2
        count >= 1000 -> 1
        else -> 0
    }
    return magnitude(count / 1000.0.pow(i)) + " " + listOf("Б","КБ","МБ","ГБ","ТБ")[i]
}
internal fun rate(bps: Double?): String = when {
    bps == null || !bps.isFinite() || bps < 0.0 -> "—"
    bps == 0.0 -> "0 бит/с"
    bps < 1000 -> bps.roundToLong().toString() + " бит/с"
    bps < 1e6 -> magnitude(bps/1000) + " Кбит/с"
    bps < 1e9 -> magnitude(bps/1e6) + " Мбит/с"
    else -> magnitude(bps/1e9) + " Гбит/с"
}
internal fun timeLabel(epoch: Long, pattern: String = "HH:mm"): String =
    DateTimeFormatter.ofPattern(pattern, ru).withZone(ZoneId.systemDefault()).format(Instant.ofEpochMilli(epoch))
internal fun elapsed(seconds: Long): String = when {
    seconds < 0 -> "—"
    seconds >= 86400 -> "${seconds/86400} д ${seconds/3600%24} ч"
    seconds >= 3600 -> "${seconds/3600} ч ${seconds/60%60} мин"
    seconds >= 60 -> "${seconds/60} мин"
    else -> "$seconds с"
}

internal data class Throughput(val down: Double, val up: Double)
internal data class Reading(val at: Long, val rx: Long, val tx: Long, val since: Long, val source: String) {
    fun delta(last: Reading?, maxMs: Long = 65_000): Throughput? {
        if (last == null || last.since != since || last.source != source ||
            rx < last.rx || tx < last.tx || (at-last.at) !in 250L..maxMs) return null
        return Throughput((rx-last.rx)*8000.0/(at-last.at),(tx-last.tx)*8000.0/(at-last.at))
    }
}
internal data class Point(val rx: Long, val tx: Long, val ms: Long) {
    val speed get() = if (ms > 0) Throughput(rx*8000.0/ms,tx*8000.0/ms) else null
}
internal data class Graph(val step: Int,val end: Long,val points: List<Point>, val partial: Boolean = false) {
    val start get() = end - 1000L * step * points.size
    val rx get() = points.sumOf { it.rx }
    val tx get() = points.sumOf { it.tx }
    val duration get() = points.sumOf { it.ms }
    fun time(i:Int) = start + i * step * 1000L
    companion object {
        fun parse(input: JSONObject, window: Int): Graph {
            val step = input.getInt("step")
            val end = input.getLong("end")
            val series = input.getJSONArray("points")
            require(step in listOf(15,60,900) && end > 0 && series.length() in 1..96 && series.length()*step == window)
            return Graph(step,end,series.objects().map {
                val dt = it.getLong("ms")
                val rx = it.getLong("rx")
                val tx = it.getLong("tx")
                require(dt in 0..step*1000L && rx in 0..10_000_000L*dt && tx in 0..10_000_000L*dt)
                Point(rx, tx, dt)
            }, input.optBoolean("partial"))
        }
        // Live measured intervals for routers before 0.18 and during the first two samples.
        fun local(now: Long, history: List<Reading>): Graph {
            val points = MutableList(60) { Point(0,0,0) }
            val end = (now+4999)/5000*5000
            val start = end - 300000
            history.zipWithNext().forEach { (a,b) ->
                if (b.delta(a) == null || b.at <= start || a.at >= end) return@forEach
                val dt = b.at-a.at
                var at = max(start,a.at)
                while (at < min(end,b.at)) {
                    val k = ((at-start)/5000).toInt()
                    val stop = min(b.at, start+(k+1)*5000)
                    fun part(v: Long) = (v*(stop-a.at).toDouble()/dt).roundToLong() - (v*(at-a.at).toDouble()/dt).roundToLong()
                    val prev = points[k]
                    points[k] = Point(prev.rx+part(b.rx-a.rx),prev.tx+part(b.tx-a.tx),prev.ms+stop-at)
                    at = stop
                }
            }
            return Graph(5,end,points)
        }
    }
}

internal data class Lease(val mac: String,val name: String,val ip: String,val sample: Reading?,val speed: Throughput?)
internal data class NetworkSample(
    val raw: JSONObject, val system: JSONObject, val wan: Reading?, val speed: Throughput?,
    val leases: Map<String, Lease>, val iface: String, val at: Long
) {
    val pilot: JSONObject? get() = system.optJSONObject("vpnPilot")
    val geo get() = system.optBoolean("smartGeo")
    val selective get() = system.optBoolean("selectiveVPN")
    val history get() = raw.optBoolean("history")
    val partial get() = raw.optString("clientTraffic") == "partial"
    val model get() = system.optString("model").ifBlank { "Cudy WR3000S" }
    val uptime get() = system.optLong("uptimeSeconds",-1)
    val version get() = system.optString("panelVersion","—")
    val events get() = system.optJSONArray("events").objects()
    fun reading(target: String) = if (target == ALL) wan else leases[target]?.sample
    companion object {
        fun parse(raw: JSONObject, previous: NetworkSample? = null, maxMs: Long = 65000): NetworkSample {
            require(raw.opt("demo") == false)
            val system = raw.getJSONObject("system")
            val at = raw.optLong("at",System.currentTimeMillis())
            val iface = raw.getString("iface")
            val old = previous?.takeUnless { system.optLong("uptimeSeconds",-1) < it.uptime }
            fun parseCounters(o: JSONObject, source: String, isWan: Boolean): Reading? {
                val rx = o.optLong("rxBytes",-1); val tx = o.optLong("txBytes",-1)
                val since = if (isWan) 0 else o.optLong("since",-1)
                val ts = if (isWan) at else o.optLong("at",-1)
                if (min(rx,tx)<0 || ts <= 0 || since < 0 || since > ts) return null
                return Reading(ts,rx,tx,since,source)
            }
            val wan = if (raw.optBoolean("missingWAN")) null else parseCounters(raw,iface,true)
            val clients = linkedMapOf<String,Lease>()
            for (row in raw.optJSONArray("clients").objects()) {
                val mac = canonicalMac(row.optString("mac")) ?: continue
                val ip = row.optString("ip")
                val t = row.optJSONObject("traffic")?.let { parseCounters(it,ip,false) }
                val prev = old?.leases?.get(mac)
                // Client counters tick independently of the selected WAN poll interval.
                val clientLimit = maxOf(32_000L, maxMs)
                val rate = when {
                    t == null || at - t.at > clientLimit -> null
                    t == prev?.sample -> prev.speed
                    else -> t.delta(prev?.sample, clientLimit)
                }
                clients[mac] = Lease(mac,row.optString("name"), ip,t,rate)
            }
            return NetworkSample(raw,system,wan,wan?.delta(old?.wan,maxMs),clients,iface,at)
        }
    }
}

internal data class Service(val id: String, val name: String, val search: String, val category: String)
internal data class Catalog(val entries: List<Service>, val standard: JSONObject) {
    val ids = entries.map { it.id }.toSet()
    private val lookup = standard.getJSONObject("services")
    fun defaultVPN(id: String, geo: Boolean) = lookup.optString(id,if (geo) "vpn" else "direct") == "vpn"
    fun compatible(config: JSONObject): Boolean {
        val smart = config.optJSONObject("smart") ?: return false
        val choices = smart.optJSONObject("services") ?: return false
        return config.optString("default") == "smart" && smart.optString("fallback") == "direct" &&
            choices.namesSet().all { it in ids } && entries.all { choices.optString(it.id,"direct") == lookup.optString(it.id,"direct") } &&
            (config.optJSONArray("lists")?.length() ?: 0) == 0 && config.optJSONArray("rules")?.length() == 0 &&
            config.optJSONObject("devices").namesSet().all { config.getJSONObject("devices").getString(it) == "block" } &&
            config.optJSONArray("services").objects().all { it.optString("route") in setOf("vpn","direct") && it.optString("service") in ids }
    }

    companion object {
        fun parse(list: JSONArray, presets: JSONObject): Catalog {
            val entries = list.objects().map {
                val name = it.getString("name")
                val id = it.getString("id")
                val group = it.optString("category")
                Service(id,name,(listOf(id,name,group)+it.optJSONArray("aliases").strings()).joinToString(" ").lowercase(ru),group)
            }
            val base = presets.getJSONArray("presets").objects().single { it.optString("id") == "smart" }.getJSONObject("profile")
            val routes = base.getJSONObject("services")
            require(entries.isNotEmpty() && entries.distinctBy { it.id }.size == entries.size && base.getString("fallback") == "direct")
            require(routes.namesSet().all { routes.getString(it) in listOf("vpn","direct") })
            return Catalog(entries,base)
        }
    }
}

internal data class Plan(val version: Long, val config: JSONObject) {
    val name = config.optJSONObject("network")?.optString("name")?.ifBlank { null } ?: "Домашняя сеть"
    val overrides = config.optJSONArray("services").objects().groupBy { it.getString("device") }
        .mapValues { (_, rows) -> rows.associate { it.getString("service") to (it.getString("route")=="vpn") } }
    val known: Set<String> = buildSet {
        for (key in listOf("aliases","devices","bypass","only")) addAll(config.optJSONObject(key).namesSet())
        addAll(config.optJSONObject("traffic")?.optJSONObject("limits").namesSet())
        addAll(overrides.keys)
        addAll(config.optJSONArray("rules").objects().map { it.optString("device") })
        removeAll { !MAC.matches(it) }
    }
    fun alias(mac: String) = config.optJSONObject("aliases")?.optString(mac).orEmpty()
    fun label(mac:String, client: Lease?) = alias(mac).ifBlank { client?.name?.ifBlank { null } ?: client?.ip ?: mac }
    fun scope(mac:String) = RouteSelection(
        overrides[mac].orEmpty(),
        config.optJSONObject("only")?.optJSONArray(mac)?.strings()?.toSet(),
        config.optJSONObject("bypass")?.optBoolean(mac) == true,
        config.optJSONObject("devices")?.optString(mac)=="block", alias(mac)
    )
    fun payload(next: JSONObject): String = JSONObject().put("version",version).put("config",next).toString()
    fun backup(): ByteArray {
        val iso = DateTimeFormatterBuilder().appendInstant(3).toFormatter().format(Instant.now())
        return JSONObject().put("format","idrug-home-v2").put("createdAt",iso).put("version",version).put("config",config).toString().toByteArray()
    }
    companion object {
        fun parse(raw: JSONObject): Plan {
            val version = raw.getLong("version")
            val config = raw.getJSONObject("config")
            require(version in 1..9_007_199_254_740_991L && config.has("devices") && config.has("rules"))
            return Plan(version,config)
        }
        fun restore(raw: ByteArray, catalog: Catalog, selective: Boolean):JSONObject =
            PolicyBackup.read(raw,catalog,selective).config
    }
}
