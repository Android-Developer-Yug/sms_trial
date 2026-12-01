# VaniBlast Pro — Build & Release Guide

## 0. Before the first release (one-time)

| Item | Where | Notes |
|---|---|---|
| App ID | `android/app/build.gradle.kts` → `applicationId` | Replace `com.example.sms_trial` (Play rejects `com.example.*`). Cannot change after publishing. |
| Bundle ID | Xcode → Runner → Signing & Capabilities | Replace `com.example.smsTrial`. |
| App icon | `assets/logo.png` (1024×1024) | `dart run flutter_launcher_icons` |
| Version | `pubspec.yaml` → `version: 1.0.0+1` | `+N` = versionCode / CFBundleVersion, must increase every upload. |

```bash
flutter clean
flutter pub get
flutter analyze
```

---

## 1. Android (APK / AAB)

### 1.1 Create the upload keystore (once, keep it safe — losing it = losing the app)
```bash
keytool -genkey -v -keystore C:/keys/vaniblast-release.jks -keyalg RSA -keysize 2048 -validity 10000 -alias vaniblast
```

### 1.2 `android/key.properties` (add to `.gitignore`)
```properties
storePassword=YOUR_STORE_PASSWORD
keyPassword=YOUR_KEY_PASSWORD
keyAlias=vaniblast
storeFile=C:/keys/vaniblast-release.jks
```
`build.gradle.kts` picks this up automatically. Without it, release builds are signed with the **debug** key (fine for testing, never ship that).

### 1.3 Build
```bash
# Sideload / MDM / enterprise distribution (one APK per CPU ABI = smaller files)
flutter build apk --release --split-per-abi
#  → build/app/outputs/flutter-apk/app-arm64-v8a-release.apk (modern phones)

# Google Play
flutter build appbundle --release
#  → build/app/outputs/bundle/release/app-release.aab
```
R8 shrinking is on (`isMinifyEnabled = true`); rules live in `android/app/proguard-rules.pro`.

### 1.4 ⚠ Google Play SMS policy (read before uploading)
`SEND_SMS` is a **restricted permission** on Google Play. Only apps set as the user's *default SMS handler*, or apps with an approved exception, may declare it; bulk-messaging tools generally do **not** qualify, and the upload will be rejected or removed.

Realistic distribution options:
1. **Enterprise / MDM / direct APK** (most common for this kind of tool). Users enable "Install unknown apps".
2. **Play Store build without SIM SMS.** Remove `SEND_SMS` from the manifest for that flavor and ship only Gateway + WhatsApp modes.

### 1.5 Runtime notes for operators
- After about 30 SMS in 30 minutes, Android shows *"VaniBlast Pro is sending a large number of messages"*. Choose **Always allow**. Otherwise sends fail with "Limit exceeded" and show up under *Retry failed*.
- Carriers throttle or block SIMs that send bulk P2P SMS. In India, **commercial/promotional** traffic must go through a **TRAI DLT-registered** sender ID and template, so use **Gateway** mode with your DLT provider for that.
- Keep the screen on and the app in the foreground during a SIM campaign. The send loop runs in the Flutter UI isolate, not a foreground service.

---

## 2. iOS (IPA → TestFlight / App Store)

Requires a Mac with Xcode 15+ and an Apple Developer account ($99/yr).

### 2.1 Prepare
```bash
flutter pub get
cd ios && pod install && cd ..
open ios/Runner.xcworkspace
```
In Xcode → **Runner** target:
- *Signing & Capabilities*: select your Team, set the Bundle Identifier, keep "Automatically manage signing".
- *General*: Display Name **VaniBlast Pro**, minimum deployment iOS 13.0 (or higher).

### 2.2 Build
```bash
flutter build ipa --release
#  → build/ios/ipa/*.ipa  and build/ios/archive/Runner.xcarchive
```
Upload with any of:
- **Transporter** app (drag the `.ipa`)
- `xcrun altool --upload-app --type ios -f build/ios/ipa/*.ipa --apiKey KEY_ID --apiIssuer ISSUER_ID`
- Xcode → *Window › Organizer* → select archive → *Distribute App* → App Store Connect

Then in App Store Connect → TestFlight, add testers. `ITSAppUsesNonExemptEncryption=false` is already in Info.plist, so there's no export-compliance prompt.

### 2.3 ⚠ App Store review expectations
- iOS **cannot** send SMS silently. VaniBlast opens the system composer for each contact and the user taps Send. Describe it that way in review notes.
- There is **no public API to choose SIM/line** on iOS. The app does not use private APIs (`CTXPCServiceSubscriptionContext`); that would be a 2.5.1 rejection.
- WhatsApp mode opens WhatsApp with a pre-filled message, and the user taps Send.
- Apps whose main purpose is bulk/unsolicited messaging can be rejected under guidelines 4.x/5.x. Position the app as an opt-in customer-communication tool and include the opt-out text in templates.
- For unattended high-volume sending on iOS, use **Gateway** mode (server-side SMS provider, HTTPS only).

---

## 3. Smoke-test checklist (both platforms)

1. Import a UTF-8 CSV with Hindi + Tamil + Telugu + emoji names → mapping sheet preview renders correctly.
2. Import the same sheet saved as ANSI CSV → amber warning appears.
3. Import `.xlsx` with phone column stored as number → numbers have no `.0` / `E+`.
4. Import JSON `[{"name":"…","phone":"…"}]`.
5. Template `नमस्ते {name|Customer} 🙏` → preview shows **UCS-2**, correct SMS-part count.
6. Android dual-SIM: pick SIM 2 → message arrives from SIM 2's number. Eject SIM 2 → run stops with `SIM_NOT_AVAILABLE` (no silent fallback).
7. Airplane mode mid-run → rows go **Failed** ("Radio off"); **Retry** re-sends only those.
8. WhatsApp: chat opens pre-filled → Send → return → next chat opens after the delay.
9. iOS: composer appears per contact; Cancel → row shows **Cancelled** and is included in the next Start.
