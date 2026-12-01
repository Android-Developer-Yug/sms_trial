// =============================================================================
//  VaniBlast Pro — Enterprise cross-platform bulk broadcast
//  (Alternative main.dart from the background job. To use it:
//     copy alt/main.dart lib/main.dart )
//
//  Channels
//    • SIM SMS   → Android: native SmsManager (dual-SIM, multipart, radio-confirmed)
//                  iOS:     native MFMessageComposeViewController queue (user taps Send)
//    • Gateway   → HTTPS POST to your DLT-registered SMS provider (unattended, both OS)
//    • WhatsApp  → assisted deep-link mode (whatsapp://send …), user taps Send in WhatsApp
//
//  Native bridge: MethodChannel('com.vaniblast.pro/messaging')
//    Android → android/app/src/main/kotlin/com/example/sms_trial/MainActivity.kt
//    iOS     → ios/Runner/AppDelegate.swift
// =============================================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:excel/excel.dart' as xl;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const VaniBlastApp());
}

const Color kBrand = Color(0xFF0F766E);

bool get isMobilePlatform => !kIsWeb && (Platform.isAndroid || Platform.isIOS);
bool get isAndroid => !kIsWeb && Platform.isAndroid;
bool get isIOS => !kIsWeb && Platform.isIOS;

class VaniBlastApp extends StatelessWidget {
  const VaniBlastApp({super.key});

  ThemeData _theme(Brightness b) {
    final scheme = ColorScheme.fromSeed(seedColor: kBrand, brightness: b);
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      cardTheme: CardThemeData(
        elevation: 0,
        margin: EdgeInsets.zero,
        color: scheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'VaniBlast Pro',
      debugShowCheckedModeBanner: false,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      home: const DashboardScreen(),
    );
  }
}

// =============================================================================
//  MODELS
// =============================================================================

enum DispatchStatus { pending, sending, sent, delivered, opened, unconfirmed, cancelled, failed, skipped }

extension DispatchStatusX on DispatchStatus {
  String get label => switch (this) {
        DispatchStatus.pending => 'Pending',
        DispatchStatus.sending => 'Sending',
        DispatchStatus.sent => 'Sent',
        DispatchStatus.delivered => 'Delivered',
        DispatchStatus.opened => 'Opened',
        DispatchStatus.unconfirmed => 'Unconfirmed',
        DispatchStatus.cancelled => 'Cancelled',
        DispatchStatus.failed => 'Failed',
        DispatchStatus.skipped => 'Invalid',
      };

  Color get color => switch (this) {
        DispatchStatus.pending => const Color(0xFF64748B),
        DispatchStatus.sending => const Color(0xFF2563EB),
        DispatchStatus.sent => const Color(0xFF0F766E),
        DispatchStatus.delivered => const Color(0xFF15803D),
        DispatchStatus.opened => const Color(0xFF16A34A),
        DispatchStatus.unconfirmed => const Color(0xFFD97706),
        DispatchStatus.cancelled => const Color(0xFF7C3AED),
        DispatchStatus.failed => const Color(0xFFDC2626),
        DispatchStatus.skipped => const Color(0xFF9CA3AF),
      };

  /// Processed by a normal "Start" (never re-sends successes → Stop/Start resumes safely).
  bool get needsSend => this == DispatchStatus.pending || this == DispatchStatus.cancelled;
}

enum DispatchChannel { simSms, gateway, whatsapp }

extension DispatchChannelX on DispatchChannel {
  String get label => switch (this) {
        DispatchChannel.simSms => 'SIM SMS',
        DispatchChannel.gateway => 'Gateway',
        DispatchChannel.whatsapp => 'WhatsApp',
      };

  IconData get icon => switch (this) {
        DispatchChannel.simSms => Icons.sim_card_outlined,
        DispatchChannel.gateway => Icons.cloud_upload_outlined,
        DispatchChannel.whatsapp => Icons.chat_outlined,
      };

  bool get isSms => this != DispatchChannel.whatsapp;
}

class ContactRecord {
  ContactRecord({
    required this.id,
    required this.name,
    required this.rawPhone,
    required this.phone,
    required this.fields,
    this.rowTemplate,
    this.status = DispatchStatus.pending,
    this.note,
  });

  final int id;
  final String name;
  final String rawPhone;

  /// International digits without '+', e.g. "919876543210". Null when invalid.
  final String? phone;

  /// Normalised column key → cell value (see [TemplateEngine.key]).
  final Map<String, String> fields;

  /// Per-row message from a mapped message column (may itself contain {tags}).
  final String? rowTemplate;

  DispatchStatus status;
  String? note;
  int attempts = 0;
  String? lastRequestId;
  String? lastMessage;

  String get displayName => name.isNotEmpty ? name : (phone != null ? '+$phone' : rawPhone);
}

class SimCard {
  const SimCard({
    required this.slotIndex,
    required this.subscriptionId,
    required this.displayName,
    required this.carrierName,
    required this.isDefaultSms,
    required this.selectable,
  });

  factory SimCard.fromMap(Map<String, dynamic> m) => SimCard(
        slotIndex: (m['slotIndex'] as num?)?.toInt() ?? 0,
        subscriptionId: (m['subscriptionId'] as num?)?.toInt() ?? -1,
        displayName: (m['displayName'] as String?) ?? 'SIM',
        carrierName: (m['carrierName'] as String?) ?? '',
        isDefaultSms: m['isDefaultSms'] == true,
        selectable: m['selectable'] == true,
      );

  /// 0-based physical slot (SIM 1 = 0). Shown to the user.
  final int slotIndex;

  /// Android SubscriptionManager id — what SmsManager actually needs.
  final int subscriptionId;
  final String displayName;
  final String carrierName;
  final bool isDefaultSms;

  /// False on iOS: line choice is owned by Messages.app.
  final bool selectable;

  String get label {
    final carrier = carrierName.isNotEmpty && carrierName != displayName ? ' · $carrierName' : '';
    return 'SIM ${slotIndex + 1} · $displayName$carrier${isDefaultSms ? ' (default)' : ''}';
  }
}

class GatewayConfig {
  String url = '';
  String authHeader = 'Authorization';
  String authValue = '';

  bool get isConfigured {
    final u = Uri.tryParse(url.trim());
    return u != null && (u.scheme == 'https' || u.scheme == 'http') && u.host.isNotEmpty;
  }
}

class AppSettings {
  /// Prepended to national numbers without '+' (91 = India). Empty = already international.
  String countryCode = '91';

  /// Swap smart quotes/dashes for ASCII only when that keeps the SMS in GSM-7.
  bool gsmOptimize = true;

  /// Android only: request carrier delivery reports.
  bool deliveryReports = false;

  bool skipDuplicates = true;
  final GatewayConfig gateway = GatewayConfig();
}

// =============================================================================
//  BYTE-LEVEL TEXT DECODING  (the fix for "????" Hindi/Tamil/Telugu/emoji)
// =============================================================================

class DecodedText {
  const DecodedText(this.text, this.encoding, this.warnings);
  final String text;
  final String encoding;
  final List<String> warnings;
}

class UniversalTextDecoder {
  /// 1. BOMs (UTF-8 / UTF-16 LE / BE) — Excel "Unicode Text" saves UTF-16 LE.
  /// 2. BOM-less UTF-16 (NUL-byte pattern).
  /// 3. Strict UTF-8.
  /// 4. Windows-1252 fallback for legacy ANSI CSV, with a warning.
  static DecodedText decode(Uint8List bytes) {
    final warnings = <String>[];
    if (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
      return _finish(utf8.decode(bytes.sublist(3), allowMalformed: true), 'UTF-8 (BOM)', warnings);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _finish(_utf16(bytes, 2, littleEndian: true), 'UTF-16 LE', warnings);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _finish(_utf16(bytes, 2, littleEndian: false), 'UTF-16 BE', warnings);
    }
    final sniffed = _sniffUtf16(bytes);
    if (sniffed != null) {
      return _finish(_utf16(bytes, 0, littleEndian: sniffed), sniffed ? 'UTF-16 LE' : 'UTF-16 BE', warnings);
    }
    try {
      return _finish(utf8.decode(bytes), 'UTF-8', warnings);
    } on FormatException {
      warnings.add('File is not UTF-8, so it was read as Windows-1252. Hindi/Tamil/Telugu cannot survive '
          'that format. In Excel use File › Save As › "CSV UTF-8 (Comma delimited)".');
      return _finish(_windows1252(bytes), 'Windows-1252', warnings);
    }
  }

  static DecodedText _finish(String text, String encoding, List<String> warnings) {
    final cleaned = text.replaceAll('﻿', '');
    if (cleaned.contains('�')) {
      warnings.add('Some characters could not be decoded (shown as �). Re-export the file as UTF-8.');
    }
    if (RegExp(r'\?{3,}').hasMatch(cleaned)) {
      warnings.add('Cells contain "???" sequences: those characters were destroyed by the program that '
          'exported the file (ANSI save). Re-export as UTF-8 from the source.');
    }
    return DecodedText(cleaned, encoding, warnings);
  }

  static String _utf16(Uint8List b, int offset, {required bool littleEndian}) {
    final len = (b.length - offset) ~/ 2;
    final units = Uint16List(len);
    for (var i = 0; i < len; i++) {
      final o = offset + i * 2;
      units[i] = littleEndian ? (b[o] | (b[o + 1] << 8)) : ((b[o] << 8) | b[o + 1]);
    }
    return String.fromCharCodes(units); // surrogate pairs (emoji) reassembled losslessly
  }

  static bool? _sniffUtf16(Uint8List b) {
    final n = math.min(b.length, 512) & ~1;
    if (n < 8) return null;
    var evenNul = 0, oddNul = 0;
    for (var i = 0; i < n; i += 2) {
      if (b[i] == 0) evenNul++;
      if (b[i + 1] == 0) oddNul++;
    }
    final pairs = n ~/ 2;
    if (oddNul > pairs * 0.4 && evenNul < pairs * 0.05) return true;
    if (evenNul > pairs * 0.4 && oddNul < pairs * 0.05) return false;
    return null;
  }

  static const List<int> _cp1252High = [
    0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, //
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F, //
    0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, //
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178,
  ];

  static String _windows1252(Uint8List b) {
    final sb = StringBuffer();
    for (final byte in b) {
      sb.writeCharCode(byte >= 0x80 && byte <= 0x9F ? _cp1252High[byte - 0x80] : byte);
    }
    return sb.toString();
  }
}

// =============================================================================
//  UNIVERSAL IMPORTER  (CSV / TSV / XLSX / JSON)
// =============================================================================

class ImportException implements Exception {
  const ImportException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ImportedTable {
  const ImportedTable({
    required this.fileName,
    required this.headers,
    required this.rows,
    required this.format,
    required this.warnings,
  });

  final String fileName;
  final List<String> headers;
  final List<List<String>> rows;
  final String format;
  final List<String> warnings;
}

class ImportJob {
  const ImportJob(this.fileName, this.bytes);
  final String fileName;
  final Uint8List bytes;
}

/// Top-level so it can run in `compute()` — big Excel files never freeze the UI.
ImportedTable parseImportJob(ImportJob job) => UniversalImporter.parse(job.fileName, job.bytes);

class UniversalImporter {
  static ImportedTable parse(String fileName, Uint8List bytes) {
    if (bytes.isEmpty) throw const ImportException('The file is empty.');
    final dot = fileName.lastIndexOf('.');
    final ext = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';

    // Magic bytes first: extensions lie (portals export HTML/TSV named ".xls").
    if (_isZip(bytes)) return _parseXlsx(fileName, bytes);
    if (_isOle2(bytes)) {
      throw const ImportException('Legacy Excel 97-2003 (.xls) binary files cannot be read on-device. '
          'Open it in Excel/Google Sheets and save as .xlsx or "CSV UTF-8".');
    }

    final decoded = UniversalTextDecoder.decode(bytes);
    final head = decoded.text.trimLeft();
    if (head.startsWith('<')) {
      throw ImportException('This ".$ext" file is actually an HTML/XML page. Open it in Excel and save as .xlsx or "CSV UTF-8".');
    }
    if (ext == 'json' || head.startsWith('[') || head.startsWith('{')) {
      try {
        return _parseJson(fileName, decoded);
      } on FormatException catch (e) {
        if (ext == 'json') throw ImportException('Invalid JSON: ${e.message}');
      }
    }
    return _parseDelimited(fileName, decoded);
  }

  static bool _isZip(Uint8List b) => b.length > 4 && b[0] == 0x50 && b[1] == 0x4B && b[2] == 0x03 && b[3] == 0x04;
  static bool _isOle2(Uint8List b) => b.length > 8 && b[0] == 0xD0 && b[1] == 0xCF && b[2] == 0x11 && b[3] == 0xE0;

  static ImportedTable _parseDelimited(String fileName, DecodedText decoded) {
    final text = decoded.text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final delimiter = _detectDelimiter(text);
    final raw = CsvToListConverter(
      fieldDelimiter: delimiter,
      eol: '\n',
      shouldParseNumbers: false, // keep '+91…' and leading zeros
      allowInvalid: true,
    ).convert<dynamic>(text);
    final name = switch (delimiter) { '\t' => 'TSV', ';' => 'CSV (;)', '|' => 'CSV (|)', _ => 'CSV' };
    return _buildTable(fileName, raw, '$name · ${decoded.encoding}', decoded.warnings);
  }

  static String _detectDelimiter(String text) {
    const candidates = [',', ';', '\t', '|'];
    final lines = text.split('\n').where((l) => l.trim().isNotEmpty).take(5).toList();
    if (lines.isEmpty) return ',';
    var best = ',';
    var bestScore = 0;
    for (final d in candidates) {
      final minCount = lines.map((l) => _countOutsideQuotes(l, d)).reduce(math.min);
      if (minCount > bestScore) {
        bestScore = minCount;
        best = d;
      }
    }
    return best;
  }

  static int _countOutsideQuotes(String line, String d) {
    var inQuotes = false;
    var n = 0;
    for (var i = 0; i < line.length; i++) {
      final ch = line[i];
      if (ch == '"') inQuotes = !inQuotes;
      if (!inQuotes && ch == d) n++;
    }
    return n;
  }

  static ImportedTable _parseXlsx(String fileName, Uint8List bytes) {
    final xl.Excel book;
    try {
      book = xl.Excel.decodeBytes(bytes);
    } catch (e) {
      throw ImportException('Could not read the Excel workbook (password-protected or not .xlsx?). $e');
    }
    final warnings = <String>[];
    for (final entry in book.tables.entries) {
      final rows = entry.value.rows;
      if (!rows.any((r) => r.any((c) => _cellToString(c?.value).isNotEmpty))) continue;
      if (book.tables.length > 1) {
        warnings.add('Workbook has ${book.tables.length} sheets — imported the first non-empty one: "${entry.key}".');
      }
      final raw = rows.map((r) => r.map((c) => _cellToString(c?.value)).toList()).toList();
      return _buildTable(fileName, raw, 'Excel (.xlsx)', warnings);
    }
    throw const ImportException('All sheets in this workbook are empty.');
  }

  /// Excel stores phones as doubles (9876543210.0) → convert whole numbers back to integer text.
  static String _cellToString(xl.CellValue? v) {
    String two(int n) => n.toString().padLeft(2, '0');
    return switch (v) {
      null => '',
      xl.TextCellValue() => v.value.toString().trim(),
      xl.IntCellValue() => v.value.toString(),
      xl.DoubleCellValue() => _formatDouble(v.value),
      xl.BoolCellValue() => v.value ? 'TRUE' : 'FALSE',
      xl.DateCellValue() => '${v.year}-${two(v.month)}-${two(v.day)}',
      xl.DateTimeCellValue() => '${v.year}-${two(v.month)}-${two(v.day)} ${two(v.hour)}:${two(v.minute)}',
      xl.FormulaCellValue() => v.formula, // excel package does not evaluate formulas
      _ => v.toString().trim(),
    };
  }

  static String _formatDouble(double d) {
    if (d.isFinite && d == d.truncateToDouble() && d.abs() < 1e15) return d.toInt().toString();
    return d.toString();
  }

  /// Accepts [ {..} ] | [ [headers], [row] ] | { "contacts": [ ... ] }
  static ImportedTable _parseJson(String fileName, DecodedText decoded) {
    dynamic data = jsonDecode(decoded.text);
    if (data is Map) {
      final list = data.values.firstWhere((v) => v is List, orElse: () => null);
      data = list ?? [data];
    }
    if (data is! List || data.isEmpty) {
      throw const ImportException('JSON must be an array of contact objects, e.g. [{"name": "…", "phone": "…"}].');
    }
    final format = 'JSON · ${decoded.encoding}';
    if (data.first is List) {
      final raw = data.whereType<List>().map((r) => r.map(_jsonScalar).toList()).toList();
      return _buildTable(fileName, raw, format, decoded.warnings);
    }
    final headers = <String>[];
    final seen = <String>{};
    for (final item in data.whereType<Map>()) {
      for (final k in item.keys) {
        if (seen.add(k.toString())) headers.add(k.toString());
      }
    }
    if (headers.isEmpty) throw const ImportException('JSON array contains no objects.');
    final rows = data.whereType<Map>().map((m) => headers.map((h) => _jsonScalar(m[h])).toList()).toList();
    return _buildTable(fileName, [headers, ...rows], format, decoded.warnings);
  }

  static String _jsonScalar(dynamic v) => switch (v) {
        null => '',
        String s => s.trim(),
        int i => i.toString(),
        double d => _formatDouble(d),
        bool b => b.toString(),
        _ => jsonEncode(v),
      };

  static ImportedTable _buildTable(String fileName, List<List<dynamic>> raw, String format, List<String> warnings) {
    final rows = raw
        .map((r) => r.map((c) => (c ?? '').toString().replaceAll('﻿', '').trim()).toList())
        .where((r) => r.any((c) => c.isNotEmpty))
        .toList();
    if (rows.length < 2) throw const ImportException('Need a header row plus at least one data row.');

    final width = rows.map((r) => r.length).reduce(math.max);
    final headers = <String>[];
    final used = <String, int>{};
    for (var i = 0; i < width; i++) {
      var h = i < rows.first.length ? rows.first[i] : '';
      if (h.isEmpty) h = 'Column ${i + 1}';
      final n = (used[h.toLowerCase()] ?? 0) + 1;
      used[h.toLowerCase()] = n;
      headers.add(n > 1 ? '$h ($n)' : h);
    }
    final data = rows.skip(1).map((r) => List<String>.generate(width, (i) => i < r.length ? r[i] : '')).toList();
    return ImportedTable(fileName: fileName, headers: headers, rows: data, format: format, warnings: warnings);
  }
}

// =============================================================================
//  PHONE NORMALISATION
// =============================================================================

class PhoneNormalizer {
  /// Zero code points of Indic (Devanagari … Malayalam), Arabic-Indic and full-width digits.
  static const List<int> _digitZeros = [
    0x0966, 0x09E6, 0x0A66, 0x0AE6, 0x0B66, 0x0BE6, 0x0C66, 0x0CE6, 0x0D66, 0x0660, 0x06F0, 0xFF10,
  ];

  static String _asciiDigits(String s) {
    final sb = StringBuffer();
    for (final r in s.runes) {
      var mapped = r;
      for (final z in _digitZeros) {
        if (r >= z && r <= z + 9) {
          mapped = 0x30 + (r - z);
          break;
        }
      }
      sb.writeCharCode(mapped);
    }
    return sb.toString();
  }

  /// "+91 98765-43210", "0091…", "098765 43210", "९८७६५४३२१०" → "919876543210" (cc 91).
  /// "9.87654E+09" (Excel scientific notation, digits lost) → null.
  static String? normalize(String raw, String defaultCountryCode) {
    final s = _asciiDigits(raw.trim());
    if (s.isEmpty) return null;
    if (RegExp(r'^\d+(\.\d+)?[eE]\+?\d+$').hasMatch(s)) return null;

    final hasPlus = s.startsWith('+');
    var digits = s.replaceAll(RegExp(r'\D'), '');
    if (digits.isEmpty) return null;

    final cc = defaultCountryCode.replaceAll(RegExp(r'\D'), '');
    if (!hasPlus) {
      if (digits.startsWith('00')) {
        digits = digits.substring(2);
      } else if (cc.isNotEmpty) {
        if (digits.startsWith('0') && digits.length >= 9) digits = digits.substring(1);
        final alreadyInternational = digits.startsWith(cc) && digits.length > 10;
        if (!alreadyInternational) digits = '$cc$digits';
      }
    }
    if (digits.length < 8 || digits.length > 15) return null; // E.164 bounds
    return digits;
  }
}

// =============================================================================
//  TEMPLATE ENGINE   {name}  {{name}}  {Order ID}  {name|Customer}
// =============================================================================

class TemplateEngine {
  static final RegExp _token = RegExp(r'\{\{?\s*([^{}]+?)\s*\}?\}');

  /// "Order ID", "order_id", "ORDER-ID" → "orderid". Unicode headers ("नाम") are kept.
  static String key(String header) => header.toLowerCase().replaceAll(RegExp(r'[\s_\-\.]+'), '');

  static String render(String template, Map<String, String> fields, {Set<String>? missing}) {
    return template.replaceAllMapped(_token, (m) {
      final inner = m.group(1)!;
      final pipe = inner.indexOf('|');
      final tag = (pipe >= 0 ? inner.substring(0, pipe) : inner).trim();
      final fallback = pipe >= 0 ? inner.substring(pipe + 1).trim() : null;
      final value = fields[key(tag)];
      if (value != null && value.isNotEmpty) return value;
      if (fallback != null) return fallback;
      if (value == null) {
        missing?.add(tag);
        return m.group(0)!;
      }
      return '';
    });
  }
}

// =============================================================================
//  SMS ENCODING  (GSM 03.38 vs UCS-2 segment calculator)
// =============================================================================

class SmsSegmentInfo {
  const SmsSegmentInfo({required this.isUnicode, required this.units, required this.parts, required this.remaining});
  final bool isUnicode;
  final int units;
  final int parts;
  final int remaining;
  String get encodingLabel => isUnicode ? 'UCS-2' : 'GSM-7';
}

class SmsEncoder {
  static const String _basic = '@£\$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&\'()*+,-./0123456789:;<=>?'
      '¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà';
  static const String _extension = '^{}\\[~]|€\f';
  static final Set<int> _basicSet = _basic.runes.toSet();
  static final Set<int> _extSet = _extension.runes.toSet();

  static bool isGsm(String s) => s.runes.every((r) => _basicSet.contains(r) || _extSet.contains(r));

  /// GSM-7: 160 / 153 per part (extension chars cost 2). UCS-2: 70 / 67 (emoji = 2 units).
  static SmsSegmentInfo analyze(String s) {
    if (s.isEmpty) return const SmsSegmentInfo(isUnicode: false, units: 0, parts: 0, remaining: 160);
    if (isGsm(s)) {
      final septets = s.runes.fold<int>(0, (a, r) => a + (_extSet.contains(r) ? 2 : 1));
      if (septets <= 160) return SmsSegmentInfo(isUnicode: false, units: septets, parts: 1, remaining: 160 - septets);
      final parts = (septets / 153).ceil();
      return SmsSegmentInfo(isUnicode: false, units: septets, parts: parts, remaining: parts * 153 - septets);
    }
    final units = s.length;
    if (units <= 70) return SmsSegmentInfo(isUnicode: true, units: units, parts: 1, remaining: 70 - units);
    final parts = (units / 67).ceil();
    return SmsSegmentInfo(isUnicode: true, units: units, parts: parts, remaining: parts * 67 - units);
  }

  static const Map<String, String> _smartToAscii = {
    '‘': "'", '’': "'", '‚': "'", '‛': "'", //
    '“': '"', '”': '"', '„': '"', '‟': '"', //
    '–': '-', '—': '-', '−': '-', '…': '...', //
    ' ': ' ', '•': '*', ' ': ' ', '​': '',
  };

  /// Only downgrades punctuation when the WHOLE message then fits GSM-7; Hindi/emoji untouched.
  static String optimizeForGsm(String s) {
    var out = s;
    _smartToAscii.forEach((k, v) => out = out.replaceAll(k, v));
    return isGsm(out) ? out : s;
  }
}

// =============================================================================
//  NATIVE BRIDGE
// =============================================================================

class NativeSendResult {
  const NativeSendResult(this.status, this.parts, this.encoding);
  final String status; // sent | unconfirmed | cancelled
  final int parts;
  final String encoding;
}

class NativeMessaging {
  static const MethodChannel _channel = MethodChannel('com.vaniblast.pro/messaging');

  static void setDeliveryHandler(void Function(String requestId, bool delivered) handler) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSmsDelivered') {
        final a = Map<String, dynamic>.from(call.arguments as Map);
        handler(a['requestId'] as String, a['delivered'] == true);
      }
      return null;
    });
  }

  static Future<List<SimCard>> getSimCards() async {
    final list = await _channel.invokeListMethod<dynamic>('getSimCards') ?? const [];
    return list.map((e) => SimCard.fromMap(Map<String, dynamic>.from(e as Map))).toList();
  }

  static Future<bool> canSendText() async {
    if (!isIOS) return true;
    return await _channel.invokeMethod<bool>('canSendText') ?? false;
  }

  /// Completes after the radio (Android) or composer (iOS) reports back.
  static Future<NativeSendResult> sendSms({
    required String requestId,
    required String phone,
    required String message,
    required int simSlot,
    int? subscriptionId,
    bool deliveryReport = false,
  }) async {
    final r = await _channel.invokeMapMethod<String, dynamic>('sendSms', {
      'requestId': requestId,
      'phone': phone,
      'message': message, // StandardMessageCodec: UTF-8 on the wire → lossless
      'simSlot': simSlot, // -1 = system default
      'subscriptionId': subscriptionId,
      'deliveryReport': deliveryReport,
      'timeoutMs': 60000,
    });
    return NativeSendResult(
      (r?['status'] as String?) ?? 'sent',
      (r?['parts'] as num?)?.toInt() ?? 0,
      (r?['encoding'] as String?) ?? '',
    );
  }
}

// =============================================================================
//  HTTP SMS GATEWAY
// =============================================================================

class GatewayClient {
  /// POST {url}, JSON UTF-8 body {"to": "+91…", "message": "…", "unicode": bool}.
  /// Adapt the body here to match your provider.
  static Future<void> send(GatewayConfig cfg, {required String to, required String message}) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.postUrl(Uri.parse(cfg.url.trim()));
      req.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
      if (cfg.authValue.isNotEmpty) req.headers.set(cfg.authHeader.trim(), cfg.authValue);
      req.add(utf8.encode(jsonEncode({'to': '+$to', 'message': message, 'unicode': !SmsEncoder.isGsm(message)})));
      final res = await req.close().timeout(const Duration(seconds: 30));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw HttpException('HTTP ${res.statusCode}: ${body.length > 160 ? body.substring(0, 160) : body}');
      }
    } finally {
      client.close(force: true);
    }
  }
}

// =============================================================================
//  COLUMN MAPPING
// =============================================================================

class ColumnMapping {
  const ColumnMapping({required this.nameCol, required this.phoneCol, required this.messageCol});
  final int nameCol; // -1 = none
  final int phoneCol;
  final int messageCol; // -1 = template composer
}

class ColumnGuesser {
  static int _byKeywords(List<String> headers, List<String> words) {
    for (var i = 0; i < headers.length; i++) {
      final h = headers[i].toLowerCase();
      if (words.any(h.contains)) return i;
    }
    return -1;
  }

  static ColumnMapping guess(ImportedTable t, String cc) {
    var phone = _byKeywords(t.headers, ['phone', 'mobile', 'mob', 'number', 'contact', 'whatsapp', 'cell', 'msisdn', 'फोन', 'मोबाइल', 'नंबर']);
    if (phone < 0) {
      var best = 0;
      for (var c = 0; c < t.headers.length; c++) {
        final hits = t.rows.take(25).where((r) => PhoneNormalizer.normalize(r[c], cc) != null).length;
        if (hits > best) {
          best = hits;
          phone = c;
        }
      }
      if (phone < 0) phone = 0;
    }
    var name = _byKeywords(t.headers, ['name', 'नाम', 'customer', 'பெயர்', 'పేరు']);
    if (name == phone) name = -1;
    var message = _byKeywords(t.headers, ['message', 'msg', 'sms', 'text', 'संदेश']);
    if (message == phone || message == name) message = -1;
    return ColumnMapping(nameCol: name, phoneCol: phone, messageCol: message);
  }
}

// =============================================================================
//  DASHBOARD
// =============================================================================

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _Stats {
  int total = 0, sent = 0, opened = 0, failed = 0, pending = 0, invalid = 0, unconfirmed = 0;
}

class _DashboardScreenState extends State<DashboardScreen> with WidgetsBindingObserver {
  final AppSettings _settings = AppSettings();
  final TextEditingController _templateCtrl = TextEditingController(
    text: 'नमस्ते {name|Customer} 🙏\nThank you for choosing us. Reply STOP to opt out.',
  );

  ImportedTable? _table;
  ColumnMapping? _mapping;
  List<ContactRecord> _contacts = [];
  final Map<String, ContactRecord> _byRequestId = {};

  DispatchChannel _channel = DispatchChannel.simSms;
  List<SimCard> _sims = [];
  int _simSlot = -1;
  String? _simNotice;
  double _delaySeconds = 2.0;

  bool _importing = false;
  bool _running = false;
  bool _stopping = false;
  int _runToken = 0;
  int _processed = 0;
  int _queueSize = 0;
  DispatchStatus? _filter;

  bool _leftApp = false;
  final List<Completer<void>> _resumeWaiters = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (isMobilePlatform) {
      NativeMessaging.setDeliveryHandler(_onDeliveryReport);
      _loadSims();
    } else {
      _channel = DispatchChannel.gateway;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _releaseResumeWaiters();
    _templateCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _releaseResumeWaiters();
    } else {
      _leftApp = true;
    }
  }

  void _releaseResumeWaiters() {
    for (final c in _resumeWaiters) {
      if (!c.isCompleted) c.complete();
    }
    _resumeWaiters.clear();
  }

  Future<void> _untilResumed() {
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) return Future.value();
    final c = Completer<void>();
    _resumeWaiters.add(c);
    return c.future;
  }

  // ---------------------------------------------------------------- SIMs
  Future<void> _loadSims({bool requestPermission = false}) async {
    if (isAndroid) {
      var status = await Permission.phone.status;
      if (!status.isGranted && requestPermission) status = await Permission.phone.request();
      if (!status.isGranted) {
        if (mounted) setState(() => _simNotice = 'Grant phone permission to choose SIM 1 / SIM 2');
        return;
      }
    }
    try {
      final sims = await NativeMessaging.getSimCards();
      if (!mounted) return;
      setState(() {
        _sims = sims;
        _simNotice = sims.isEmpty ? 'No active SIM detected' : null;
        final selectable = sims.where((s) => s.selectable).toList();
        if (!selectable.any((s) => s.slotIndex == _simSlot)) {
          final def = selectable.where((s) => s.isDefaultSms).toList();
          _simSlot = def.isNotEmpty ? def.first.slotIndex : -1;
        }
      });
    } on PlatformException catch (e) {
      if (mounted) setState(() => _simNotice = e.message ?? e.code);
    }
  }

  SimCard? get _selectedSim {
    for (final s in _sims) {
      if (s.slotIndex == _simSlot && s.selectable) return s;
    }
    return null;
  }

  // ---------------------------------------------------------------- Import
  Future<void> _importFile() async {
    final FilePickerResult? picked;
    try {
      picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['csv', 'tsv', 'txt', 'xlsx', 'xls', 'json'],
        withData: true, // raw bytes → we control decoding
      );
    } on PlatformException catch (e) {
      _snack('File picker error: ${e.message}', error: true);
      return;
    }
    if (picked == null || picked.files.isEmpty) return;
    final file = picked.files.single;

    setState(() => _importing = true);
    try {
      var bytes = file.bytes;
      if (bytes == null && file.path != null) bytes = await File(file.path!).readAsBytes();
      if (bytes == null) throw const ImportException('Could not read the selected file.');
      final table = await compute(parseImportJob, ImportJob(file.name, bytes));
      if (!mounted) return;
      setState(() => _importing = false);
      final mapping = await _showMappingSheet(table);
      if (mapping != null) _applyMapping(table, mapping);
    } on ImportException catch (e) {
      _snack(e.message, error: true);
    } catch (e) {
      _snack('Import failed: $e', error: true);
    } finally {
      if (mounted && _importing) setState(() => _importing = false);
    }
  }

  Map<String, String> _fieldsFor(ImportedTable table, List<String> row, ColumnMapping m, String? phone) {
    final fields = <String, String>{
      for (var c = 0; c < table.headers.length; c++) TemplateEngine.key(table.headers[c]): row[c],
    };
    final name = m.nameCol >= 0 ? row[m.nameCol] : '';
    fields['name'] = name; // mapped columns win over same-named headers
    fields['firstname'] = name.split(RegExp(r'\s+')).first;
    fields['phone'] = phone != null ? '+$phone' : row[m.phoneCol];
    return fields;
  }

  void _applyMapping(ImportedTable table, ColumnMapping m) {
    final seen = <String>{};
    var duplicates = 0, invalid = 0, id = 0;
    final loaded = <ContactRecord>[];

    for (final row in table.rows) {
      final raw = row[m.phoneCol];
      final phone = PhoneNormalizer.normalize(raw, _settings.countryCode);
      if (phone != null && _settings.skipDuplicates && !seen.add(phone)) {
        duplicates++;
        continue;
      }
      if (phone == null) invalid++;
      final rowMsg = m.messageCol >= 0 ? row[m.messageCol] : '';
      loaded.add(ContactRecord(
        id: id++,
        name: m.nameCol >= 0 ? row[m.nameCol] : '',
        rawPhone: raw,
        phone: phone,
        fields: _fieldsFor(table, row, m, phone),
        rowTemplate: rowMsg.isEmpty ? null : rowMsg,
        status: phone == null ? DispatchStatus.skipped : DispatchStatus.pending,
        note: phone == null
            ? (raw.isEmpty
                ? 'Empty phone cell'
                : RegExp(r'[eE]\+').hasMatch(raw)
                    ? 'Scientific notation – format the Excel column as Text'
                    : 'Invalid phone number')
            : null,
      ));
    }

    setState(() {
      _table = table;
      _mapping = m;
      _contacts = loaded;
      _byRequestId.clear();
      _filter = null;
    });
    _snack('Imported ${loaded.length - invalid} contacts'
        '${invalid > 0 ? ' · $invalid invalid' : ''}'
        '${duplicates > 0 ? ' · $duplicates duplicates removed' : ''}');
  }

  String _composeFor(ContactRecord c, {Set<String>? missing}) {
    final row = c.rowTemplate;
    final template = (row != null && row.trim().isNotEmpty) ? row : _templateCtrl.text;
    var msg = TemplateEngine.render(template, c.fields, missing: missing).trim();
    if (_channel.isSms && _settings.gsmOptimize) msg = SmsEncoder.optimizeForGsm(msg);
    return msg;
  }

  // ---------------------------------------------------------------- Campaign
  Future<bool> _preflight() async {
    switch (_channel) {
      case DispatchChannel.simSms:
        if (!isMobilePlatform) {
          _snack('SIM SMS needs an Android or iOS device. Use Gateway mode here.', error: true);
          return false;
        }
        if (isAndroid) {
          final perms = <Permission>[Permission.sms, if (_simSlot >= 0) Permission.phone];
          final result = await perms.request();
          if (result.values.any((s) => !s.isGranted)) {
            _snack('SMS / Phone permission denied. Enable it in Settings.', error: true, action: openAppSettings);
            return false;
          }
        } else if (!await NativeMessaging.canSendText()) {
          _snack('This device cannot send SMS (no SIM / iPad). Use Gateway mode.', error: true);
          return false;
        }
      case DispatchChannel.gateway:
        if (!_settings.gateway.isConfigured) {
          _snack('Configure the SMS gateway URL first.', error: true, action: _openSettings);
          return false;
        }
        if (isIOS && Uri.parse(_settings.gateway.url.trim()).scheme != 'https') {
          _snack('iOS App Transport Security requires an https:// gateway URL.', error: true);
          return false;
        }
      case DispatchChannel.whatsapp:
        if (!isMobilePlatform) {
          _snack('WhatsApp automation needs an Android or iOS device.', error: true);
          return false;
        }
    }
    return true;
  }

  Future<void> _startCampaign({bool retryFailedOnly = false}) async {
    if (_running) return;
    final queue = _contacts.where((c) => retryFailedOnly ? c.status == DispatchStatus.failed : c.status.needsSend).toList();
    if (queue.isEmpty) {
      _snack(retryFailedOnly ? 'No failed contacts to retry.' : 'Nothing pending. Use ⋮ › Reset campaign to send again.');
      return;
    }
    if (_templateCtrl.text.trim().isEmpty && queue.any((c) => c.rowTemplate == null)) {
      _snack('Message template is empty.', error: true);
      return;
    }
    if (!await _preflight()) return;
    if (!mounted || !await _confirmCampaign(queue, retryFailedOnly)) return;

    final token = ++_runToken;
    setState(() {
      _running = true;
      _stopping = false;
      _processed = 0;
      _queueSize = queue.length;
    });

    String? abortReason;
    for (var i = 0; i < queue.length; i++) {
      if (token != _runToken || !mounted) break;
      final c = queue[i];
      final message = _composeFor(c);
      if (message.isEmpty) {
        setState(() {
          c.status = DispatchStatus.failed;
          c.note = 'Message is empty after applying the template';
          _processed++;
        });
        continue;
      }
      setState(() {
        c.status = DispatchStatus.sending;
        c.attempts++;
        c.lastMessage = message;
      });

      try {
        switch (_channel) {
          case DispatchChannel.simSms:
            await _sendViaSim(c, message);
          case DispatchChannel.gateway:
            await GatewayClient.send(_settings.gateway, to: c.phone!, message: message);
            c.status = DispatchStatus.sent;
            c.note = 'Accepted by gateway';
          case DispatchChannel.whatsapp:
            await _sendViaWhatsApp(c, message, token);
        }
      } on PlatformException catch (e) {
        c.status = DispatchStatus.failed;
        c.note = '${e.code}: ${e.message ?? ''}';
        // Config errors would fail every remaining row → stop instead.
        const fatal = {'PERMISSION_DENIED', 'SIM_NOT_AVAILABLE', 'NO_TELEPHONY', 'SMS_UNAVAILABLE'};
        if (fatal.contains(e.code)) abortReason = e.message ?? e.code;
      } catch (e) {
        c.status = DispatchStatus.failed;
        c.note = e.toString();
      }

      if (!mounted) return;
      setState(() => _processed++);
      if (abortReason != null) break;
      if (i < queue.length - 1) await _interruptibleDelay(token);
    }

    if (!mounted) return;
    setState(() {
      for (final c in queue) {
        if (c.status == DispatchStatus.sending) c.status = DispatchStatus.pending;
      }
      _running = false;
      _stopping = false;
    });
    final s = _stats();
    _snack(abortReason != null ? 'Stopped: $abortReason' : 'Done · ${s.sent} sent · ${s.opened} opened · ${s.failed} failed',
        error: abortReason != null);
  }

  Future<void> _sendViaSim(ContactRecord c, String message) async {
    if (isIOS) await _untilResumed(); // composer needs the foreground
    final requestId = '${c.id}-${c.attempts}-${DateTime.now().microsecondsSinceEpoch}';
    c.lastRequestId = requestId;
    _byRequestId[requestId] = c;

    final r = await NativeMessaging.sendSms(
      requestId: requestId,
      phone: '+${c.phone}',
      message: message,
      simSlot: _selectedSim?.slotIndex ?? -1,
      subscriptionId: _selectedSim?.subscriptionId,
      deliveryReport: isAndroid && _settings.deliveryReports,
    );
    switch (r.status) {
      case 'unconfirmed':
        c.status = DispatchStatus.unconfirmed;
        c.note = 'No radio confirmation within 60 s – check the Sent folder before retrying';
      case 'cancelled':
        c.status = DispatchStatus.cancelled;
        c.note = 'Cancelled in composer';
      default:
        c.status = DispatchStatus.sent;
        c.note = r.parts > 0 ? '${r.parts} part(s) · ${r.encoding}' : 'Handed to Messages';
    }
  }

  void _onDeliveryReport(String requestId, bool delivered) {
    final c = _byRequestId.remove(requestId);
    if (c == null || c.lastRequestId != requestId || !mounted) return;
    setState(() {
      c.status = delivered ? DispatchStatus.delivered : DispatchStatus.failed;
      c.note = delivered ? 'Delivered to handset' : 'Carrier reported delivery failure';
    });
  }

  /// Opens the chat pre-filled, then waits until the user RETURNS to VaniBlast before the
  /// batch delay and the next chat. A pure timer loop cannot work: Android 10+ and iOS
  /// both block launching other apps from the background.
  Future<void> _sendViaWhatsApp(ContactRecord c, String message, int token) async {
    await _untilResumed();
    final text = Uri.encodeComponent(message); // UTF-8 percent-encoding: Hindi/emoji safe
    final appUri = Uri.parse('whatsapp://send?phone=${c.phone}&text=$text');
    final webUri = Uri.parse('https://wa.me/${c.phone}?text=$text');

    _leftApp = false;
    var launched = false;
    try {
      if (await canLaunchUrl(appUri)) launched = await launchUrl(appUri, mode: LaunchMode.externalApplication);
      if (!launched) launched = await launchUrl(webUri, mode: LaunchMode.externalNonBrowserApplication);
    } on PlatformException {
      launched = false;
    }
    if (!launched) {
      c.status = DispatchStatus.failed;
      c.note = 'WhatsApp is not installed or could not open this number';
      return;
    }
    c.status = DispatchStatus.opened;
    c.note = 'Chat opened with message – confirm Send in WhatsApp';
    if (mounted) setState(() {});

    final deadline = DateTime.now().add(const Duration(seconds: 4));
    while (!_leftApp && token == _runToken && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (_leftApp && token == _runToken) await _untilResumed();
  }

  Future<void> _interruptibleDelay(int token) async {
    final end = DateTime.now().add(Duration(milliseconds: (_delaySeconds * 1000).round()));
    while (token == _runToken && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  void _stopCampaign() {
    _runToken++;
    _releaseResumeWaiters();
    setState(() => _stopping = true);
  }

  void _resetCampaign() {
    setState(() {
      for (final c in _contacts) {
        if (c.status != DispatchStatus.skipped) {
          c.status = DispatchStatus.pending;
          c.note = null;
        }
      }
      _byRequestId.clear();
    });
  }

  _Stats _stats() {
    final s = _Stats()..total = _contacts.length;
    for (final c in _contacts) {
      switch (c.status) {
        case DispatchStatus.sent:
        case DispatchStatus.delivered:
          s.sent++;
        case DispatchStatus.opened:
          s.opened++;
        case DispatchStatus.failed:
          s.failed++;
        case DispatchStatus.skipped:
          s.invalid++;
        case DispatchStatus.unconfirmed:
          s.unconfirmed++;
        case DispatchStatus.pending:
        case DispatchStatus.sending:
        case DispatchStatus.cancelled:
          s.pending++;
      }
    }
    return s;
  }

  // ---------------------------------------------------------------- Dialogs
  Future<bool> _confirmCampaign(List<ContactRecord> queue, bool retry) async {
    final missing = <String>{};
    var totalParts = 0, unicodeCount = 0;
    for (final c in queue) {
      final info = SmsEncoder.analyze(_composeFor(c, missing: missing));
      totalParts += info.parts;
      if (info.isUnicode) unicodeCount++;
    }
    final sender = switch (_channel) {
      DispatchChannel.simSms => isIOS ? 'Messages app (line chosen by iOS)' : (_selectedSim?.label ?? 'System default SIM'),
      DispatchChannel.gateway => Uri.tryParse(_settings.gateway.url)?.host ?? 'Gateway',
      DispatchChannel.whatsapp => 'WhatsApp (assisted – you tap Send for each chat)',
    };
    final eta = Duration(seconds: (queue.length * _delaySeconds).round());

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(_channel.icon),
        title: Text(retry ? 'Retry ${queue.length} failed?' : 'Send to ${queue.length} contacts?'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          _kv('Channel', _channel.label),
          _kv('Sender', sender),
          if (_channel.isSms) _kv('SMS parts', '$totalParts total · $unicodeCount Unicode (UCS-2)'),
          _kv('Pacing', '${_delaySeconds.toStringAsFixed(1)} s · min. ${_fmtDuration(eta)}'),
          if (missing.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('Unknown tags will be sent literally: ${missing.map((m) => '{$m}').join(', ')}',
                  style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
            ),
          if (isIOS && _channel == DispatchChannel.simSms)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('iOS shows the Messages composer for every contact. Tap Send each time.'),
            ),
          if (isAndroid && _channel == DispatchChannel.simSms && queue.length > 30)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('Android may ask to allow sending a large number of messages. Choose "Always allow".'),
            ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Start')),
        ],
      ),
    );
    return ok ?? false;
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text.rich(TextSpan(children: [
          TextSpan(text: '$k: ', style: const TextStyle(fontWeight: FontWeight.w600)),
          TextSpan(text: v),
        ])),
      );

  Future<ColumnMapping?> _showMappingSheet(ImportedTable table) {
    var m = ColumnGuesser.guess(table, _settings.countryCode);
    var useColumn = m.messageCol >= 0;
    var messageCol = m.messageCol >= 0 ? m.messageCol : 0;

    return showModalBottomSheet<ColumnMapping>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        final textTheme = Theme.of(ctx).textTheme;
        final headerItems = [
          for (var i = 0; i < table.headers.length; i++)
            DropdownMenuItem(value: i, child: Text(table.headers[i], overflow: TextOverflow.ellipsis)),
        ];
        final current = ColumnMapping(nameCol: m.nameCol, phoneCol: m.phoneCol, messageCol: useColumn ? messageCol : -1);

        Widget preview(List<String> row) {
          final phone = PhoneNormalizer.normalize(row[current.phoneCol], _settings.countryCode);
          final fields = _fieldsFor(table, row, current, phone);
          final tpl = current.messageCol >= 0 && row[current.messageCol].isNotEmpty ? row[current.messageCol] : _templateCtrl.text;
          final name = fields['name']!;
          return Card(
            child: ListTile(
              dense: true,
              title: Text('${name.isEmpty ? '—' : name}  ·  ${phone != null ? '+$phone' : '⚠ ${row[current.phoneCol]}'}'),
              subtitle: Text(TemplateEngine.render(tpl, fields), maxLines: 3, overflow: TextOverflow.ellipsis),
            ),
          );
        }

        return Padding(
          padding: EdgeInsets.fromLTRB(20, 0, 20, MediaQuery.of(ctx).viewInsets.bottom + 20),
          child: SingleChildScrollView(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Map columns', style: textTheme.titleLarge),
              const SizedBox(height: 4),
              Text('${table.fileName} · ${table.format} · ${table.rows.length} rows · ${table.headers.length} columns',
                  style: textTheme.bodySmall),
              for (final w in table.warnings)
                Container(
                  margin: const EdgeInsets.only(top: 8),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: Colors.amber.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(10)),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Icon(Icons.warning_amber_rounded, size: 18, color: Colors.amber),
                    const SizedBox(width: 8),
                    Expanded(child: Text(w, style: const TextStyle(fontSize: 12))),
                  ]),
                ),
              const SizedBox(height: 16),
              DropdownButtonFormField<int>(
                initialValue: m.phoneCol,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Phone number column *', prefixIcon: Icon(Icons.phone)),
                items: headerItems,
                onChanged: (v) => setSheet(() => m = ColumnMapping(nameCol: m.nameCol, phoneCol: v!, messageCol: m.messageCol)),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                initialValue: m.nameCol,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Name column → {name}', prefixIcon: Icon(Icons.person_outline)),
                items: [const DropdownMenuItem(value: -1, child: Text('— None —')), ...headerItems],
                onChanged: (v) => setSheet(() => m = ColumnMapping(nameCol: v!, phoneCol: m.phoneCol, messageCol: m.messageCol)),
              ),
              const SizedBox(height: 16),
              Text('Message source', style: textTheme.labelLarge),
              const SizedBox(height: 8),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, icon: Icon(Icons.edit_note), label: Text('Template')),
                  ButtonSegment(value: true, icon: Icon(Icons.view_column_outlined), label: Text('Column')),
                ],
                selected: {useColumn},
                onSelectionChanged: (s) => setSheet(() => useColumn = s.first),
              ),
              if (useColumn) ...[
                const SizedBox(height: 12),
                DropdownButtonFormField<int>(
                  initialValue: messageCol,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Message column (may contain {tags})'),
                  items: headerItems,
                  onChanged: (v) => setSheet(() => messageCol = v!),
                ),
              ],
              const SizedBox(height: 12),
              Text('Tags available in templates', style: textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final t in ['name', 'firstname', 'phone', ...table.headers])
                  Chip(label: Text('{$t}'), visualDensity: VisualDensity.compact),
              ]),
              const SizedBox(height: 12),
              Text('Preview', style: textTheme.labelLarge),
              const SizedBox(height: 6),
              for (final row in table.rows.take(3)) Padding(padding: const EdgeInsets.only(bottom: 6), child: preview(row)),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                  icon: const Icon(Icons.check),
                  label: Text('Import ${table.rows.length} rows'),
                  onPressed: () => Navigator.pop(ctx, current),
                ),
              ),
              const SizedBox(height: 4),
              Text('Numbers without "+" get country code +${_settings.countryCode} (change in Settings).',
                  style: textTheme.bodySmall),
            ]),
          ),
        );
      }),
    );
  }

  Future<void> _openSettings() async {
    final cc = TextEditingController(text: _settings.countryCode);
    final url = TextEditingController(text: _settings.gateway.url);
    final header = TextEditingController(text: _settings.gateway.authHeader);
    final secret = TextEditingController(text: _settings.gateway.authValue);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        return Padding(
          padding: EdgeInsets.fromLTRB(20, 0, 20, MediaQuery.of(ctx).viewInsets.bottom + 20),
          child: SingleChildScrollView(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Settings', style: Theme.of(ctx).textTheme.titleLarge),
              const SizedBox(height: 16),
              TextField(
                controller: cc,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                decoration: const InputDecoration(
                  labelText: 'Default country code',
                  prefixText: '+',
                  helperText: 'Applied on next import to numbers without "+".',
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('GSM-7 optimisation'),
                subtitle: const Text('Swap smart quotes/dashes for ASCII when that keeps an English SMS at 160 chars. Hindi/emoji untouched.'),
                value: _settings.gsmOptimize,
                onChanged: (v) => setSheet(() => _settings.gsmOptimize = v),
              ),
              if (isAndroid)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Delivery reports'),
                  subtitle: const Text('Ask the carrier for handset delivery confirmation.'),
                  value: _settings.deliveryReports,
                  onChanged: (v) => setSheet(() => _settings.deliveryReports = v),
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Remove duplicate numbers on import'),
                value: _settings.skipDuplicates,
                onChanged: (v) => setSheet(() => _settings.skipDuplicates = v),
              ),
              const Divider(height: 32),
              Text('HTTP SMS gateway', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 4),
              const Text('POSTs {"to","message","unicode"} as UTF-8 JSON. Use a DLT-registered provider for commercial traffic.',
                  style: TextStyle(fontSize: 12)),
              const SizedBox(height: 12),
              TextField(
                controller: url,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: 'Endpoint URL', hintText: 'https://api.provider.com/v1/sms'),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(flex: 2, child: TextField(controller: header, decoration: const InputDecoration(labelText: 'Auth header'))),
                const SizedBox(width: 8),
                Expanded(
                  flex: 3,
                  child: TextField(controller: secret, obscureText: true, decoration: const InputDecoration(labelText: 'Value', hintText: 'Bearer …')),
                ),
              ]),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () {
                    _settings.countryCode = cc.text.trim();
                    _settings.gateway
                      ..url = url.text.trim()
                      ..authHeader = header.text.trim().isEmpty ? 'Authorization' : header.text.trim()
                      ..authValue = secret.text;
                    Navigator.pop(ctx);
                  },
                  child: const Text('Save'),
                ),
              ),
            ]),
          ),
        );
      }),
    );
    if (mounted) setState(() {});
  }

  void _showContactDetails(ContactRecord c) {
    final msg = c.lastMessage ?? _composeFor(c);
    final info = SmsEncoder.analyze(msg);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(c.displayName, style: Theme.of(ctx).textTheme.titleLarge)),
            _Pill(text: c.status.label, color: c.status.color),
          ]),
          const SizedBox(height: 4),
          Text(c.phone != null ? '+${c.phone}  (source: ${c.rawPhone})' : 'Source: ${c.rawPhone}'),
          if (c.note != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(c.note!, style: TextStyle(color: c.status.color))),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: Theme.of(ctx).colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(12)),
            child: SelectableText(msg),
          ),
          const SizedBox(height: 6),
          Text('${info.encodingLabel} · ${info.units} units · ${info.parts} SMS · attempts: ${c.attempts}',
              style: Theme.of(ctx).textTheme.bodySmall),
          const SizedBox(height: 16),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton.icon(
              icon: const Icon(Icons.copy, size: 18),
              label: const Text('Copy'),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: msg));
                Navigator.pop(ctx);
              },
            ),
            if (!_running && c.status != DispatchStatus.skipped && c.status != DispatchStatus.pending)
              OutlinedButton.icon(
                icon: const Icon(Icons.restart_alt, size: 18),
                label: const Text('Mark pending'),
                onPressed: () {
                  setState(() {
                    c.status = DispatchStatus.pending;
                    c.note = null;
                  });
                  Navigator.pop(ctx);
                },
              ),
            if (!_running && (c.status == DispatchStatus.opened || c.status == DispatchStatus.unconfirmed))
              OutlinedButton.icon(
                icon: const Icon(Icons.error_outline, size: 18),
                label: const Text('Mark failed'),
                onPressed: () {
                  setState(() {
                    c.status = DispatchStatus.failed;
                    c.note = 'Marked failed manually';
                  });
                  Navigator.pop(ctx);
                },
              ),
          ]),
        ]),
      ),
    );
  }

  void _snack(String msg, {bool error = false, VoidCallback? action}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(msg),
      behavior: SnackBarBehavior.floating,
      backgroundColor: error ? Theme.of(context).colorScheme.error : null,
      action: action != null ? SnackBarAction(label: 'Open', onPressed: action) : null,
    ));
  }

  static String _fmtDuration(Duration d) {
    final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
    return h > 0 ? '${h}h ${m}m' : (m > 0 ? '${m}m ${s}s' : '${s}s');
  }

  // =========================================================================
  //  BUILD
  // =========================================================================

  @override
  Widget build(BuildContext context) {
    final stats = _stats();
    final visible = _filter == null ? _contacts : _contacts.where((c) => c.status == _filter).toList();

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 12,
        title: Row(children: [
          Container(
            padding: const EdgeInsets.all(7),
            decoration: BoxDecoration(
              gradient: const LinearGradient(colors: [kBrand, Color(0xFF14B8A6)]),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(Icons.bolt_rounded, color: Colors.white, size: 20),
          ),
          const SizedBox(width: 10),
          const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('VaniBlast Pro', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18)),
            Text('Unicode · Dual-SIM · WhatsApp', style: TextStyle(fontSize: 10.5)),
          ]),
        ]),
        actions: [
          IconButton(
            tooltip: 'Import CSV / Excel / JSON',
            icon: const Icon(Icons.upload_file),
            onPressed: _running || _importing ? null : _importFile,
          ),
          PopupMenuButton<String>(
            enabled: !_running,
            onSelected: (v) {
              switch (v) {
                case 'settings':
                  _openSettings();
                case 'reset':
                  _resetCampaign();
                case 'remap':
                  final t = _table;
                  if (t != null) {
                    _showMappingSheet(t).then((m) {
                      if (m != null) _applyMapping(t, m);
                    });
                  }
                case 'clear':
                  setState(() {
                    _contacts = [];
                    _table = null;
                    _mapping = null;
                  });
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'settings', child: ListTile(leading: Icon(Icons.settings_outlined), title: Text('Settings'))),
              if (_table != null) const PopupMenuItem(value: 'remap', child: ListTile(leading: Icon(Icons.tune), title: Text('Re-map columns'))),
              if (_contacts.isNotEmpty) ...[
                const PopupMenuItem(value: 'reset', child: ListTile(leading: Icon(Icons.restart_alt), title: Text('Reset campaign'))),
                const PopupMenuItem(value: 'clear', child: ListTile(leading: Icon(Icons.delete_outline), title: Text('Clear list'))),
              ],
            ],
          ),
        ],
      ),
      body: Column(children: [
        _ProgressHeader(
          stats: stats,
          running: _running,
          stopping: _stopping,
          processed: _processed,
          queueSize: _queueSize,
          remainingText: _fmtDuration(Duration(seconds: ((_queueSize - _processed) * _delaySeconds).round())),
          onStop: _stopCampaign,
        ),
        if (_importing) const LinearProgressIndicator(),
        Expanded(
          child: CustomScrollView(slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              sliver: SliverList.list(children: [
                _buildControlsCard(),
                const SizedBox(height: 12),
                _buildComposerCard(),
                const SizedBox(height: 12),
                if (_contacts.isNotEmpty) _buildFilterChips(stats),
              ]),
            ),
            if (_contacts.isEmpty)
              SliverFillRemaining(hasScrollBody: false, child: _buildEmptyState())
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                sliver: SliverList.builder(
                  itemCount: visible.length,
                  itemBuilder: (_, i) => _ContactTile(contact: visible[i], onTap: () => _showContactDetails(visible[i])),
                ),
              ),
          ]),
        ),
      ]),
      bottomNavigationBar: _contacts.isEmpty ? null : _buildActionBar(stats),
    );
  }

  Widget _buildControlsCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<DispatchChannel>(
              segments: [
                for (final ch in DispatchChannel.values) ButtonSegment(value: ch, icon: Icon(ch.icon), label: Text(ch.label)),
              ],
              selected: {_channel},
              onSelectionChanged: _running ? null : (s) => setState(() => _channel = s.first),
            ),
          ),
          const SizedBox(height: 12),
          if (_channel == DispatchChannel.simSms) _buildSimSelector(),
          if (_channel == DispatchChannel.gateway)
            _InfoLine(
              icon: _settings.gateway.isConfigured ? Icons.check_circle_outline : Icons.link_off,
              text: _settings.gateway.isConfigured
                  ? 'Gateway: ${Uri.parse(_settings.gateway.url).host}'
                  : 'No gateway configured — tap to open Settings',
              onTap: _running ? null : _openSettings,
            ),
          if (_channel == DispatchChannel.whatsapp)
            const _InfoLine(
              icon: Icons.touch_app_outlined,
              text: 'Assisted mode: each chat opens pre-filled. Tap Send in WhatsApp and come back; '
                  'the next chat opens after the delay.',
            ),
          const SizedBox(height: 8),
          Row(children: [
            const Icon(Icons.timer_outlined, size: 20),
            const SizedBox(width: 8),
            Text('Delay ${_delaySeconds.toStringAsFixed(1)} s', style: const TextStyle(fontWeight: FontWeight.w600)),
            Expanded(
              child: Slider(
                value: _delaySeconds,
                min: 0.5,
                max: 5.0,
                divisions: 9,
                label: '${_delaySeconds.toStringAsFixed(1)} s',
                onChanged: _running ? null : (v) => setState(() => _delaySeconds = v),
              ),
            ),
          ]),
        ]),
      ),
    );
  }

  Widget _buildSimSelector() {
    if (isIOS) {
      return _InfoLine(
        icon: Icons.sim_card_outlined,
        text: '${_sims.isEmpty ? 'No' : _sims.length} cellular line(s). iOS sends from the line chosen in Messages '
            '(Settings › Messages); apps cannot override it.',
      );
    }
    final selectable = _sims.where((s) => s.selectable).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      DropdownButtonFormField<int>(
        key: ValueKey('sim-${selectable.length}-$_simSlot'),
        initialValue: selectable.any((s) => s.slotIndex == _simSlot) ? _simSlot : -1,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Send from', prefixIcon: Icon(Icons.sim_card_outlined)),
        items: [
          const DropdownMenuItem(value: -1, child: Text('System default SMS SIM')),
          for (final s in selectable) DropdownMenuItem(value: s.slotIndex, child: Text(s.label, overflow: TextOverflow.ellipsis)),
        ],
        onChanged: _running ? null : (v) => setState(() => _simSlot = v ?? -1),
      ),
      if (_simNotice != null)
        TextButton.icon(
          icon: const Icon(Icons.refresh, size: 18),
          label: Text(_simNotice!),
          onPressed: _running ? null : () => _loadSims(requestPermission: true),
        ),
    ]);
  }

  Widget _buildComposerCard() {
    final scheme = Theme.of(context).colorScheme;
    final sample = _contacts.firstWhere(
      (c) => c.phone != null,
      orElse: () => ContactRecord(
        id: -1,
        name: 'Ananya Sharma',
        rawPhone: '9876543210',
        phone: '919876543210',
        fields: const {'name': 'Ananya Sharma', 'firstname': 'Ananya', 'phone': '+919876543210'},
      ),
    );
    final missing = <String>{};
    final preview = _composeFor(sample, missing: missing);
    final info = SmsEncoder.analyze(preview);
    final table = _table;
    final mapping = _mapping;
    final messageColumn = (table != null && mapping != null && mapping.messageCol >= 0) ? table.headers[mapping.messageCol] : null;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.edit_note),
            const SizedBox(width: 8),
            Text('Message template', style: Theme.of(context).textTheme.titleMedium),
          ]),
          const SizedBox(height: 10),
          TextField(
            controller: _templateCtrl,
            enabled: !_running,
            minLines: 3,
            maxLines: 8,
            keyboardType: TextInputType.multiline,
            decoration: const InputDecoration(hintText: 'Hi {name|there}, your order {Order ID} is ready.'),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final t in ['name', 'firstname', 'phone', ...?table?.headers])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ActionChip(
                    label: Text('{$t}'),
                    visualDensity: VisualDensity.compact,
                    onPressed: _running ? null : () => _insertTag(t),
                  ),
                ),
            ]),
          ),
          if (messageColumn != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('Column "$messageColumn" overrides this template where filled.',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
            ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: scheme.primaryContainer.withValues(alpha: 0.35), borderRadius: BorderRadius.circular(12)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Preview · ${sample.displayName}', style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant)),
              const SizedBox(height: 4),
              Text(preview.isEmpty ? '—' : preview),
            ]),
          ),
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            _Pill(text: info.encodingLabel, color: info.isUnicode ? const Color(0xFF7C3AED) : kBrand),
            if (_channel.isSms) _Pill(text: '${info.parts} SMS', color: info.parts > 1 ? const Color(0xFFD97706) : kBrand),
            Text('${info.units} ${info.isUnicode ? 'UTF-16 units' : 'chars'} · ${info.remaining} left in part',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
          ]),
          if (missing.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('Unknown tag(s): ${missing.map((m) => '{$m}').join(', ')}', style: TextStyle(fontSize: 12, color: scheme.error)),
            ),
        ]),
      ),
    );
  }

  void _insertTag(String tag) {
    final text = _templateCtrl.text;
    final sel = _templateCtrl.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final insert = '{$tag}';
    _templateCtrl.value = TextEditingValue(
      text: text.replaceRange(start, end, insert),
      selection: TextSelection.collapsed(offset: start + insert.length),
    );
    setState(() {});
  }

  Widget _buildFilterChips(_Stats s) {
    int count(DispatchStatus st) => _contacts.where((c) => c.status == st).length;
    final entries = <(DispatchStatus?, String, int)>[
      (null, 'All', s.total),
      (DispatchStatus.pending, 'Pending', count(DispatchStatus.pending)),
      (DispatchStatus.sent, 'Sent', count(DispatchStatus.sent)),
      (DispatchStatus.delivered, 'Delivered', count(DispatchStatus.delivered)),
      (DispatchStatus.opened, 'Opened', s.opened),
      (DispatchStatus.unconfirmed, 'Unconfirmed', s.unconfirmed),
      (DispatchStatus.cancelled, 'Cancelled', count(DispatchStatus.cancelled)),
      (DispatchStatus.failed, 'Failed', s.failed),
      (DispatchStatus.skipped, 'Invalid', s.invalid),
    ];
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(children: [
        for (final (status, label, n) in entries)
          if (status == null || n > 0)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ChoiceChip(
                label: Text('$label $n'),
                selected: _filter == status,
                onSelected: (_) => setState(() => _filter = status),
              ),
            ),
      ]),
    );
  }

  Widget _buildEmptyState() {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(Icons.campaign_outlined, size: 64, color: scheme.outline),
        const SizedBox(height: 12),
        Text('No broadcast list loaded', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text('CSV (UTF-8 / UTF-16 / ANSI), Excel .xlsx, TSV or JSON',
            textAlign: TextAlign.center, style: TextStyle(color: scheme.onSurfaceVariant)),
        const SizedBox(height: 16),
        FilledButton.icon(onPressed: _importing ? null : _importFile, icon: const Icon(Icons.upload_file), label: const Text('Import contacts')),
      ]),
    );
  }

  Widget _buildActionBar(_Stats s) {
    final scheme = Theme.of(context).colorScheme;
    final pendingCount = _contacts.where((c) => c.status.needsSend).length;
    return Container(
      decoration: BoxDecoration(color: scheme.surface, border: Border(top: BorderSide(color: scheme.outlineVariant))),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: SafeArea(
        top: false,
        child: Row(children: [
          if (s.failed > 0 && !_running) ...[
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(foregroundColor: scheme.error, padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 14)),
              onPressed: () => _startCampaign(retryFailedOnly: true),
              icon: const Icon(Icons.replay),
              label: Text('Retry ${s.failed}'),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: _running
                ? FilledButton.icon(
                    style: FilledButton.styleFrom(backgroundColor: scheme.error, padding: const EdgeInsets.symmetric(vertical: 14)),
                    onPressed: _stopping ? null : _stopCampaign,
                    icon: const Icon(Icons.stop_circle_outlined),
                    label: Text(_stopping ? 'Stopping…' : 'Stop'),
                  )
                : FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: _channel == DispatchChannel.whatsapp ? const Color(0xFF16A34A) : null,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed: pendingCount == 0 ? null : () => _startCampaign(),
                    icon: Icon(_channel.icon),
                    label: Text('Start ${_channel.label} · $pendingCount'),
                  ),
          ),
        ]),
      ),
    );
  }
}

// =============================================================================
//  WIDGETS
// =============================================================================

class _ProgressHeader extends StatelessWidget {
  const _ProgressHeader({
    required this.stats,
    required this.running,
    required this.stopping,
    required this.processed,
    required this.queueSize,
    required this.remainingText,
    required this.onStop,
  });

  final _Stats stats;
  final bool running;
  final bool stopping;
  final int processed;
  final int queueSize;
  final String remainingText;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(children: [
          Row(children: [
            _StatTile('Total', stats.total, const Color(0xFF475569), Icons.groups_outlined),
            _StatTile('Sent', stats.sent, kBrand, Icons.done_all),
            _StatTile('Opened', stats.opened, const Color(0xFF16A34A), Icons.open_in_new),
            _StatTile('Failed', stats.failed, const Color(0xFFDC2626), Icons.error_outline),
            _StatTile('Pending', stats.pending, const Color(0xFF64748B), Icons.schedule),
          ]),
          if (running) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(value: queueSize == 0 ? null : processed / queueSize, minHeight: 8),
            ),
            const SizedBox(height: 6),
            Row(children: [
              Expanded(
                child: Text(
                  stopping ? 'Stopping after current message…' : '$processed / $queueSize processed · ~$remainingText left',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                ),
              ),
              TextButton(onPressed: stopping ? null : onStop, child: const Text('STOP')),
            ]),
          ],
        ]),
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile(this.label, this.value, this.color, this.icon);
  final String label;
  final int value;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 3),
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(12)),
        child: Column(children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(height: 2),
          FittedBox(child: Text('$value', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: color))),
          Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w500, color: color)),
        ]),
      ),
    );
  }
}

class _ContactTile extends StatelessWidget {
  const _ContactTile({required this.contact, required this.onTap});
  final ContactRecord contact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final c = contact;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Card(
        child: ListTile(
          onTap: onTap,
          leading: CircleAvatar(
            backgroundColor: c.status.color.withValues(alpha: 0.12),
            child: c.status == DispatchStatus.sending
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : Text('${c.id + 1}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.status.color)),
          ),
          title: Text(c.displayName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text(
            [c.phone != null ? '+${c.phone}' : c.rawPhone, if (c.note != null) c.note!].join(' · '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: c.status == DispatchStatus.failed ? scheme.error : scheme.onSurfaceVariant),
          ),
          trailing: _Pill(text: c.status.label, color: c.status.color),
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.text, required this.color});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(20)),
      child: Text(text, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w700)),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine({required this.icon, required this.text, this.onTap});
  final IconData icon;
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: scheme.secondaryContainer.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(12)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 20, color: scheme.onSecondaryContainer),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, color: scheme.onSecondaryContainer))),
        ]),
      ),
    );
  }
}
