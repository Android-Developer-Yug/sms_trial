# VaniBlast Pro (sms_trial) - Build, Test & Release Guide

Dynamic bulk SMS from CSV / Excel / PDF / DOCX / TXT.
Android: direct dual-SIM sending with delivery reports. iOS: assisted one-tap-per-message queue.

## 1. Project layout

```
lib/
  main.dart                          Material 3 app, light/dark
  models/   sms_recipient.dart       status enum + queue item
            sim_info.dart            SIM 1 / SIM 2 descriptor
  utils/    phone_utils.dart         normalise / validate / RegEx extraction
            template_utils.dart      {Variable} rendering, GSM-7/Unicode part counter
  services/ file_parser_service.dart CSV, XLSX, PDF, DOCX, TXT (runs in an isolate)
            sms_service.dart         MethodChannel bridge (Android) + sms: launcher (iOS)
            sending_controller.dart  queue, throttle, pause/resume/cancel, delivery receipts
            report_export_service.dart  CSV / XLSX report + share sheet
  screens/  home_screen.dart         import, mapping, composer, SIM picker
            sending_report_screen.dart  live progress, filters, export
android/app/src/main/kotlin/.../MainActivity.kt   SubscriptionManager + SmsManager + receipts
android/app/src/main/AndroidManifest.xml
ios/Runner/Info.plist
```

## 2. First-time setup

```bash
cd sms_trial
flutter doctor
flutter pub get
flutter analyze
flutter test
```

Before the first store upload change the IDs (they cannot change after publishing):
- Android: `applicationId` and `namespace` in `android/app/build.gradle.kts` (+ the `package` line and folder of `MainActivity.kt`). Play rejects `com.example.*`.
- iOS: Bundle Identifier in Xcode > Runner > Signing & Capabilities.
- Version: `pubspec.yaml` `version: 1.0.0+1` (the `+N` must increase on every upload).

## 3. Run & test

```bash
flutter devices
flutter run -d <android-device-id>      # real phone with SIM(s); emulators cannot send SMS
flutter run -d <ios-device-id>          # real iPhone; the simulator has no Messages app
```

Test data: a CSV such as

```csv
Name,Phone,Amount
Rahul,9876543210,500
Asha,+91 91234 56780,1200
Bad,12345,10
```
Message: `Hello {Name}, your due amount is Rs.{Amount}`.

Smoke test: pick file > check column guess and preview > tap `{Name}` chip > choose SIM > Send (2-3 numbers you own) > watch Sent / Delivered > Pause / Resume / Cancel > Export CSV and XLSX.

## 4. Android release

### 4.1 Keystore (once; losing it means losing the ability to update the app)
```bash
keytool -genkey -v -keystore C:/keys/vaniblast-release.jks -keyalg RSA -keysize 2048 -validity 10000 -alias vaniblast
```

### 4.2 `android/key.properties` (never commit)
```properties
storePassword=YOUR_STORE_PASSWORD
keyPassword=YOUR_KEY_PASSWORD
keyAlias=vaniblast
storeFile=C:/keys/vaniblast-release.jks
```
`build.gradle.kts` reads it automatically. Without it, release builds use the debug key (testing only).

### 4.3 Build
```bash
flutter clean && flutter pub get
flutter build apk --release --split-per-abi   # sideload / MDM -> build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
flutter build apk --release                   # one fat APK
flutter build appbundle --release             # Play Store -> build/app/outputs/bundle/release/app-release.aab
```

### 4.4 Google Play SMS policy (read before uploading)
`SEND_SMS` is a **restricted permission**. Play only allows it for apps that are the user's **default SMS handler**, plus a short list of exceptions. A bulk sender that is *not* a default SMS app generally does **not** qualify, so a Play upload with `SEND_SMS` will usually be rejected.

Options:
1. **Distribute outside Play** (direct APK, MDM, internal enterprise portal, F-Droid style). Works fully; this is the intended path for this app.
2. **Play build without SMS sending**: remove `SEND_SMS` / `READ_PHONE_STATE` from the manifest in a separate flavor and use the iOS-style assisted flow (`sms:` intent) there.
3. If you believe you qualify for an exception, submit the **Permissions Declaration Form** in Play Console with a demo video. Approval is not guaranteed.

Also: the app must work when permission is denied (it does: it shows a dialog and never crashes), declare a privacy policy URL, and complete the Data safety form (the app collects nothing and has no INTERNET permission in release).

### 4.5 Android behaviour to know
- Android 13/14/15: SEND_SMS and READ_PHONE_STATE are runtime permissions and are requested in-app. File import uses the system picker, so no storage permission is needed on any Android version.
- After ~30 messages in a short period Android shows "This app is sending a large number of messages". Tell the operator to choose **Always allow**; otherwise the remaining messages fail with "Limit exceeded".
- Keep the app in the foreground while sending (there is no foreground service). Use the delay slider (2-5 s default) to stay under carrier limits.
- Carriers throttle or block SIMs used for bulk P2P SMS. In India, promotional/commercial traffic must go through a TRAI DLT-registered sender and template, which a SIM cannot provide.
- Delivered status depends on the carrier returning status reports; some never do, so the message simply stays "Sent".

## 5. iOS release (requires a Mac with Xcode)

```bash
flutter clean && flutter pub get
cd ios && pod install --repo-update && cd ..
open ios/Runner.xcworkspace      # set Team + Bundle Identifier under Signing & Capabilities
flutter build ipa --release      # -> build/ios/ipa/*.ipa
```
Upload with Transporter or `xcrun altool --upload-app -f build/ios/ipa/*.ipa -t ios -u APPLE_ID -p APP_SPECIFIC_PASSWORD`, then test in TestFlight.

App Store notes:
- Apple does not let apps send SMS silently or choose a SIM. The app opens Messages per recipient and the user taps Send; status is "confirmed by user". The UI explains this.
- Describe the app honestly in review notes: "Opens the system Messages composer pre-filled; user sends each message."
- `Info.plist` already contains `LSApplicationQueriesSchemes` (`sms`), a photo-library purpose string required by file_picker (ITMS-90683) and `ITSAppUsesNonExemptEncryption=false`.
- No SMS-sending permission exists on iOS, so there is nothing to declare.

## 6. Known limitations

- Legacy binary `.xls` (Excel 97-2003) cannot be read by the pure-Dart Excel library. The app tells the user to re-save as `.xlsx` or `.csv`. (`.xls` files that are really CSV/text exports do open.)
- Scanned (image-only) PDFs contain no text, so no numbers are found.
- iOS cannot report delivery; Android reports Sent via the radio callback and Delivered via status reports.
