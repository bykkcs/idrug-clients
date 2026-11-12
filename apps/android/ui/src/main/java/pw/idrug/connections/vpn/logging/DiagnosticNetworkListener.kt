package pw.idrug.connections.vpn.logging

import java.io.IOException
import okhttp3.Call
import okhttp3.EventListener
import okhttp3.Response

/** Per-call listener is allocated only while the user has enabled diagnostics. */
internal class DiagnosticNetworkListener : EventListener() {
    override fun connectFailed(
        call: Call,
        inetSocketAddress: java.net.InetSocketAddress,
        proxy: java.net.Proxy,
        protocol: okhttp3.Protocol?,
        ioe: IOException
    ) {
        DiagnosticJournal.record(DiagnosticEventCode.NETWORK_CONNECT_FAILURE, DiagnosticSeverity.ERROR, ioe)
    }

    override fun callFailed(call: Call, ioe: IOException) {
        DiagnosticJournal.record(DiagnosticEventCode.NETWORK_CALL_FAILURE, DiagnosticSeverity.ERROR, ioe)
    }

    override fun responseHeadersEnd(call: Call, response: Response) {
        when (response.code) {
            in 400..499 -> DiagnosticJournal.record(DiagnosticEventCode.HTTP_CLIENT_ERROR, DiagnosticSeverity.WARNING)
            in 500..599 -> DiagnosticJournal.record(DiagnosticEventCode.HTTP_SERVER_ERROR, DiagnosticSeverity.ERROR)
        }
    }

    companion object Factory : EventListener.Factory {
        override fun create(call: Call): EventListener =
            if (IDrugDiagnostics.isEnabled()) DiagnosticNetworkListener() else NONE
    }
}
