/// Phone-number normalisation, validation and free-text extraction.
class PhoneUtils {
  PhoneUtils._();

  /// Country code assumed for bare 10-digit national numbers.
  static const String defaultCountryCode = '91';

  /// Returns a normalised `+digits` number, or null when [raw] is not a valid number.
  ///
  /// Accepted shapes:
  ///  * 10-digit Indian mobile (starts 6-9)            -> +91XXXXXXXXXX
  ///  * 0 + 10-digit, 91 + 10-digit, 0091 / +91 forms  -> +91XXXXXXXXXX
  ///  * +CC-number or 00CC-number, 8-15 digits total (E.164)
  ///  * 11-15 digits without "+" are treated as international
  /// Excel artefacts ("9876543210.0", "9.87654321E9") are repaired first.
  static String? normalize(String? raw) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.isEmpty) return null;

    // Excel numeric artefacts.
    if (RegExp(r'^\d+\.0+$').hasMatch(s)) s = s.split('.').first;
    if (RegExp(r'^\d(\.\d+)?[eE]\+?\d+$').hasMatch(s)) {
      final d = double.tryParse(s);
      if (d != null) s = d.toStringAsFixed(0);
    }

    // Reject anything containing letters (e.g. "Ref12345678").
    if (RegExp(r'[A-Za-z]').hasMatch(s)) return null;

    final hasPlus = s.startsWith('+');
    var digits = s.replaceAll(RegExp(r'\D'), '');
    if (digits.isEmpty) return null;

    if (!hasPlus && digits.startsWith('00')) {
      digits = digits.substring(2);
      return _intl(digits);
    }
    if (hasPlus) return _intl(digits);

    // Indian national formats.
    if (digits.length == 10 && RegExp(r'^[6-9]').hasMatch(digits)) {
      return '+$defaultCountryCode$digits';
    }
    if (digits.length == 11 && digits.startsWith('0') && RegExp(r'^0[6-9]').hasMatch(digits)) {
      return '+$defaultCountryCode${digits.substring(1)}';
    }
    if (digits.length == 12 && digits.startsWith(defaultCountryCode)) {
      return _intl(digits);
    }
    if (digits.length >= 11 && digits.length <= 15) return _intl(digits);
    return null;
  }

  static String? _intl(String digits) {
    if (digits.length < 8 || digits.length > 15) return null;
    if (digits.startsWith('0')) return null; // country codes never start with 0
    if (digits.startsWith(defaultCountryCode)) {
      // +91 numbers must have exactly 10 national digits starting 6-9.
      final national = digits.substring(defaultCountryCode.length);
      if (national.length != 10 || !RegExp(r'^[6-9]').hasMatch(national)) return null;
    }
    return '+$digits';
  }

  /// Candidate phone-like sequences inside free text.
  static final RegExp _candidate = RegExp(r'(?<![\d.])(?:\+|00)?\d[\d \t\-().]{6,18}\d(?![\d])');

  /// Extracts every valid phone number from unstructured [text] (order kept, de-duplicated
  /// by the caller when requested).
  static List<String> extractFromText(String text) {
    final out = <String>[];
    for (final m in _candidate.allMatches(text)) {
      final n = normalize(m.group(0));
      if (n != null) out.add(n);
    }
    return out;
  }
}
