package pw.idrug.connections.engine

/** Small JNI boundary for YAML import and supported Android fd network binding. */
object NativeBridge {
    init {
        System.loadLibrary("idrug")
    }

    /** Parse bounded YAML content and return its JSON representation. */
    @JvmStatic
    external fun nativeParseYaml(yamlContent: String): String?

    /** Optional explicit-network binding for specialized probes; Xray ProtectFd does not depend on it. */
    @JvmStatic
    external fun nativeBindSocket(networkHandle: Long, fd: Int): Boolean
}
