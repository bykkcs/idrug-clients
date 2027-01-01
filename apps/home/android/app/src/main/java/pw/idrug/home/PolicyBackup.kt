package pw.idrug.home

import android.util.JsonReader
import android.util.JsonToken
import org.json.JSONArray
import org.json.JSONObject
import java.io.StringReader
import java.time.Instant
import java.time.format.DateTimeFormatterBuilder

private val utc = DateTimeFormatterBuilder().appendInstant(3).toFormatter()

// JSONObject alone accepts duplicate keys, trailing junk and type coercions.
// Files from the system picker are untrusted. Parse once, bound recursion,
// and accept only the two schema versions written by iDrug Home.
private fun JsonReader.record(depth:Int=0):Any {
    require(depth<=10)
    return when(peek()) {
        JsonToken.BEGIN_OBJECT -> {
            beginObject()
            val out=JSONObject()
            while(hasNext()) {
                val name=nextName()
                require(!out.has(name) && name.length<=256 && out.length()<2048)
                out.put(name,record(depth+1))
            }
            endObject()
            out
        }
        JsonToken.BEGIN_ARRAY -> {
            beginArray()
            val out=JSONArray()
            while(hasNext()) {
                require(out.length()<512)
                out.put(record(depth+1))
            }
            endArray()
            out
        }
        JsonToken.STRING -> nextString().also { raw->
            require(raw.length<=4096 && raw.toByteArray().decodeToString()==raw)
        }
        JsonToken.NUMBER -> nextString().toLong()
        JsonToken.BOOLEAN -> nextBoolean()
        else -> error("Invalid JSON")
    }
}

internal data class PolicyBackup(val config:JSONObject,val version:Long?,val date:Long?) {
    fun summary():String {
        val plan=Plan(version ?: 1L,config)
        return buildList {
            date?.let { add(timeLabel(it,"d MMMM yyyy, HH:mm")+" · №"+version) }
            add("Устройств с настройками · "+plan.known.size)
            add("Правил сервисов · "+config.optJSONArray("services").objects().size)
            add("Без VPN · "+config.optJSONObject("bypass").namesSet().size)
            add("Только выбранные · "+config.optJSONObject("only").namesSet().size)
            add("Блокировок · "+config.getJSONObject("devices").length())
        }.joinToString("\n")
    }

    companion object {
        fun read(raw:ByteArray,catalog:Catalog,selective:Boolean):PolicyBackup {
            require(raw.size in 1..258*1024)
            val payload=raw.decodeToString(throwOnInvalidSequence=true).removePrefix("\uFEFF")
            val root=JsonReader(StringReader(payload)).use {
                it.isLenient=false
                val value=it.record() as JSONObject
                require(it.peek()==JsonToken.END_DOCUMENT)
                value
            }
            val legacy=root.get("format")=="idrug-home-v1"
            val date:Long?
            val version:Long?
            if(legacy) {
                require(root.length()==2)
                date=null;version=null
            } else {
                require(root.length()==4 && root.get("format")=="idrug-home-v2")
                version=(root.get("version") as Number).toLong()
                require(version in 1..9_007_199_254_740_991L)
                val text=root.get("createdAt") as String
                val created=Instant.parse(text)
                require(utc.format(created)==text)
                date=created.toEpochMilli()
            }
            val c=root.getJSONObject("config")
            validate(c,catalog,selective)
            return PolicyBackup(c,version,date)
        }

        private fun validate(c:JSONObject,catalog:Catalog,selective:Boolean) {
            fun JSONObject.keysIn(vararg allowed:String)=require(namesSet().all{it in allowed})
            fun JSONObject.table(key:String,process:(String,Any)->Unit) {
                if(!has(key))return
                val map=getJSONObject(key)
                require(map.length()<=256)
                for(mac in map.namesSet()) {
                    require(canonicalMac(mac)==mac)
                    process(mac,map.get(mac))
                }
            }
            c.keysIn("aliases","default","devices","bypass","only","rules","services","network","traffic","smart","lists")
            require(catalog.compatible(c) && c.has("devices") && c.getJSONArray("rules").length()==0)
            if(c.has("lists"))require(c.getJSONArray("lists").length()==0)
            val smart=c.getJSONObject("smart")
            smart.keysIn("name","services","fallback")
            require(labelAllowed(smart.get("name") as String))
            c.table("devices") { _,v -> require(v=="block") }
            c.table("aliases") { _,v -> require(labelAllowed(v as String)) }
            c.table("bypass") { _,v -> require(v==true) }
            c.table("only") { _,v ->
                val ids=(v as JSONArray).strings()
                require(selective && ids.toSet().size==ids.size && ids.all { it in catalog.ids })
            }
            if(c.has("services")) {
                val seen=hashSetOf<Pair<String,String>>()
                for(row in c.getJSONArray("services").objects()) {
                    row.keysIn("route","device","service")
                    val mac=row.get("device") as String
                    val service=row.get("service") as String
                    require((mac==ALL || mac==canonicalMac(mac)) && service in catalog.ids && seen.add(mac to service))
                }
            }
            if(c.has("traffic")) {
                val traffic=c.getJSONObject("traffic")
                traffic.keysIn("allowTorrents","limits")
                if(traffic.has("allowTorrents"))require(traffic.get("allowTorrents") is Boolean)
                traffic.table("limits") {_,v->
                    val limits=v as JSONObject
                    limits.keysIn("vpnMB","directMB","vpnMbps","directMbps")
                    for (key in limits.namesSet()) {
                        val cap=if(key.endsWith("Mbps"))10_000L else 10_000_000L
                        require((limits.get(key) as Number).toLong() in 0..cap)
                    }
                }
            }
            if(c.has("network")) {
                val n=c.getJSONObject("network")
                n.keysIn("name","ssid","band","guest","dns","customDNS","onFailure")
                require(n.namesSet().all { n.get(it) is String })
                n.optString("name").takeIf{it.isNotEmpty()}?.let{require(labelAllowed(it))}
                for(id in listOf("ssid","guest"))n.optString(id).takeIf{it.isNotEmpty()}?.let{require(it.validSsid())}
                require(n.optString("guest").isEmpty() || n.optString("guest")!=n.optString("ssid"))
                require(n.optString("band") in setOf("","both","2.4","5"))
                require(n.optString("onFailure") in setOf("","block","direct"))
                val dns=n.optString("dns")
                val custom=n.optString("customDNS")
                require(dns in setOf("","auto","cloudflare","quad9","custom"))
                if(dns=="custom") {
                    val bytes=custom.split(".").map { part -> part.toInt().also{require(it in 0..255 && it.toString()==part)} }
                    require(bytes.size==4 && bytes.first()!=127 && bytes.first() !in 224..239 && bytes.any{it!=0} && bytes.any{it!=255})
                } else require(custom.isEmpty())
            }
        }
    }
}
