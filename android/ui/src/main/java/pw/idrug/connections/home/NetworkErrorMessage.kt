package pw.idrug.connections.home

import java.net.UnknownHostException
import pw.idrug.connections.R

/** DNS failure is not by itself proof that the device is offline. */
internal fun networkErrorMessage(failure: Throwable, physicalNetworkAvailable: Boolean?): Int? {
    var current: Throwable? = failure
    repeat(20) {
        val error = current ?: return null
        if (error is UnknownHostException ||
            error.message?.contains("unable to resolve host", ignoreCase = true) == true) {
            return if (physicalNetworkAvailable == false) R.string.error_network_offline
            else R.string.error_server_unreachable
        }
        current = error.cause
    }
    return null
}
