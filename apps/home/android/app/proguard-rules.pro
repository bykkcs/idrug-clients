# JNI uses the names of the gomobile entry points and proxy methods.
-keep class go.** { *; }
-keep class bridge.** { *; }
-keepclasseswithmembernames,includedescriptorclasses class * {
    native <methods>;
}
