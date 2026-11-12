package pw.idrug.connections.connection

import org.junit.Assert.*
import org.junit.Test

class FailoverCommandGuardTest {
    private fun accepts(enabled: Boolean = true, sameService: Boolean = true,
        controller: Long = 10, preferences: Long = 20, request: Long? = 30) =
        FailoverCommandGuard.accepts(enabled, sameService, 10, controller, 20, preferences, 30, request)

    @Test fun currentProbeMayAct() { assertTrue(accepts()) }
    @Test fun manualConnectOrStopInvalidatesResult() { assertFalse(accepts(controller = 11)) }
    @Test fun notificationStopInvalidatesResultWithoutControllerChange() { assertFalse(accepts(request = null)) }
    @Test fun serviceCommandInvalidatesResult() { assertFalse(accepts(request = 31)) }
    @Test fun restartedServiceCannotReuseAnOldResult() { assertFalse(accepts(sameService = false)) }
    @Test fun disablingSettingInvalidatesResult() { assertFalse(accepts(enabled = false)) }
    @Test fun changingReserveListInvalidatesResult() { assertFalse(accepts(preferences = 21)) }
}
