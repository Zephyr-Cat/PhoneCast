# Keep OkHttp and Okio runtime classes
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn javax.annotation.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**

# Keep WebRTC and Chromium jni_zero classes & native JNI entry points
-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod
-keep class org.webrtc.** { *; }
-keep class org.jni_zero.** { *; }
-keepclassmembers class * {
    @org.webrtc.CalledByNative <methods>;
    @org.webrtc.CalledByNativeUnchecked <methods>;
    @org.jni_zero.CalledByNative <methods>;
    @org.jni_zero.CalledByNativeUnchecked <methods>;
    @org.jni_zero.AccessedByNative <fields>;
}
-dontwarn org.webrtc.**
-dontwarn org.jni_zero.**
