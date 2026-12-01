# VaniBlast Pro – R8 rules
# Keep the Flutter-facing Activity (MethodChannel handler lives here).
-keep class com.example.sms_trial.MainActivity { *; }

# Flutter embedding references Play Core deferred components; we don't use them.
-dontwarn com.google.android.play.core.**
