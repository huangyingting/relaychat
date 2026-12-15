# RelayChat Android R8 / ProGuard keep rules (Issue #40)

# Keep RelayChat native plugins, services, receivers, and platform channel entrypoints
-keep class io.relaychat.app.** { *; }

# Keep Flutter embedding and plugin registration
-keep class io.flutter.** { *; }
-keep class * extends io.flutter.embedding.android.FlutterActivity { *; }
-keep class * extends io.flutter.app.FlutterApplication { *; }

# Keep WebRTC & LiveKit JNI callbacks
-keep class org.webrtc.** { *; }
-keep class com.cloudwebrtc.webrtc.** { *; }
-keep class io.livekit.** { *; }

# Keep ZXing QR encoder/decoder classes
-keep class com.google.zxing.** { *; }

# Keep Kotlin metadata & coroutines used by plugins
-keepattributes Signature,InnerClasses,EnclosingMethod,RuntimeVisibleAnnotations
-dontwarn org.webrtc.**
-dontwarn io.livekit.**
-dontwarn javax.annotation.**
        # Keep Sentry native crash reporting classes when opted in (#47)
-keep class io.sentry.** { *; }
-dontwarn io.sentry.**

# Google-free build: Flutter's optional Play Store deferred component hooks are unused.
-dontwarn com.google.android.play.core.**
