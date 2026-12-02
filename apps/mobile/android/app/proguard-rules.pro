# Kiteon Mobile Android R8 / ProGuard keep rules (Apache-2.0)

# Keep app entrypoint, native QR scanner activity, and platform channels
-keep class dev.kiteon.kiteon_mobile.** { *; }

# Keep Flutter embedding & plugin registrants
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }

# Keep flutter_local_notifications scheduled/broadcast receiver reflection targets
-keep class com.dexterous.** { *; }

# Keep CameraX & ZXing QR scanner runtime classes
-keep class androidx.camera.** { *; }
-keep class com.google.zxing.** { *; }

# Flutter embedding references Play Core deferred components optionally;
# Kiteon does not bundle Google Play Core / deferred components.
-dontwarn com.google.android.play.core.**
