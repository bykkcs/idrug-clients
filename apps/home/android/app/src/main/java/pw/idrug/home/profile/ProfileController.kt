package pw.idrug.home

import android.content.Intent
import androidx.core.net.toUri
import android.os.SystemClock
import androidx.appcompat.app.AppCompatActivity
import androidx.browser.auth.AuthTabIntent
import androidx.compose.runtime.*
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.*
import org.json.JSONObject
import java.io.IOException
import java.net.URI

/** No router owner key, subscription URL, login token or raw JSON is put into Compose saved state. */
internal fun AccountApi.Profile.view(): AccountSnapshot = AccountSnapshot(
    null, name, email.ifBlank { null },
    avatar.takeIf { value ->
        runCatching {
            val url = URI(value)
            url.scheme == "https" && url.rawUserInfo == null && url.port in setOf(-1, 443) &&
                (url.host == "idrug.pw" || url.host?.endsWith(".googleusercontent.com") == true)
        }.getOrDefault(false)
    },
    status, days, expires.ifBlank { null }, ready, freeAvailable,
    telegramLinked, telegramId.takeIf { telegramLinked && it.matches(Regex("[0-9]{1,20}")) },
    null, null, googleLinked, offers.map { PaymentOption(it.days(), it.label(), it.rubles()) }
)

private val hwSuffix = Regex(" / Home [A-Za-z0-9_-]{12}$")
internal fun AccountApi.Devices.view(router: RouterBinding?) = AccountDevicesSnapshot(
    limit, used, available, used > limit && limit > 0, null, emptyList(),
    slots.mapIndexed { index, row ->
        fun value(key: String) = AccountApi.text(row, key).takeIf { it.isNotBlank() }
        val state = when (value("state")) {
            "active" -> AccountDeviceState.ACTIVE
            "removing" -> AccountDeviceState.REMOVING
            else -> AccountDeviceState.SYNCING
        }
        val local = router?.sameRouter(row) == true
        val model = value("model")?.replace(hwSuffix, "")
        val title = if (local) "Этот роутер" else value("name")?.replace(hwSuffix, "")?.takeIf { it.isNotBlank() } ?: model ?: "Устройство"
        AccountDevice(value("id") ?: "readonly-$index", title, value("os"),
            value("os_version"), model, value("first_seen_at"), value("last_used_at"), state, value("owner_name"),
            personal || row.optBoolean("is_mine"), local, AccountApi.removable(this, row))
    }
)

internal data class RouterAccess(
    val router: RouterBinding,
    val installed: Boolean,
    val compatible: Boolean,
    val activate: suspend (RouterBinding, String, String, Boolean) -> Unit
)

internal data class BindingLine(val title: String, val hint: String, val action: String? = null, val linked: Boolean = false)

internal fun bindingLine(
    access: RouterAccess, profile: AccountApi.Profile, devices: AccountApi.Devices?
): BindingLine {
    val title = access.router.model()
    val slots = devices ?: return BindingLine(title, "Обновите список устройств, чтобы проверить привязку.")
    val record = slots.slots.firstOrNull(access.router::sameRouter)
    if (record != null && !access.router.matches(record))
        return BindingLine(title, if (record.optString("state") == "removing") "Отвязка ещё не завершена" else "Проверяем привязку…")
    val linked = record != null
    val error = when {
        !access.compatible -> "Для подключения обновите пакет на роутере"
        !profile.ready -> if (linked) "Привязан · нет активной подписки" else "Для подключения нужна активная подписка"
        profile.free -> "Для подключения роутера нужна полная подписка"
        profile.subscriptionUrl().isEmpty() -> "Ключ пока недоступен. Обновите данные позже."
        !linked && slots.available <= 0 -> "Все места в подписке заняты"
        else -> null
    }
    if (error != null) return BindingLine(title, error)
    return BindingLine(title, when {
        linked && access.installed -> "Привязан к этой подписке"
        linked -> "Место в подписке уже занято этим роутером"
        access.installed -> "На роутере установлен другой ключ"
        else -> "Роутер займёт одно место в подписке"
    }, when {
        access.installed -> "Заменить ключ"
        linked -> "Установить ключ"
        else -> "Привязать роутер"
    }, linked)
}

internal class ProfileController(
    private val host: AppCompatActivity,
    private val notice: (String) -> Unit,
    private val api: AccountApi = AccountApi()
) {
    private val launcher = AuthTabIntent.registerActivityResultLauncher(host) { }
    var ui by mutableStateOf(AccountUiState())
        private set
    var signingIn by mutableStateOf(false)
        private set
    var remember by mutableStateOf(AccountSession.saved(host))
        private set
    private var login: AccountLogin? = null
    private var io: Job? = null
    private var retry: Job? = null
    private var identity = AccountSession.generation()
    private var paid = false
    private var returned = false
    private var checkedAt = 0L
    private var profile by mutableStateOf<AccountApi.Profile?>(null)
    private var devices by mutableStateOf<AccountApi.Devices?>(null)
    private var currentRouter: RouterBinding? = null
    private var quote: AccountApi.Quote? = null
    private var loginAttempt = 0
    private val scope get() = host.lifecycleScope
    val busy get() = signingIn || ui.working

    fun identify(router: RouterBinding?) {
        currentRouter = router
        ui = ui.copy(devices = ui.devices.copy(snapshot = devices?.view(router)))
    }
    data class Order(val offer: AccountApi.Offer, val promo: AccountApi.Quote?, val account: Long) {
        val amount get() = promo?.rubles() ?: offer.rubles()
    }

    fun preparePayment(days: Int, code: String): Order? {
        if (busy) return null
        val offer = profile?.offers?.singleOrNull { it.days() == days } ?: return null
        val applied = quote?.takeIf { it.offer() == offer && it.code().equals(code, true) }
        if (code.isNotBlank() && applied == null) {
            notice("Проверьте промокод ещё раз.")
            return null
        }
        return Order(offer, applied, identity)
    }

    fun binding(access: RouterAccess?): BindingLine? {
        return bindingLine(access ?: return null, profile ?: return null, devices)
    }

    fun entered(access: RouterAccess?, recheck: Boolean = false) {
        currentRouter = access?.router
        if (identity != AccountSession.generation()) reset()
        if (busy) return
        val saved = AccountSession.saved(host)
        remember = saved
        if (AccountSession.current() == null && !saved) { reset(); return }
        if (!recheck || returned || checkedAt == 0L || SystemClock.elapsedRealtime() - checkedAt >= 30_000L) {
            val checking = paid
            returned = false
            paid = false
            load(afterCheckout = checking)
        } else {
            ui = ui.copy(devices = ui.devices.copy(snapshot = devices?.view(currentRouter)))
        }
    }

    private fun reset() {
        identity = AccountSession.generation()
        checkedAt = 0L
        ui = AccountUiState()
        profile = null
        devices = null
        quote = null
        paid = false
        remember = false
        retry?.cancel()
    }

    fun logout() {
        if (ui.working) return
        cancelLogin()
        io?.cancel()
        AccountSession.clear(host)
        reset()
    }

    fun persist(value: Boolean) {
        if (busy || (value && !HomeLock.enabled(host))) return
        val token = AccountSession.current() ?: return
        run {
            val generation = identity
            val stored = withContext(Dispatchers.IO) { AccountSession.store(host, token, value, generation) }
            remember = AccountSession.saved(host)
            if (!stored) notice("Не удалось сохранить вход на телефоне.")
        }
    }

    fun cancelLogin() {
        loginAttempt++
        signingIn = false
        login?.close()
        login = null
    }

    fun signIn() {
        if (ui.loggedIn) { external(AccountApi.PROFILE); return }
        if (busy) return
        signingIn = true
        val attempt = ++loginAttempt
        val session = identity
        io = scope.launch {
            var flow: AccountLogin? = null
            try {
                withContext(Dispatchers.IO) { flow = AccountLogin() }
                val challenge = checkNotNull(flow)
                if (attempt != loginAttempt || !foreground() || identity != session) return@launch
                login = challenge
                if (!challenge.open(host, launcher, challenge.browserUrl())) {
                    notice("Для входа нужен браузер.")
                    return@launch
                }
                val token = withContext(Dispatchers.IO) { challenge.await() }
                if (attempt == loginAttempt && session == AccountSession.generation()) {
                    signingIn = false
                    load(token)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                if (attempt == loginAttempt) notice("Вход не завершён. Попробуйте ещё раз.")
            } finally {
                flow?.close()
                if (attempt == loginAttempt) { signingIn = false; login = null }
            }
        }
    }

    fun resumeLogin() {
        val flow = login ?: return
        if (!flow.open(host, launcher, flow.browserUrl())) cancelLogin()
    }

    fun refresh() { if (!busy) load() }

    private fun load(loginToken: String? = null, afterCheckout: Boolean = false) {
        if (busy) return
        retry?.cancel()
        val known = loginToken != null || AccountSession.current() != null || AccountSession.saved(host)
        if (!known) { reset(); return }
        ui = ui.copy(loggedIn = true, loading = true, error = null, devices = ui.devices.copy(loading = true))
        run(failure = "Нет ответа от iDrug. Проверьте подключение и повторите попытку.") {
            val generation = identity
            val token = loginToken ?: withContext(Dispatchers.IO) { AccountSession.restore(host) }
            if (token == null) { reset(); return@run }
            val me = withContext(Dispatchers.IO) { api.profile(token) }
            val fresh = me.sessionToken(token)
            val keep = remember && HomeLock.enabled(host)
            val stored = withContext(Dispatchers.IO) { AccountSession.store(host, fresh, keep, generation) }
            if (generation != AccountSession.generation()) { reset(); return@run }
            remember = keep && stored
            if (keep && !stored) notice("Сеанс действует до закрытия приложения.")
            profile = me
            quote = quote?.takeIf { loginToken == null && it.offer() in me.offers }
            checkedAt = SystemClock.elapsedRealtime()
            ui = ui.copy(loggedIn = true, loading = false, snapshot = me.view(), paymentVisible = true)
            devices = try {
                withContext(Dispatchers.IO) { api.devices(fresh) }
            } catch (cancel: CancellationException) { throw cancel }
              catch (e: AccountApi.Expired) { throw e }
              catch (_: Exception) { null }
            if (generation != AccountSession.generation()) { reset(); return@run }
            ui = ui.copy(devices = AccountDevicesUiState(snapshot = devices?.view(currentRouter)))
            if (me.provisioning || afterCheckout) {
                retry = scope.launch {
                    delay(if (afterCheckout) 8_000 else 15_000)
                    if (foreground() && generation == AccountSession.generation() && visible) refresh()
                }
            }
        }
    }

    var visible = false
    private fun foreground() = !host.isFinishing && !host.isDestroyed && host.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)

    private fun run(failure: String = "Не удалось выполнить действие. Обновите данные.", block: suspend () -> Unit) {
        if (busy) return
        ui = ui.copy(working = true, error = null)
        io = scope.launch {
            try {
                block()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: AccountApi.Expired) {
                if (identity == AccountSession.generation()) AccountSession.clear(host)
                reset()
                notice("Сеанс истёк. Войдите снова.")
            } catch (e: Exception) {
                val detail = when (e) {
                    is AccountActivity.ConnectionError, is ConnectionProfile.Unsupported, is RouterBinding.DeliveryError ->
                        e.message ?: failure
                    else -> failure
                }
                if (profile == null && AccountSession.current() == null && !AccountSession.saved(host)) {
                    reset()
                    notice(detail)
                } else {
                    ui = ui.copy(error = detail)
                    if (ui.devices.deletingDeviceIds.isNotEmpty()) notice(detail)
                }
            } finally {
                if (identity != AccountSession.generation()) reset()
                ui = ui.copy(loading = false, working = false, devices = ui.devices.copy(loading = false, deletingDeviceIds = emptySet()))
            }
        }
    }

    private fun token(): String {
        if (identity != AccountSession.generation()) throw AccountApi.Expired()
        return AccountSession.current() ?: throw AccountApi.Expired()
    }

    fun unlink(id: String) {
        if (busy) return
        val list = devices ?: return
        val slot = list.slots.singleOrNull { it.optString("id") == id && AccountApi.removable(list, it) } ?: return
        ui = ui.copy(devices = ui.devices.copy(deletingDeviceIds = setOf(id)))
        run("Не удалось подтвердить отвязку. Обновите список перед повтором.") {
            val jwt = token()
            val complete = try { withContext(Dispatchers.IO) { api.unlink(jwt, list, slot) } }
                finally { devices = null; ui = ui.copy(devices = ui.devices.copy(snapshot = null, loading = true)) }
            devices = withContext(Dispatchers.IO) { api.devices(jwt) }
            ui = ui.copy(devices = AccountDevicesUiState(devices?.view(currentRouter)))
            notice(if (complete) "Устройство отвязано." else "Отвязка началась. Обновите список через минуту.")
        }
    }

    suspend fun validatePromo(days: Int, code: String): PromoQuote {
        val option = profile?.offers?.singleOrNull { it.days() == days } ?: error("Обновите тарифы.")
        val jwt = token()
        val checked = try { withContext(Dispatchers.IO) { api.promo(jwt, option, code) } }
            catch (cancel: CancellationException) { throw cancel }
            catch (_: Exception) { error("Проверьте промокод и повторите попытку.") }
        if (jwt != AccountSession.current() || profile?.offers?.contains(option) != true) error("Обновите данные аккаунта.")
        quote = checked
        return PromoQuote(checked.code(), days, option.rubles() - checked.rubles(), checked.bonus(), checked.rubles())
    }

    fun pay(order: Order) {
        if (busy) return
        val option = order.offer
        val promo = order.promo
        if (identity != order.account || profile?.offers?.contains(option) != true ||
            (promo != null && promo != quote)) {
            notice("Условия изменились. Проверьте сумму ещё раз.")
            return
        }
        run("Не удалось открыть оплату. Проверьте состояние подписки.") {
            val jwt = token()
            val url = withContext(Dispatchers.IO) { api.checkout(jwt, option, promo) }
            if (jwt == token() && AccountApi.provider(url)) paid = external(url)
        }
    }

    fun free() {
        if (profile?.freeAvailable != true) return
        run("Не удалось активировать тариф Free. Обновите данные.") {
            val jwt = token()
            withContext(Dispatchers.IO) { api.claimFree(jwt) }
            scope.launch { yield(); refresh() }
        }
    }

    fun telegram() { external(profile?.telegramLink?.ifBlank { null } ?: AccountApi.PROFILE) }
    private fun external(url: String): Boolean {
        if (!foreground()) return false
        return try {
            host.startActivity(Intent(Intent.ACTION_VIEW, url.toUri()).addCategory(Intent.CATEGORY_BROWSABLE))
            returned = true
            true
        } catch (_: Exception) { notice("Не удалось открыть ссылку."); false }
    }

    fun connect(access: RouterAccess, confirmed: BindingLine) {
        if (binding(access) != confirmed || confirmed.action == null) return
        val url = profile?.subscriptionUrl()?.takeIf(RouterBinding::allowed) ?: return
        run("Не удалось подтвердить подключение. Проверьте домашний Wi-Fi и состояние VPN.") {
            access.activate(access.router, url, token(), access.installed)
            notice("Роутер подтвердил подключение iDrug.")
            scope.launch { yield(); refresh() }
        }
    }

    fun close() { cancelLogin(); io?.cancel(); retry?.cancel(); launcher.unregister() }
}
