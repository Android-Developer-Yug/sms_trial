/// `{Variable}` template rendering and SMS length/segment estimation.
class TemplateUtils {
  TemplateUtils._();

  static final RegExp _placeholder = RegExp(r'\{([^{}]+)\}');

  /// Replaces `{Header}` tokens (case-insensitive, whitespace-tolerant) with row values.
  /// Unknown tokens are left untouched so the user can spot typos in the preview.
  static String render(String template, Map<String, String> vars) {
    if (vars.isEmpty) return template;
    final lookup = {for (final e in vars.entries) e.key.trim().toLowerCase(): e.value};
    return template.replaceAllMapped(_placeholder, (m) {
      final key = m.group(1)!.trim().toLowerCase();
      return lookup.containsKey(key) ? lookup[key]! : m.group(0)!;
    });
  }

  /// Tokens used in [template] that do not match any of [headers].
  static List<String> unknownVariables(String template, List<String> headers) {
    final known = headers.map((h) => h.trim().toLowerCase()).toSet();
    final unknown = <String>{};
    for (final m in _placeholder.allMatches(template)) {
      final name = m.group(1)!.trim();
      if (!known.contains(name.toLowerCase())) unknown.add(name);
    }
    return unknown.toList();
  }

  static const String _gsmBasic =
      '@£\$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&\'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà';
  static const String _gsmExtended = '^{}\\[~]|€';

  /// Estimates encoding, length and number of SMS parts the way carriers count them.
  static SmsLengthInfo analyse(String text) {
    var units = 0;
    var gsm = true;
    for (final rune in text.runes) {
      final ch = String.fromCharCode(rune);
      if (_gsmBasic.contains(ch)) {
        units += 1;
      } else if (_gsmExtended.contains(ch)) {
        units += 2;
      } else {
        gsm = false;
        break;
      }
    }
    if (gsm) {
      final parts = units <= 160 ? 1 : (units / 153).ceil();
      return SmsLengthInfo(encoding: 'GSM-7', length: units, parts: units == 0 ? 0 : parts);
    }
    final len = text.length; // UTF-16 code units, like the radio counts them
    final parts = len <= 70 ? 1 : (len / 67).ceil();
    return SmsLengthInfo(encoding: 'Unicode', length: len, parts: len == 0 ? 0 : parts);
  }
}

class SmsLengthInfo {
  const SmsLengthInfo({required this.encoding, required this.length, required this.parts});
  final String encoding;
  final int length;
  final int parts;
}
