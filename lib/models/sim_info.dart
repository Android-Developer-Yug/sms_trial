/// An active SIM subscription reported by Android's SubscriptionManager.
class SimInfo {
  const SimInfo({
    required this.slotIndex,
    required this.subscriptionId,
    required this.displayName,
    required this.carrierName,
    required this.isDefaultSms,
  });

  /// 0-based physical / eSIM slot ("SIM 1" == 0).
  final int slotIndex;

  /// Android's internal subscription id (NOT the same as the slot).
  final int subscriptionId;
  final String displayName;
  final String carrierName;
  final bool isDefaultSms;

  String get title => 'SIM ${slotIndex + 1}';

  String get subtitle {
    final carrier = carrierName.trim();
    final name = displayName.trim();
    if (carrier.isNotEmpty && name.isNotEmpty && carrier != name) {
      return '$carrier ($name)';
    }
    return carrier.isNotEmpty ? carrier : (name.isNotEmpty ? name : 'Unknown carrier');
  }

  factory SimInfo.fromMap(Map<dynamic, dynamic> m) => SimInfo(
        slotIndex: (m['slotIndex'] as num?)?.toInt() ?? 0,
        subscriptionId: (m['subscriptionId'] as num?)?.toInt() ?? -1,
        displayName: (m['displayName'] as String?) ?? '',
        carrierName: (m['carrierName'] as String?) ?? '',
        isDefaultSms: (m['isDefaultSms'] as bool?) ?? false,
      );
}
