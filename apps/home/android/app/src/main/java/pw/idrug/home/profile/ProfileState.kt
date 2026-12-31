package pw.idrug.home

data class AccountUiState(
    val playPaymentAvailable: Boolean = true,
    val paymentVisible: Boolean = false,
    val loggedIn: Boolean = false,
    val loading: Boolean = false,
    val working: Boolean = false,
    val snapshot: AccountSnapshot? = null,
    val cachedDisplayName: String? = null,
    val devices: AccountDevicesUiState = AccountDevicesUiState(),
    val error: String? = null
)

data class AccountDevicesUiState(
    val snapshot: AccountDevicesSnapshot? = null,
    val loading: Boolean = false,
    val deletingDeviceIds: Set<String> = emptySet()
)

data class PaymentOption(
    val days: Int,
    val label: String,
    val priceRub: Int
)

data class PromoQuote(
    val code: String,
    val days: Int,
    val discountRub: Int,
    val bonusDays: Int,
    val finalPriceRub: Int
)

data class AccountSnapshot(
    val userId: String?,
    val displayName: String,
    val email: String?,
    val avatarUrl: String?,
    val subscriptionStatus: String,
    val daysLeft: Int,
    val expiresAt: String?,
    val subscriptionActive: Boolean,
    val freeTrialAvailable: Boolean = false,
    val telegramLinked: Boolean,
    val telegramId: String?,
    val telegramBotUrl: String?,
    val authProvider: String?,
    val googleLinked: Boolean,
    val paymentOptions: List<PaymentOption>
)

enum class AccountDeviceState {
    ACTIVE,
    SYNCING,
    REMOVING
}

internal fun AccountDeviceState.canUnlink(): Boolean = this != AccountDeviceState.REMOVING

data class AccountDevice(
    /** Opaque backend identifier. It must never be rendered as a user-facing HWID. */
    val id: String,
    val name: String,
    val os: String?,
    val osVersion: String?,
    val model: String?,
    val firstSeenAt: String?,
    val lastUsedAt: String?,
    val state: AccountDeviceState,
    val ownerName: String?,
    val isMine: Boolean,
    val thisRouter: Boolean,
    val canDelete: Boolean
)

data class AccountDevicesSnapshot(
    val limit: Int,
    val used: Int,
    val available: Int,
    val overLimit: Boolean,
    val enforcement: String?,
    val panels: List<String>,
    val devices: List<AccountDevice>
)

internal data class FabScrollDecision(
    val visible: Boolean,
    val accumulatedDownPx: Int
)

internal fun resolveFabVisibilityAfterScroll(
    currentVisible: Boolean,
    accumulatedDownPx: Int,
    previousIndex: Int,
    previousOffset: Int,
    index: Int,
    offset: Int,
    scrollInProgress: Boolean,
    hideThresholdPx: Int
): FabScrollDecision {
    if (index == 0 && offset == 0) return FabScrollDecision(true, 0)
    if (!scrollInProgress) return FabScrollDecision(currentVisible, 0)

    val delta = when {
        index > previousIndex -> hideThresholdPx
        index < previousIndex -> -hideThresholdPx
        else -> offset - previousOffset
    }
    if (delta < 0) return FabScrollDecision(true, 0)
    if (!currentVisible || delta == 0) return FabScrollDecision(currentVisible, accumulatedDownPx)

    val nextAccumulated = (accumulatedDownPx + delta).coerceAtMost(hideThresholdPx)
    return if (nextAccumulated >= hideThresholdPx) {
        FabScrollDecision(false, 0)
    } else {
        FabScrollDecision(true, nextAccumulated)
    }
}
