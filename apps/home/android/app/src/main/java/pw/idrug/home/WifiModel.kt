package pw.idrug.home

import android.os.SystemClock
import androidx.compose.runtime.*
import kotlinx.coroutines.*
import org.json.JSONObject

internal enum class Band(val suffix:String,val title:String) { LOW("24","2,4 ГГц"), HIGH("5","5 ГГц") }
internal fun String.channelName()=if(this=="auto") "Авто" else this
internal fun String.dbm()=if(this=="auto") "Авто" else this+" дБм"
internal fun String.width()=filter(Char::isDigit)
internal fun String.standard()=when(takeWhile{it.isLetter()}) {
    "HT" -> "Wi-Fi 4"
    "VHT" -> "Wi-Fi 5"
    "HE" -> "Wi-Fi 6"
    else -> this
}
internal fun String.modeName()=standard()+" · "+width()+" МГц"
internal fun String.validSsid()=toByteArray().size in 1..32 && trim()==this &&
    codePoints().noneMatch { it==0xfffd || (it!=32 && Character.getType(it) in setOf(0,12,13,14,15,16,18,19)) }
internal fun String.validPassword()=length in 8..63 && all{it.code in 32..126}

internal data class RadioValues(
    val ssid:String, val security:String, val password:String="",
    val channel:String="", val mode:String="", val power:String="",
    val hidden:Boolean=false, val isolate:Boolean=false
)
internal data class Radio(
    val band:Band, val initial:RadioValues, val enabled:Boolean, val canPassword:Boolean,
    val modes:Map<String,List<String>>,val powers:List<String>,val securities:List<String>,
    val actualChannel:Int, val actualMode:String,val actualPower:Int?,val country:String,
    val draft:RadioValues=initial
) {
    val advanced get()=modes.isNotEmpty()
    val dirty get()=draft!=initial
    val needsKey get()=draft.security!=initial.security
    fun changes():List<String> = buildList {
        if(draft.ssid!=initial.ssid) add("имя сети")
        if(draft.password.isNotEmpty()) add("пароль")
        if(needsKey) add(draft.security)
        if(draft.mode!=initial.mode) add(draft.mode.modeName())
        if(draft.channel!=initial.channel) add("канал "+draft.channel.channelName())
        if(draft.power!=initial.power) add("мощность "+draft.power.dbm())
        if(draft.hidden!=initial.hidden) add(if(draft.hidden)"скрытая сеть" else "видимая сеть")
        if(draft.isolate!=initial.isolate) add(if(draft.isolate)"изоляция клиентов" else "отмена изоляции")
    }
    fun write(body:JSONObject) {
        fun set(key:String,value:String) { body.put(key+band.suffix,value) }
        require(draft.ssid.validSsid())
        set("ssid",draft.ssid)
        require(!needsKey || draft.security in securities && draft.password.isNotEmpty())
        if(needsKey) set("security",draft.security)
        if(draft.password.isNotEmpty()) {
            require(canPassword && draft.password.validPassword())
            set("password",draft.password)
        }
        if(draft.channel!=initial.channel || draft.mode!=initial.mode) {
            require(draft.mode in modes[draft.channel].orEmpty())
            if(draft.channel!=initial.channel) set("channel",draft.channel)
            if(draft.mode!=initial.mode) set("mode",draft.mode)
        }
        if(draft.power!=initial.power) {
            require(draft.power in powers)
            set("power",draft.power)
        }
        if(draft.hidden!=initial.hidden) {require(advanced);set("hidden",if(draft.hidden)"1" else "0")}
        if(draft.isolate!=initial.isolate) {require(advanced);set("isolate",if(draft.isolate)"1" else "0")}
    }
    companion object {
        fun parse(source:JSONObject,band:Band):Radio {
            val b=band.suffix
            val obj=source.optJSONObject("radio"+b) ?: JSONObject()
            val modes=obj.optJSONObject("modes")
            val config=RadioValues(source.getString("ssid"+b),source.getString("security"+b),
                channel=obj.optString("channel"),mode=obj.optString("mode"),power=obj.optString("power"),
                hidden=obj.optBoolean("hidden"),isolate=obj.optBoolean("isolate"))
            return Radio(band,config,source.getBoolean("enabled"+b),source.getBoolean("canPassword"+b),
                modes.namesSet().sortedBy { it.toIntOrNull() ?: 0 }.associateWith { modes!!.optJSONArray(it).strings() },
                obj.optJSONArray("powers").strings(),obj.optJSONArray("securities").strings(),
                obj.optInt("actualChannel",0),obj.optString("actualMode"),
                obj.optInt("actualPower",-1).takeIf { it>=0 },obj.optString("country"))
        }
    }
}

internal data class WifiProfile(val low:Radio,val high:Radio,val revision:String,val editable:Boolean) {
    val same get() = low.draft.ssid==high.draft.ssid
    val dirty get()=low.dirty || high.dirty
    val sharedCompatible get() = low.draft.security==high.draft.security && low.canPassword==high.canPassword
    fun band(band:Band)=if(band==Band.LOW) low else high
    fun snapshot()=copy(low=low.copy(draft=low.initial),high=high.copy(draft=high.initial))
    fun change(band:Band,both:Boolean=false,transform:(RadioValues)->RadioValues):WifiProfile {
        fun applied(r:Radio)=if(both || r.band==band) r.copy(draft=transform(r.draft)) else r
        return copy(low=applied(low),high=applied(high))
    }
    fun payload():JSONObject {
        require(editable && dirty)
        if(same) {
            require(sharedCompatible && low.draft.password==high.draft.password)
            if(low.initial.ssid!=high.initial.ssid && low.canPassword) require(low.draft.password.isNotEmpty())
        }
        return JSONObject().put("revision",revision).also{low.write(it);high.write(it)}
    }
    companion object {
        fun parse(o:JSONObject):WifiProfile {
            val rev=o.getString("revision")
            require(rev.matches(Regex("[a-f0-9]{64}")))
            return WifiProfile(Radio.parse(o,Band.LOW),Radio.parse(o,Band.HIGH),rev,o.getBoolean("editable"))
        }
    }
}

internal class WifiEditor(private val store:RouterStore, val firmwareImage:Boolean=false) {
    var profile by mutableStateOf<WifiProfile?>(null)
        private set
    var loading by mutableStateOf(false)
        private set
    var applying by mutableStateOf(false)
        private set
    var problem by mutableStateOf<String?>(null)
        private set
    private var receipt:String?=null
    private var until by mutableLongStateOf(0)
    private var settle=0L
    var remaining by mutableIntStateOf(0)
        private set
    val waiting get()=until!=0L
    val canConfirm get()=receipt!=null && !applying && SystemClock.elapsedRealtime()>=settle && remaining>0
    val editable get()=!firmwareImage && store.writable && profile?.editable==true && !applying && !waiting && !loading
    val dirty get()=profile?.dirty==true && !waiting

    fun update(next:WifiProfile) {if(editable && next.revision==profile?.revision){profile=next;problem=null}}
    fun reset(){ if(!applying && !waiting){profile=profile?.snapshot();problem=null} }
    fun read() {
        if(loading || applying || waiting || dirty) return
        loading=true
        store.scope.launch {
            try {profile=WifiProfile.parse(store.wifi());problem=null}
            catch (c:CancellationException){throw c}
            catch(e:Exception) {
                profile=null
                problem=(e as? RouterError)?.hint ?: "Не удалось получить настройки Wi-Fi."
            } finally { loading=false }
        }
    }
    private fun countdown(token:String?,start:Long) {
        receipt=token
        until=start+120_000L
        settle=start+8_000L
        store.scope.launch {
            while(waiting) {
                remaining=((until-SystemClock.elapsedRealtime()+999)/1000L).coerceIn(0L,120L).toInt()
                if(remaining==0) {
                    if(!applying) {finish("Подтверждения нет. Проверьте прежнюю сеть после отката.");return@launch}
                }
                delay(500)
            }
        }
    }
    private fun finish(result:String) {
        receipt=null;until=0L;profile=null
        problem=null;applying=false
        store.message(result)
        store.retry()
        read()
    }
    fun apply() {
        if(!editable || !dirty)return
        val current=profile ?: return
        val body=runCatching{current.payload()}.getOrElse { problem="Проверьте имена, пароли и параметры обеих сетей.";return }
        problem=null;applying=true
        val start=SystemClock.elapsedRealtime()
        store.scope.launch {
            try {
                val data=store.applyWifi(body)
                val token=data.getString("token")
                require(token.matches(Regex("[a-f0-9]{64}")) && data.getInt("seconds")==120)
                profile=current.change(Band.LOW,true){it.copy(password="")}
                countdown(token,start)
            } catch (c:CancellationException){throw c}
            catch(e:Exception) {
                if(e is RouterError && e.code in listOf(400,401,403,404,409,415)) {
                    problem=e.hint
                    if(e.code==409 || e.code==401) profile=current.copy(editable=false)
                } else {
                    profile=current.snapshot()
                    countdown(null,start)
                    problem="Ответ потерян. Изменения без подтверждения отменятся автоматически."
                }
            } finally { applying=false }
        }
    }
    fun confirm() {
        if(!canConfirm)return
        val token=receipt ?: return
        applying=true
        store.scope.launch {
            try {
                if(!store.confirmWifi(token)) error("confirm")
                finish("Настройки Wi-Fi сохранены")
            } catch (c:CancellationException){throw c}
            catch(e:Exception){
                if(e is RouterError && e.code in listOf(410,409)) finish(e.hint)
                else {
                    if(e is RouterError && e.code==401) store.retry()
                    problem=(e as? RouterError)?.hint ?: "Нет связи. Подключитесь к домашней сети и повторите."
                }
            } finally {applying=false}
        }
    }
}
