import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../models/sim_info.dart';
import '../models/sms_recipient.dart';
import 'sms_service.dart';

/// Drives the send queue and exposes live state to the UI.
///
///  * Android: fully automatic loop with random throttle delay, pause/resume/cancel.
///  * iOS: assisted queue - the user opens Messages per recipient and confirms.
class SendingController extends ChangeNotifier {
  SendingController({
    required this.recipients,
    required this.sms,
    required this.sim,
    required this.minDelaySeconds,
    required this.maxDelaySeconds,
  }) {
    _deliverySub = sms.deliveryReports.listen(_onDelivery);
    _byId = {for (final r in recipients) r.id: r};
  }

  final List<SmsRecipient> recipients;
  final SmsService sms;

  /// Selected SIM (null = system default / iOS).
  final SimInfo? sim;
  final int minDelaySeconds;
  final int maxDelaySeconds;

  late final Map<String, SmsRecipient> _byId;
  StreamSubscription<DeliveryEvent>? _deliverySub;
  final Random _random = Random();

  bool _running = false;
  bool _paused = false;
  bool _cancelled = false;
  bool _disposed = false;
  Completer<void>? _resumeSignal;

  /// Set when the queue stopped because of an unrecoverable error.
  String? abortReason;

  bool get running => _running;
  bool get paused => _paused;
  bool get cancelled => _cancelled;

  // ------------------------------------------------------------------ counts

  int _count(bool Function(SmsRecipient) test) => recipients.where(test).length;
  int get total => recipients.length;
  int get pendingCount => _count((r) => r.status == SmsStatus.pending || r.status == SmsStatus.sending);
  int get sentCount => _count((r) => r.status == SmsStatus.sent || r.status == SmsStatus.delivered);
  int get deliveredCount => _count((r) => r.status == SmsStatus.delivered);
  int get failedCount => _count((r) => r.status == SmsStatus.failed);
  int get doneCount => total - pendingCount;
  double get progress => total == 0 ? 0 : doneCount / total;
  bool get isFinished => pendingCount == 0;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------------ Android loop

  Future<void> startAndroid() async {
    if (_running) return;
    _running = true;
    _cancelled = false;
    _paused = false;
    abortReason = null;
    _notify();

    try {
      for (final r in recipients) {
        if (r.status != SmsStatus.pending) continue;
        await _waitWhilePaused();
        if (_cancelled) break;

        r.setStatus(SmsStatus.sending);
        _notify();
        try {
          final outcome = await sms.sendAndroid(
            requestId: r.id,
            phone: r.phone,
            message: r.message,
            simSlot: sim?.slotIndex ?? -1,
            subscriptionId: sim?.subscriptionId,
          );
          // A delivery report may already have arrived while we awaited.
          if (r.status == SmsStatus.sending) r.setStatus(SmsStatus.sent, error: outcome.note);
        } on SmsSendException catch (e) {
          r.setStatus(SmsStatus.failed, error: e.message);
          if (e.fatal) {
            abortReason = e.message;
            _notify();
            break;
          }
        } catch (e) {
          r.setStatus(SmsStatus.failed, error: 'Unexpected error: $e');
        }
        _notify();

        if (recipients.any((x) => x.status == SmsStatus.pending)) {
          await _throttle();
        }
      }
    } finally {
      _running = false;
      _paused = false;
      _notify();
    }
  }

  Future<void> _throttle() async {
    final lo = minDelaySeconds;
    final hi = max(maxDelaySeconds, lo);
    final ms = (lo * 1000) + (hi > lo ? _random.nextInt((hi - lo) * 1000 + 1) : 0);
    var waited = 0;
    while (waited < ms && !_cancelled) {
      await _waitWhilePaused();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      waited += 200;
    }
  }

  Future<void> _waitWhilePaused() async {
    while (_paused && !_cancelled) {
      _resumeSignal ??= Completer<void>();
      await _resumeSignal!.future;
    }
  }

  void pause() {
    if (!_running || _paused) return;
    _paused = true;
    _notify();
  }

  void resume() {
    if (!_paused) return;
    _paused = false;
    _resumeSignal?.complete();
    _resumeSignal = null;
    _notify();
  }

  /// Stops after the in-flight message; untouched recipients remain "Pending".
  void cancel() {
    _cancelled = true;
    _paused = false;
    _resumeSignal?.complete();
    _resumeSignal = null;
    _notify();
  }

  /// Re-queues every failed recipient (Android: call [startAndroid] afterwards).
  int requeueFailed() {
    var n = 0;
    for (final r in recipients) {
      // Invalid-number rows can never succeed; keep them failed.
      if (r.status == SmsStatus.failed && !(r.error ?? '').startsWith('Invalid')) {
        r.setStatus(SmsStatus.pending);
        n++;
      }
    }
    _cancelled = false;
    abortReason = null;
    _notify();
    return n;
  }

  // ------------------------------------------------------------------ delivery reports

  void _onDelivery(DeliveryEvent e) {
    final r = _byId[e.requestId];
    if (r == null) return;
    if (e.delivered) {
      r.setStatus(SmsStatus.delivered);
    } else {
      r.setStatus(SmsStatus.failed, error: 'Not delivered (network status 0x${e.status.toRadixString(16)})');
    }
    _notify();
  }

  // ------------------------------------------------------------------ iOS assisted queue

  /// Recipient currently waiting for the user on iOS.
  SmsRecipient? get currentIos {
    for (final r in recipients) {
      if (r.status == SmsStatus.sending) return r;
    }
    for (final r in recipients) {
      if (r.status == SmsStatus.pending) return r;
    }
    return null;
  }

  /// Opens Messages for the current recipient and marks it "Sending".
  Future<void> openCurrentIos() async {
    final r = currentIos;
    if (r == null) return;
    r.setStatus(SmsStatus.sending);
    _notify();
    final ok = await sms.openIosComposer(phone: r.phone, body: r.message);
    if (!ok) {
      r.setStatus(SmsStatus.failed, error: 'Could not open the Messages app');
    }
    _notify();
  }

  /// The user's answer after returning from Messages.
  void confirmIos({required bool sent}) {
    final r = currentIos;
    if (r == null) return;
    if (sent) {
      r.setStatus(SmsStatus.sent, error: 'Confirmed manually by user');
    } else {
      r.setStatus(SmsStatus.failed, error: 'Skipped / not sent by user');
    }
    _notify();
  }

  /// iOS: stop the assisted run; remaining stay Pending.
  void cancelIos() => _cancelled = true;

  @override
  void dispose() {
    _disposed = true;
    _cancelled = true;
    _resumeSignal?.complete();
    _deliverySub?.cancel();
    super.dispose();
  }
}
