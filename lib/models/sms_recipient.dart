/// Delivery lifecycle of a single recipient.
enum SmsStatus { pending, sending, sent, delivered, failed }

extension SmsStatusX on SmsStatus {
  String get label => switch (this) {
        SmsStatus.pending => 'Pending',
        SmsStatus.sending => 'Sending',
        SmsStatus.sent => 'Sent',
        SmsStatus.delivered => 'Delivered',
        SmsStatus.failed => 'Failed',
      };
}

/// One row of the send queue.
class SmsRecipient {
  SmsRecipient({
    required this.id,
    required this.phone,
    this.variables = const {},
    this.message = '',
    this.status = SmsStatus.pending,
    this.error,
  });

  /// Stable unique id (also used as the native request id).
  final String id;

  /// Normalised number (E.164-like, e.g. +919876543210) or the raw text when invalid.
  final String phone;

  /// Column header -> cell value, used to fill `{Variables}` in the template.
  final Map<String, String> variables;

  /// Fully rendered message for this recipient.
  String message;

  SmsStatus status;
  String? error;
  DateTime? updatedAt;

  void setStatus(SmsStatus s, {String? error}) {
    status = s;
    this.error = error;
    updatedAt = DateTime.now();
  }
}
