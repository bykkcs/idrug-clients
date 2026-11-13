-dontwarn org.bouncycastle.**
-dontwarn org.conscrypt.**
-dontwarn org.openjsse.**
-dontnote org.bouncycastle.**
-dontnote org.conscrypt.**
-dontnote org.openjsse.**
# Keep JNI bridge method signatures for native VPN stack.
-keep class pw.idrug.connections.engine.NativeBridge {
    *;
}

# HEV resolves and registers this exact class name from JNI_OnLoad.
-keep class hev.htproxy.TProxyService {
    *;
}

# amneziawg-go exports JNI entry points for this exact Java class name.
-keep class org.amnezia.awg.GoBackend {
    *;
}

# Optional OEM WindowManager extensions are loaded reflectively by AndroidX.
# They exist only on devices whose system image exposes the matching API.
-dontwarn androidx.window.extensions.**
-dontwarn androidx.window.sidecar.**
