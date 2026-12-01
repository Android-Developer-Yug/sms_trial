import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/sim_info.dart';

/// Outcome of asking for the Android runtime permissions.
enum PermissionOutcome { granted, denied, permanentlyDenied }

/// Result of one Android send.
class SendOutcome {
  const SendOutcome({required this.parts, required this.confirmed, this.note});
  final int parts;

  /// False when the OS never reported back (some OEM ROMs); the message is assumed sent.
  final bool confirmed;
  final String? note;
}

/// A failed Android send. [fatal] means every further attempt will fail too
/// (no permission, no telephony, SIM removed) so the queue should stop.
class SmsSendException implements Exception {
  SmsSendException(this.code, this.message, {this.fatal = false});
  final String code;
  final String message;
  final bool fatal;
  @override
  String toString() => message;
}

/// Delivery-report callback pushed from Kotlin.
class DeliveryEvent {
  const DeliveryEvent(this.requestId, this.delivered, this.status);
  final String requestId;
  final bool delivered;
  final int status;
}

/// Bridge to native code.
///  * Android: dual-SIM discovery + direct `SmsManager` sending with sent/delivered receipts.
///  * iOS: opens the Messages composer via the `sms:` scheme (Apple forbids silent sending).
class SmsService {
  SmsService() {
    if (isAndroid) _channel.setMethodCallHandler(_onNativeCall);
  }

  static const MethodChannel _channel = MethodChannel('com.vaniblast.pro/messaging');

  final StreamController<DeliveryEvent> _deliveries = StreamController<DeliveryEvent>.broadcast();

  /// Delivery reports (Android only).
  Stream<DeliveryEvent> get deliveryReports => _deliveries.stream;

  bool get isAndroid => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  /// True everywhere except Android (iOS and web): the user confirms each message in Messages.
  bool get isAssisted => !isAndroid;

  bool get isIOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  Future<dynamic> _onNativeCall(MethodCall call) async {
    if (call.method == 'onSmsDelivered') {
      final a = Map<dynamic, dynamic>.from(call.arguments as Map);
      _deliveries.add(DeliveryEvent(
        a['requestId'] as String,
        a['delivered'] as bool? ?? false,
        (a['status'] as num?)?.toInt() ?? 0,
      ));
    }
    return null;
  }

  void dispose() {
    if (isAndroid) _channel.setMethodCallHandler(null);
    _deliveries.close();
  }

  // ------------------------------------------------------------------ permissions

  /// Requests SEND_SMS + READ_PHONE_STATE (runtime permissions on every Android 6+ version,
  /// including 13/14/15). File access needs no permission: the system picker is used.
  Future<PermissionOutcome> ensureAndroidPermissions() async {
    if (!isAndroid) return PermissionOutcome.granted;
    final results = await [Permission.sms, Permission.phone].request();
    if (results.values.every((s) => s.isGranted)) return PermissionOutcome.granted;
    if (results.values.any((s) => s.isPermanentlyDenied)) return PermissionOutcome.permanentlyDenied;
    return PermissionOutcome.denied;
  }

  Future<bool> openSettings() => openAppSettings();

  // ------------------------------------------------------------------ SIM discovery

  /// Active SIMs (empty on iOS, on devices without telephony, or without permission).
  Future<List<SimInfo>> getSimCards() async {
    if (!isAndroid) return const [];
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('getSimCards') ?? const [];
      return raw.map((e) => SimInfo.fromMap(Map<dynamic, dynamic>.from(e as Map))).toList();
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  // ------------------------------------------------------------------ Android sending

  /// Sends one SMS directly. Completes when the radio confirms the "sent" stage of every part.
  /// [simSlot] -1 = system default SIM.
  Future<SendOutcome> sendAndroid({
    required String requestId,
    required String phone,
    required String message,
    required int simSlot,
    int? subscriptionId,
    bool deliveryReport = true,
  }) async {
    try {
      final res = await _channel.invokeMethod<Map<dynamic, dynamic>>('sendSms', {
        'requestId': requestId,
        'phone': phone,
        'message': message,
        'simSlot': simSlot,
        'subscriptionId': subscriptionId,
        'deliveryReport': deliveryReport,
        'timeoutMs': 60000,
      });
      final status = res?['status'] as String? ?? 'sent';
      final parts = (res?['parts'] as num?)?.toInt() ?? 1;
      if (status == 'unconfirmed') {
        return SendOutcome(parts: parts, confirmed: false, note: 'No radio confirmation received (assumed sent)');
      }
      return SendOutcome(parts: parts, confirmed: true);
    } on PlatformException catch (e) {
      const fatalCodes = {'PERMISSION_DENIED', 'NO_TELEPHONY', 'SIM_NOT_AVAILABLE', 'ACTIVITY_DESTROYED'};
      throw SmsSendException(e.code, e.message ?? 'SMS failed (${e.code})', fatal: fatalCodes.contains(e.code));
    } on MissingPluginException {
      throw SmsSendException('NO_NATIVE', 'Native SMS bridge is unavailable on this platform.', fatal: true);
    }
  }

  // ------------------------------------------------------------------ iOS fallback

  /// Opens the Messages composer pre-filled with [phone] and [body]. The user must tap Send.
  /// Returns false when Messages could not be opened (e.g. iPad without iMessage, simulator).
  Future<bool> openIosComposer({required String phone, required String body}) async {
    // iOS expects "sms:<number>&body=<text>" (note '&', unlike Android's '?').
    final uri = Uri.parse('sms:$phone&body=${Uri.encodeComponent(body)}');
    try {
      // On the web '_self' navigates the current tab to sms:, which opens Messages on iOS
      // and keeps this page alive (a new tab would be blocked by Safari).
      return await launchUrl(uri, mode: LaunchMode.externalApplication, webOnlyWindowName: '_self');
    } on PlatformException {
      return false;
    }
  }
}
