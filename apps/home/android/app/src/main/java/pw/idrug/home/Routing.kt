package pw.idrug.home

import org.json.JSONArray
import org.json.JSONObject

/** Personal choices stay dormant while bypass, block or only-selected wins.
 * An empty selected set means all direct. A null set restores ordinary Smart. */
internal data class RouteSelection(
    val rules: Map<String, Boolean> = emptyMap(),
    val selected: Set<String>? = null,
    val bypass: Boolean = false,
    val blocked: Boolean = false,
    val alias: String = ""
) {
    val mode get() = when {
        blocked -> "Интернет заблокирован"
        bypass -> "Без VPN"
        selected != null -> if (selected.isEmpty()) "Всё напрямую" else "VPN · " + selected.size + when {
            selected.size%100 in 11..14 -> " сервисов"
            selected.size%10==1 -> " сервис"
            selected.size%10 in 2..4 -> " сервиса"
            else -> " сервисов"
        }
        rules.isEmpty() -> "Правила дома"
        else -> "Свои правила · " + rules.size
    }
}

internal enum class DeviceMode(val title:String, val hint:String) {
    SMART("Smart","Правила дома с вашими изменениями"),
    SELECTED("Только выбранные","Остальные сайты и приложения — напрямую"),
    DIRECT("Без VPN","Все сайты и приложения — напрямую")
}

/** A single immutable revision is the base of every draft. No write on a tap. */
internal data class Draft(
    val plan: Plan,
    val catalog: Catalog,
    val geo: Boolean,
    val target: String,
    val value: RouteSelection = plan.scope(target),
    private val paused: Set<String>? = null,
    val forget: Boolean = false
) {
    val home = target == ALL
    private val initial = plan.scope(target)
    val mode get() = when {
        value.bypass -> DeviceMode.DIRECT
        value.selected != null -> DeviceMode.SELECTED
        else -> DeviceMode.SMART
    }
    fun base(id: String): Boolean =
        (if (!home) plan.overrides[ALL]?.get(id) else null) ?: catalog.defaultVPN(id,geo)
    fun on(id: String): Boolean = !value.bypass && !value.blocked &&
        (value.selected?.contains(id) ?: value.rules[id] ?: base(id))
    fun edited(id: String) = value.selected?.contains(id) ?: (value.rules[id]?.let { it != base(id) } ?: false)
    val changes get() = if (value.selected != null) value.selected.size else value.rules.keys.count(::edited)
    val pending get() = when {
        forget -> 1
        value == initial -> 0
        else -> listOf(value.alias != initial.alias, value.bypass != initial.bypass,
            value.blocked != initial.blocked, (value.selected==null) != (initial.selected==null)).count { it } +
            (value.rules.keys+initial.rules.keys).count { value.rules[it] != initial.rules[it] } +
            if (value.selected == null) 0 else (value.selected + initial.selected.orEmpty()).count {
                value.selected.contains(it) != (initial.selected?.contains(it) == true)
            }
    }
    fun toggle(id:String):Draft {
        require(id in catalog.ids && !value.bypass && !value.blocked && !forget)
        val selected = value.selected
        if (selected != null) return copy(value=value.copy(selected=if (id in selected) selected-id else selected+id))
        val next = !on(id)
        val rules = if (next == base(id)) value.rules-id else value.rules+(id to next)
        return copy(value=value.copy(rules=rules))
    }
    fun changeMode(mode:DeviceMode):Draft {
        require(!home && !value.blocked && !forget)
        return when(mode) {
            DeviceMode.DIRECT -> copy(value=value.copy(bypass=true))
            DeviceMode.SMART -> copy(value=value.copy(bypass=false,selected=null), paused=value.selected ?: paused)
            DeviceMode.SELECTED -> copy(value=value.copy(bypass=false,selected=value.selected ?: paused ?: emptySet()))
        }
    }
    fun clearRules() = copy(value = if (value.selected == null) value.copy(rules=emptyMap()) else value.copy(selected=emptySet()))
    fun config(): JSONObject {
        require(home || canonicalMac(target)==target)
        val c = plan.config.cloneConfig()
        val local = if (forget) RouteSelection() else value
        if (!home) {
            fun entry(key:String, obj:Any?) {
                if (obj == null) c.optJSONObject(key)?.remove(target) else c.section(key).put(target,obj)
            }
            require(local.alias.isEmpty() || labelAllowed(local.alias))
            entry("aliases",local.alias.ifEmpty { null })
            entry("bypass",true.takeIf { local.bypass })
            entry("devices","block".takeIf { local.blocked })
            entry("only",local.selected?.let { ids ->
                require(ids.all { it in catalog.ids })
                JSONArray(catalog.entries.map { it.id }.filter { it in ids })
            })
            if (forget) {
                c.optJSONObject("traffic")?.optJSONObject("limits")?.remove(target)
                c.optJSONObject("traffic")?.dropEmpty("limits")
            }
        }
        val choices = plan.overrides + (target to local.rules)
        val shared = choices[ALL].orEmpty()
        val rows = JSONArray()
        for ((key,services) in choices) for ((id,on) in services) {
            val fallback = (if (key != ALL) shared[id] else null) ?: catalog.defaultVPN(id,geo)
            // While in selected-only mode, do not erase dormant preferences.
            if (on != fallback || c.optJSONObject("only")?.has(key)==true) {
                rows.put(JSONObject().put("device",key).put("service",id).put("route",if (on) "vpn" else "direct"))
            }
        }
        c.put("services",rows)
        c.dropEmpty("services","bypass","aliases","only")
        return c
    }
}

// Explicit conversion only. Older URL and list rules cannot be represented in Smart.
internal fun Plan.convert(catalog:Catalog,geo:Boolean):JSONObject {
    val c = config.cloneConfig()
    val old = c.optJSONObject("smart")
    val rules = linkedMapOf<Pair<String,String>,String>()
    if (c.optString("default")=="smart" && old != null) {
        for (service in catalog.entries) {
            val routes = old.optJSONObject("services")
            if (geo && routes?.has(service.id)!=true && !catalog.defaultVPN(service.id,false)) continue
            val route = routes?.optString(service.id,old.optString("fallback"))
            if (route=="direct" || route=="vpn") rules[ALL to service.id] = route
        }
    }
    for (row in c.optJSONArray("services").objects()) {
        val route = row.getString("route")
        if (route=="vpn" || route=="direct") rules[row.getString("device") to row.getString("service")] = route
    }
    c.put("default","smart").put("smart",catalog.standard).put("rules",JSONArray())
        .put("services",JSONArray(rules.map { (key,route) -> JSONObject().put("device",key.first).put("service",key.second).put("route",route) }))
    c.remove("lists")
    val devices=c.section("devices")
    devices.namesSet().filter { devices.optString(it)!="block" }.forEach { devices.remove(it) }
    return Draft(Plan(version,c),catalog,geo,ALL).config()
}
