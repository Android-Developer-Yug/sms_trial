// =============================================================================
// VaniBlast Pro – Enterprise bulk broadcast (SMS · WhatsApp · HTTP gateway)
// =============================================================================
//
// Native bridge contract (MUST match MainActivity.kt and AppDelegate.swift):
//
//   Channel: "com.vaniblast.pro/messaging"
//
//   Dart → native
//     getSimCards()  → List<Map>{slotIndex, subscriptionId, displayName,
//                                carrierName, isDefaultSms, selectable}
//     canSendText()  → bool                       (iOS only)
//     sendSms({requestId, phone, message, simSlot, subscriptionId,
//              deliveryReport, timeoutMs})
//                    → Map{status: sent|unconfirmed|cancelled, parts, encoding}
//                    or PlatformException(code: PERMISSION_DENIED |
//                       SIM_NOT_AVAILABLE | NO_TELEPHONY | SMS_UNAVAILABLE |
//                       SEND_FAILED | BUSY | APP_NOT_ACTIVE | INVALID_ARGS …)
//
//   native → Dart (Android only)
//     onSmsDelivered({requestId, delivered, status})
//
// Strings cross the channel through StandardMessageCodec, which encodes Dart
// strings as UTF-8 and decodes them into java.lang.String / Swift String
// without loss. Hindi, Tamil, Telugu, smart quotes and emoji therefore reach
// the radio layer byte-for-byte intact. The only place text can still turn
// into "????" is file decoding, which UniversalImporter handles explicitly.
// =============================================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:csv/csv.dart';
// Prefixed: the excel package exports its own TextSpan/Border/etc. which would
// clash with Flutter's widgets library.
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

// =============================================================================
// App shell / Material 3 theme
// =============================================================================

const _brandSeed = Color(0xFF0F766E);
const _brandName = 'VaniBlast';
const _brandTagline = 'Unicode bulk broadcast · SMS · WhatsApp · Gateway';
const _brandGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [Color(0xFF0B4F4A), Color(0xFF0F766E), Color(0xFF14B8A6)],
);
const _successColor = Color(0xFF22C55E);
const _openedColor = Color(0xFF60A5FA);
const _warnColor = Color(0xFFF59E0B);
const _failColor = Color(0xFFF87171);

class VaniBlastApp extends StatelessWidget {
  const VaniBlastApp({super.key});

  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness b) => ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(seedColor: _brandSeed, brightness: b),
          cardTheme: const CardThemeData(
            elevation: 0,
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
          ),
          inputDecorationTheme: const InputDecorationTheme(
            border: OutlineInputBorder(),
            isDense: true,
          ),
        );

    return MaterialApp(
      title: 'VaniBlast Pro',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      home: const DashboardScreen(),
    );
  }
}

// =============================================================================
// Domain models
// =============================================================================

enum Channel { sms, whatsapp, gateway }

extension ChannelX on Channel {
  String get label => switch (this) {
        Channel.sms => 'SIM SMS',
        Channel.whatsapp => 'WhatsApp',
        Channel.gateway => 'Gateway',
      };
  IconData get icon => switch (this) {
        Channel.sms => Icons.sim_card_outlined,
        Channel.whatsapp => Icons.chat_outlined,
        Channel.gateway => Icons.cloud_upload_outlined,
      };
}

enum SendStatus {
  pending,
  sending,
  sent, //        radio / gateway accepted the message
  delivered, //   Android delivery report received
  opened, //      WhatsApp chat opened with pre-filled text (user taps Send)
  unconfirmed, // handed to SmsManager but radio never reported back
  cancelled, //   iOS composer cancelled by the user
  failed,
}

extension SendStatusX on SendStatus {
  String get label => switch (this) {
        SendStatus.pending => 'Pending',
        SendStatus.sending => 'Sending…',
        SendStatus.sent => 'Sent',
        SendStatus.delivered => 'Delivered',
        SendStatus.opened => 'Opened',
        SendStatus.unconfirmed => 'Unconfirmed',
        SendStatus.cancelled => 'Cancelled',
        SendStatus.failed => 'Failed',
      };

  Color color(ColorScheme cs) => switch (this) {
        SendStatus.pending => cs.outline,
        SendStatus.sending => cs.primary,
        SendStatus.sent => const Color(0xFF16A34A),
        SendStatus.delivered => const Color(0xFF15803D),
        SendStatus.opened => const Color(0xFF2563EB),
        SendStatus.unconfirmed => const Color(0xFFD97706),
        SendStatus.cancelled => const Color(0xFFB45309),
        SendStatus.failed => cs.error,
      };

  /// Statuses that "Retry Failed Only" re-queues. `unconfirmed` is excluded on
  /// purpose: the SMS may well have gone out, and a retry would double-send.
  bool get isRetryable => this == SendStatus.failed || this == SendStatus.cancelled;

  bool get isSuccess => this == SendStatus.sent || this == SendStatus.delivered;
}

class Contact {
  Contact({
    required this.id,
    required this.name,
    required this.rawPhone,
    required this.digits,
    required this.fields,
  });

  final int id;
  final String name;
  final String rawPhone;

  /// Normalised international number, digits only (e.g. "919876543210").
  final String digits;

  /// Row values keyed by normalised column name – used by the template engine.
  final Map<String, String> fields;

  String message = '';
  SendStatus status = SendStatus.pending;
  String? error;
  int attempts = 0;
  int? parts;
  String? encoding;

  /// SMS destination: `+{cc}{number}` when we know the country code.
  String get smsNumber => digits.length > 10 ? '+$digits' : digits;

  /// WhatsApp needs the full international number with no "+" or spaces.
  String get waNumber => digits;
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

  factory SimCard.fromMap(Map<dynamic, dynamic> m) => SimCard(
        slotIndex: (m['slotIndex'] as num?)?.toInt() ?? -1,
        subscriptionId: (m['subscriptionId'] as num?)?.toInt() ?? -1,
        displayName: (m['displayName'] ?? '').toString(),
        carrierName: (m['carrierName'] ?? '').toString(),
        isDefaultSms: m['isDefaultSms'] == true,
        selectable: m['selectable'] != false,
      );

  /// 0-based physical/eSIM slot. UI shows slotIndex + 1 ("SIM 1", "SIM 2").
  final int slotIndex;

  /// Android subscription id – what SmsManager actually needs. Not equal to
  /// slotIndex; it changes whenever a new SIM is inserted.
  final int subscriptionId;
  final String displayName;
  final String carrierName;
  final bool isDefaultSms;

  /// false on iOS: the OS picks the line, the dropdown is informational.
  final bool selectable;

  String get label {
    final carrier = carrierName.isNotEmpty && carrierName != displayName ? ' · $carrierName' : '';
    return 'SIM ${slotIndex + 1} – $displayName$carrier';
  }
}

class GatewayConfig {
  String url = '';
  String bearerToken = '';
  bool get isConfigured => Uri.tryParse(url)?.hasScheme == true;
}

/// Column mapping chosen in the bottom sheet.
class ColumnMapping {
  ColumnMapping({
    required this.nameCol,
    required this.phoneCol,
    required this.messageCol,
    required this.template,
    required this.countryCode,
    required this.skipDuplicates,
  });

  int? nameCol; //    null → no name column
  int phoneCol;
  int? messageCol; // null → use the typed template
  String template;
  String countryCode;
  bool skipDuplicates;
}

// =============================================================================
// Universal importer – CSV / XLSX / JSON with byte-level Unicode decoding
// =============================================================================

class ImportException implements Exception {
  ImportException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ImportedTable {
  ImportedTable({
    required this.fileName,
    required this.headers,
    required this.rows,
    required this.warnings,
  });

  final String fileName;
  final List<String> headers;
  final List<List<String>> rows;
  final List<String> warnings;
}

class UniversalImporter {
  static const supportedExtensions = ['csv', 'txt', 'xlsx', 'xls', 'json'];

  static Future<ImportedTable> load(PlatformFile file) async {
    final Uint8List bytes = file.bytes ??
        (file.path != null
            ? await File(file.path!).readAsBytes()
            : throw ImportException('Could not read "${file.name}".'));
    if (bytes.isEmpty) throw ImportException('"${file.name}" is empty.');

    final ext = (file.extension ?? file.name.split('.').last).toLowerCase();
    final warnings = <String>[];

    final List<List<String>> grid = switch (ext) {
      'xlsx' || 'xls' => _parseExcel(bytes, ext),
      'json' => _parseJson(decodeText(bytes, warnings)),
      'csv' || 'txt' => _parseCsv(decodeText(bytes, warnings)),
      _ => throw ImportException(
          'Unsupported file type ".$ext". Use CSV, XLSX or JSON.'),
    };

    // Drop rows that are entirely blank (Excel often carries hundreds of them).
    final cleaned = grid.where((r) => r.any((c) => c.trim().isNotEmpty)).toList();
    if (cleaned.length < 2) {
      throw ImportException('No data rows found – the first row must be a header row.');
    }

    final width = cleaned.map((r) => r.length).reduce(math.max);
    final headers = List<String>.generate(width, (i) {
      final h = i < cleaned.first.length ? cleanCell(cleaned.first[i]) : '';
      return h.isEmpty ? 'Column ${i + 1}' : h;
    });
    final rows = cleaned
        .skip(1)
        .map((r) => List<String>.generate(width, (i) => i < r.length ? cleanCell(r[i]) : ''))
        .toList();

    return ImportedTable(fileName: file.name, headers: headers, rows: rows, warnings: warnings);
  }

  /// Byte-level text decoding.
  ///  1. Honour BOMs: UTF-8 (EF BB BF), UTF-16 LE (FF FE), UTF-16 BE (FE FF).
  ///     Excel's "Unicode Text" export is UTF-16 LE – decoding it as UTF-8 is
  ///     the classic source of "????" for Devanagari.
  ///  2. Otherwise decode as STRICT UTF-8 so invalid input is detected rather
  ///     than silently mangled.
  ///  3. If strict decoding fails (file saved as ANSI / Windows-1252), fall
  ///     back to lenient decoding and tell the user how to re-save the file.
  static String decodeText(Uint8List b, List<String> warnings) {
    if (b.length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) {
      return utf8.decode(b.sublist(3), allowMalformed: true);
    }
    if (b.length >= 2 && b[0] == 0xFF && b[1] == 0xFE) return _utf16(b, 2, littleEndian: true);
    if (b.length >= 2 && b[0] == 0xFE && b[1] == 0xFF) return _utf16(b, 2, littleEndian: false);

    // BOM-less UTF-16 heuristic: ASCII-heavy UTF-16 has a NUL in every other byte.
    if (b.length >= 4 && b[1] == 0 && b[3] == 0 && b[0] != 0) {
      return _utf16(b, 0, littleEndian: true);
    }
    if (b.length >= 4 && b[0] == 0 && b[2] == 0 && b[1] != 0) {
      return _utf16(b, 0, littleEndian: false);
    }

    try {
      return utf8.decode(b);
    } on FormatException {
      final text = utf8.decode(b, allowMalformed: true);
      final broken = '�'.allMatches(text).length;
      warnings.add(
        '$broken character(s) were not valid UTF-8 and show as �. '
        'The file was probably saved as ANSI. In Excel use '
        'File › Save As › "CSV UTF-8 (Comma delimited)".',
      );
      return text;
    }
  }

  static String _utf16(Uint8List b, int offset, {required bool littleEndian}) {
    final units = <int>[];
    for (var i = offset; i + 1 < b.length; i += 2) {
      units.add(littleEndian ? b[i] | (b[i + 1] << 8) : (b[i] << 8) | b[i + 1]);
    }
    // String.fromCharCodes keeps surrogate pairs together → emoji survive.
    return String.fromCharCodes(units);
  }

  /// Removes BOM / zero-width no-break space and outer whitespace.
  /// ZWJ (U+200D) and ZWNJ (U+200C) are kept – Indic conjuncts and emoji
  /// sequences need them.
  static String cleanCell(String s) => s.replaceAll('﻿', '').trim();

  static List<List<String>> _parseCsv(String text) {
    // Normalise line endings so the parser sees a single EOL style.
    final normalised = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final firstLine = normalised.split('\n').firstWhere((l) => l.trim().isNotEmpty, orElse: () => '');

    // Delimiter detection on the header row: comma, semicolon (EU Excel), tab.
    const candidates = [',', ';', '\t', '|'];
    var delimiter = ',';
    var best = 0;
    for (final d in candidates) {
      final n = d.allMatches(firstLine).length;
      if (n > best) {
        best = n;
        delimiter = d;
      }
    }

    final rows = CsvToListConverter(
      fieldDelimiter: delimiter,
      eol: '\n',
      // Keep everything as text: number parsing strips leading zeros and "+"
      // from phone numbers and turns long numbers into doubles.
      shouldParseNumbers: false,
      allowInvalid: true,
    ).convert(normalised);

    return rows.map((r) => r.map((c) => c?.toString() ?? '').toList()).toList();
  }

  static List<List<String>> _parseExcel(Uint8List bytes, String ext) {
    final xl.Excel book;
    try {
      book = xl.Excel.decodeBytes(bytes);
    } catch (_) {
      // The `excel` package reads OOXML (.xlsx, a ZIP of XML). Legacy .xls is
      // the binary BIFF8 format which no maintained pure-Dart package parses.
      throw ImportException(ext == 'xls'
          ? 'Legacy .xls (Excel 97-2003) files cannot be read. Open the file in '
              'Excel or Google Sheets and save it as .xlsx or "CSV UTF-8".'
          : 'This Excel file could not be opened (corrupt or password-protected).');
    }

    for (final name in book.tables.keys) {
      final sheet = book.tables[name]!;
      final rows = sheet.rows.map((r) => r.map(_excelCellToString).toList()).toList();
      if (rows.where((r) => r.any((c) => c.trim().isNotEmpty)).length >= 2) return rows;
    }
    throw ImportException('All sheets in this workbook are empty.');
  }

  static String _excelCellToString(xl.Data? cell) {
    final v = cell?.value;
    if (v == null) return '';
    if (v is xl.TextCellValue) return v.value.toString(); // rich text → plain
    if (v is xl.IntCellValue) return v.value.toString();
    if (v is xl.DoubleCellValue) {
      // Phone numbers stored as numbers come back as 9.19876543210E11.
      final d = v.value;
      return d == d.truncateToDouble() && d.abs() < 1e15 ? d.toStringAsFixed(0) : d.toString();
    }
    if (v is xl.BoolCellValue) return v.value ? 'TRUE' : 'FALSE';
    if (v is xl.DateCellValue) {
      return '${v.year.toString().padLeft(4, '0')}-${v.month.toString().padLeft(2, '0')}-'
          '${v.day.toString().padLeft(2, '0')}';
    }
    // FormulaCellValue returns the formula text (the package does not
    // evaluate formulas). Time/DateTime use their toString().
    return v.toString();
  }

  static List<List<String>> _parseJson(String text) {
    final dynamic root;
    try {
      root = jsonDecode(text);
    } on FormatException catch (e) {
      throw ImportException('Invalid JSON: ${e.message}');
    }

    // Accept: [ {...}, ... ] | [ [..header..], [..row..] ] | { "contacts": [ ... ] }
    dynamic list = root;
    if (root is Map) {
      const preferred = ['contacts', 'data', 'items', 'records', 'rows', 'results'];
      list = preferred.map((k) => root[k]).firstWhere((v) => v is List,
          orElse: () => root.values.firstWhere((v) => v is List, orElse: () => null));
    }
    if (list is! List || list.isEmpty) {
      throw ImportException('JSON must be an array of contacts (or an object containing one).');
    }

    String str(dynamic v) {
      if (v == null) return '';
      if (v is num) return v == v.truncate() && v.abs() < 1e15 ? v.toInt().toString() : v.toString();
      if (v is Map || v is List) return jsonEncode(v);
      return v.toString();
    }

    if (list.first is List) {
      return list.map<List<String>>((r) => (r as List).map(str).toList()).toList();
    }

    // Array of objects → union of keys in first-seen order becomes the header.
    final headers = <String>[];
    for (final item in list) {
      if (item is Map) {
        for (final k in item.keys) {
          if (!headers.contains(k.toString())) headers.add(k.toString());
        }
      }
    }
    return [
      headers,
      for (final item in list)
        if (item is Map) [for (final h in headers) str(item[h])],
    ];
  }
}

// =============================================================================
// Template engine + phone normalisation + SMS segment calculator
// =============================================================================

class TemplateEngine {
  static final _tag = RegExp(r'\{\s*([^{}]+?)\s*\}');
  static final _nonWord = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

  /// "First Name", "first_name", "FIRST-NAME" → "firstname". Unicode-aware so
  /// Hindi headers such as "नाम" work as tags too.
  static String normaliseKey(String k) => k.toLowerCase().replaceAll(_nonWord, '');

  static Set<String> tagsIn(String template) =>
      _tag.allMatches(template).map((m) => m.group(1)!).toSet();

  /// Replaces {tag} with the row value. Unknown tags are left untouched so the
  /// preview makes typos obvious instead of silently sending blanks.
  static String render(String template, Map<String, String> fields) =>
      template.replaceAllMapped(_tag, (m) => fields[normaliseKey(m.group(1)!)] ?? m.group(0)!);
}

class PhoneUtils {
  /// Returns digits-only international number, or null when invalid.
  ///   "+91 98765-43210" → 919876543210
  ///   "0091 9876543210" → 919876543210
  ///   "09876543210"     → 919876543210 (cc = 91)
  ///   "9876543210"      → 919876543210 (cc = 91)
  static String? normalise(String raw, String countryCode) {
    var s = raw.trim().replaceAll(RegExp(r'[^\d+]'), '');
    if (s.startsWith('00')) s = '+${s.substring(2)}';
    final cc = countryCode.replaceAll(RegExp(r'\D'), '');
    String digits;
    if (s.startsWith('+')) {
      digits = s.substring(1).replaceAll('+', '');
    } else {
      digits = s.replaceAll('+', '');
      if (cc.isNotEmpty) {
        if (digits.startsWith('0')) digits = digits.replaceFirst(RegExp(r'^0+'), '');
        if (digits.length <= 10) digits = '$cc$digits';
      }
    }
    return digits.length >= 8 && digits.length <= 15 ? digits : null;
  }
}

class SmsInfo {
  const SmsInfo(this.encoding, this.units, this.segments);
  final String encoding; // GSM-7 | UCS-2
  final int units;
  final int segments;
}

class SmsCalculator {
  // GSM 03.38 default alphabet (1 septet each).
  static final Set<int> _basic = (r'''@£$¥èéùìòÇØøÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà''' '\n\r')
      .runes
      .toSet();
  // Extension table (escape + char = 2 septets).
  static final Set<int> _ext = '^{}\\[~]|€\f'.runes.toSet();

  /// Mirrors Android's SmsMessage.calculateLength(): any non-GSM character
  /// switches the whole message to UCS-2 (70 / 67 per part).
  static SmsInfo analyse(String text) {
    var septets = 0;
    for (final r in text.runes) {
      if (_basic.contains(r)) {
        septets += 1;
      } else if (_ext.contains(r)) {
        septets += 2;
      } else {
        final units = text.length; // UTF-16 code units == UCS-2 slots
        return SmsInfo('UCS-2', units, units <= 70 ? 1 : (units / 67).ceil());
      }
    }
    return SmsInfo('GSM-7', septets, septets <= 160 ? 1 : (septets / 153).ceil());
  }
}

// =============================================================================
// Native bridge
// =============================================================================

class MessagingBridge {
  static const _channel = MethodChannel('com.vaniblast.pro/messaging');

  static void setDeliveryHandler(void Function(String requestId, bool delivered) onDelivered) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSmsDelivered') {
        final a = Map<String, dynamic>.from(call.arguments as Map);
        onDelivered(a['requestId'] as String, a['delivered'] == true);
      }
      return null;
    });
  }

  static Future<List<SimCard>> getSimCards() async {
    final list = await _channel.invokeListMethod<dynamic>('getSimCards') ?? const [];
    return list.map((e) => SimCard.fromMap(e as Map)).toList();
  }

  static Future<bool> canSendText() async {
    if (!Platform.isIOS) return true;
    return await _channel.invokeMethod<bool>('canSendText') ?? false;
  }

  /// Completes when the radio (Android) or the composer (iOS) has reported back.
  static Future<Map<String, dynamic>> sendSms({
    required String requestId,
    required String phone,
    required String message,
    required int simSlot,
    required int subscriptionId,
    required bool deliveryReport,
  }) async {
    final res = await _channel.invokeMapMethod<String, dynamic>('sendSms', {
      'requestId': requestId,
      'phone': phone,
      'message': message,
      'simSlot': simSlot, //             -1 = system default SMS SIM
      'subscriptionId': subscriptionId, // -1 = resolve from simSlot natively
      'deliveryReport': deliveryReport,
      'timeoutMs': 60000,
    });
    return res ?? const {'status': 'unconfirmed'};
  }
}

class GatewaySender {
  /// Generic JSON POST:  {"to": "+91…", "message": "…", "requestId": "…"}
  /// Body is sent as UTF-8 with an explicit charset so Indic text and emoji
  /// survive proxies. Adapt the payload to your provider (MSG91, Twilio,
  /// Gupshup, an in-house DLT-registered gateway, …) on the server side.
  static Future<void> send(GatewayConfig cfg, Contact c, String requestId) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.postUrl(Uri.parse(cfg.url));
      req.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
      if (cfg.bearerToken.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${cfg.bearerToken}');
      }
      req.add(utf8.encode(jsonEncode({'to': c.smsNumber, 'message': c.message, 'requestId': requestId})));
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
// Dashboard
// =============================================================================

enum ListFilter { all, pending, success, opened, failed }

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> with WidgetsBindingObserver {
  // ----- data -----
  ImportedTable? _table;
  ColumnMapping? _mapping;
  List<Contact> _contacts = [];
  final Map<String, Contact> _byRequestId = {};

  // ----- settings -----
  Channel _channel = Platform.isIOS ? Channel.whatsapp : Channel.sms;
  double _delaySeconds = 2.0;
  List<SimCard> _sims = [];
  int _simSlot = -1; // -1 = system default
  bool _deliveryReports = false;
  final GatewayConfig _gateway = GatewayConfig();
  ListFilter _filter = ListFilter.all;

  // ----- run state -----
  bool _running = false;
  bool _paused = false;
  bool _stopRequested = false;
  bool _appInBackground = false;
  int _runTotal = 0;
  int _runDone = 0;
  bool _lastRunWasRetry = false;
  String? _currentName;
  final Stopwatch _runClock = Stopwatch();
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    MessagingBridge.setDeliveryHandler(_onDelivered);
    _loadSims(requestPermission: false);
  }

  @override
  void dispose() {
    _ticker?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Remaining-time estimate from the average time per processed contact.
  Duration? get _eta {
    if (!_running || _runDone == 0 || _runDone >= _runTotal) return null;
    final perItem = _runClock.elapsed.inMilliseconds / _runDone;
    return Duration(milliseconds: (perItem * (_runTotal - _runDone)).round());
  }

  void _togglePause() {
    setState(() {
      _paused = !_paused;
      _paused ? _runClock.stop() : _runClock.start();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Used by the WhatsApp engine to wait until the user comes back from
    // WhatsApp before opening the next chat (Android 10+ blocks activity
    // launches from the background, and iOS suspends us anyway).
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _appInBackground = true;
    } else if (state == AppLifecycleState.resumed) {
      _appInBackground = false;
    }
  }

  // ---------------------------------------------------------------------------
  // Counters
  // ---------------------------------------------------------------------------

  int _count(bool Function(SendStatus s) test) => _contacts.where((c) => test(c.status)).length;
  int get _sentCount => _count((s) => s.isSuccess);
  int get _openedCount => _count((s) => s == SendStatus.opened);
  int get _failedCount => _count((s) => s.isRetryable);
  int get _pendingCount => _count((s) => s == SendStatus.pending);
  int get _unconfirmedCount => _count((s) => s == SendStatus.unconfirmed);

  List<Contact> get _visible => switch (_filter) {
        ListFilter.all => _contacts,
        ListFilter.pending => _contacts.where((c) => c.status == SendStatus.pending).toList(),
        ListFilter.success => _contacts.where((c) => c.status.isSuccess || c.status == SendStatus.unconfirmed).toList(),
        ListFilter.opened => _contacts.where((c) => c.status == SendStatus.opened).toList(),
        ListFilter.failed => _contacts.where((c) => c.status.isRetryable).toList(),
      };

  // ---------------------------------------------------------------------------
  // SIM discovery
  // ---------------------------------------------------------------------------

  Future<void> _loadSims({required bool requestPermission}) async {
    try {
      if (Platform.isAndroid) {
        var st = await Permission.phone.status;
        if (!st.isGranted && requestPermission) st = await Permission.phone.request();
        if (!st.isGranted) return;
      }
      final sims = await MessagingBridge.getSimCards();
      if (!mounted) return;
      setState(() {
        _sims = sims;
        // Keep the selection only if that slot still has an active SIM.
        if (!_sims.any((s) => s.slotIndex == _simSlot && s.selectable)) _simSlot = -1;
      });
    } on PlatformException catch (e) {
      debugPrint('getSimCards failed: ${e.code} ${e.message}');
    } on MissingPluginException {
      // Running on a platform without the native bridge (desktop/web/tests).
    }
  }

  SimCard? get _selectedSim {
    for (final s in _sims) {
      if (s.slotIndex == _simSlot) return s;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Import + mapping
  // ---------------------------------------------------------------------------

  Future<void> _import() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        // Android's MIME filter greys out .csv on many OEM file managers
        // (text/comma-separated-values vs text/csv), so on Android we accept
        // any file and validate the extension ourselves.
        type: Platform.isAndroid ? FileType.any : FileType.custom,
        allowedExtensions: Platform.isAndroid ? null : UniversalImporter.supportedExtensions,
        withData: true, // raw bytes → we control the decoding, not the platform
      );
      if (picked == null || picked.files.isEmpty) return;

      final file = picked.files.single;
      final ext = (file.extension ?? '').toLowerCase();
      if (!UniversalImporter.supportedExtensions.contains(ext)) {
        _snack('Unsupported file ".$ext". Choose a CSV, XLSX or JSON file.', error: true);
        return;
      }

      final table = await UniversalImporter.load(file);
      if (!mounted) return;
      for (final w in table.warnings) {
        _snack(w, error: true);
      }
      setState(() => _table = table);
      await _openMappingSheet(table);
    } on ImportException catch (e) {
      _snack(e.message, error: true);
    } catch (e) {
      _snack('Import failed: $e', error: true);
    }
  }

  ColumnMapping _guessMapping(ImportedTable t) {
    int? find(List<String> keys) {
      for (var i = 0; i < t.headers.length; i++) {
        final h = TemplateEngine.normaliseKey(t.headers[i]);
        if (keys.any(h.contains)) return i;
      }
      return null;
    }

    final phone = find(['phone', 'mobile', 'number', 'contact', 'whatsapp', 'cell', 'फोन', 'मोबाइल']) ??
        (t.headers.length > 1 ? 1 : 0);
    final name = find(['name', 'नाम', 'customer']) ?? (phone == 0 ? null : 0);
    final msg = find(['message', 'msg', 'text', 'sms', 'संदेश']);
    return ColumnMapping(
      nameCol: name == phone ? null : name,
      phoneCol: phone,
      messageCol: msg,
      template: 'Namaste {${name != null ? t.headers[name] : 'name'}}, ',
      countryCode: '91',
      skipDuplicates: true,
    );
  }

  Future<void> _openMappingSheet(ImportedTable table) async {
    final result = await showModalBottomSheet<ColumnMapping>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => ColumnMappingSheet(table: table, initial: _mapping ?? _guessMapping(table)),
    );
    if (result != null) _buildContacts(table, result);
  }

  void _buildContacts(ImportedTable t, ColumnMapping m) {
    final previous = {for (final c in _contacts) c.digits: c};
    final seen = <String>{};
    final list = <Contact>[];
    var invalid = 0, dupes = 0;

    for (final row in t.rows) {
      final digits = PhoneUtils.normalise(row[m.phoneCol], m.countryCode);
      if (digits == null) {
        invalid++;
        continue;
      }
      if (m.skipDuplicates && !seen.add(digits)) {
        dupes++;
        continue;
      }
      final name = m.nameCol != null ? row[m.nameCol!] : '';
      final fields = <String, String>{
        for (var i = 0; i < t.headers.length; i++) TemplateEngine.normaliseKey(t.headers[i]): row[i],
        'name': name,
        'phone': digits,
      };
      final c = Contact(id: list.length, name: name, rawPhone: row[m.phoneCol], digits: digits, fields: fields);
      c.message = m.messageCol != null
          ? TemplateEngine.render(row[m.messageCol!], fields) // column text may contain tags too
          : TemplateEngine.render(m.template, fields);

      // Re-mapping the same file keeps progress, so nobody gets messaged twice.
      final old = previous[digits];
      if (old != null && old.status != SendStatus.pending) {
        c
          ..status = old.status
          ..error = old.error
          ..attempts = old.attempts
          ..parts = old.parts
          ..encoding = old.encoding;
      }
      if (c.message.trim().isEmpty) {
        c
          ..status = SendStatus.failed
          ..error = 'Message is empty for this row';
      }
      list.add(c);
    }

    setState(() {
      _mapping = m;
      _contacts = list;
      _filter = ListFilter.all;
    });
    final extra = [
      if (invalid > 0) '$invalid invalid number(s) skipped',
      if (dupes > 0) '$dupes duplicate(s) removed',
    ].join(', ');
    _snack('Imported ${list.length} contacts${extra.isEmpty ? '' : ' · $extra'}');
  }

  // ---------------------------------------------------------------------------
  // Dispatch engine
  // ---------------------------------------------------------------------------

  Future<void> _start({bool retryFailedOnly = false}) async {
    if (_running) return;
    final targets = _contacts
        .where((c) => retryFailedOnly ? c.status.isRetryable : c.status == SendStatus.pending)
        .toList();
    if (targets.isEmpty) {
      _snack(retryFailedOnly ? 'Nothing to retry.' : 'No pending contacts. Use ⋮ › Reset queue to resend.');
      return;
    }
    if (!await _preflight()) return;
    if (!mounted) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(_channel.icon),
        title: Text(retryFailedOnly ? 'Retry ${targets.length} failed?' : 'Send to ${targets.length} contacts?'),
        content: Text(_confirmText(targets.length)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Start')),
        ],
      ),
    );
    if (ok != true) return;

    setState(() {
      _running = true;
      _paused = false;
      _stopRequested = false;
      _runTotal = targets.length;
      _runDone = 0;
      _lastRunWasRetry = retryFailedOnly;
      if (retryFailedOnly) _filter = ListFilter.failed;
    });
    _runClock
      ..reset()
      ..start();
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _running) setState(() {});
    });

    for (final c in targets) {
      if (_stopRequested) break;
      while (_paused && !_stopRequested) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (_stopRequested) break;

      setState(() {
        c.status = SendStatus.sending;
        c.error = null;
        c.attempts++;
        _currentName = c.name.isNotEmpty ? c.name : c.rawPhone;
      });

      final fatal = await switch (_channel) {
        Channel.sms => _sendSms(c),
        Channel.whatsapp => _sendWhatsApp(c),
        Channel.gateway => _sendGateway(c),
      };

      if (!mounted) return;
      setState(() => _runDone++);
      if (fatal != null) {
        _snack(fatal, error: true);
        break;
      }
      if (_runDone < _runTotal) await _sleep(Duration(milliseconds: (_delaySeconds * 1000).round()));
    }

    _runClock.stop();
    _ticker?.cancel();
    _ticker = null;
    if (!mounted) return;
    // Anything left mid-flight by Stop goes back to pending.
    for (final c in _contacts) {
      if (c.status == SendStatus.sending) c.status = SendStatus.pending;
    }
    setState(() {
      _running = false;
      _paused = false;
      _currentName = null;
    });
    if (_stopRequested) {
      _snack('Stopped. $_pendingCount still pending.');
    } else if (_failedCount > 0) {
      _snack(
        'Run complete · $_failedCount failed.',
        error: true,
        actionLabel: 'Retry Failed Only',
        action: () => _start(retryFailedOnly: true),
      );
    } else {
      _snack(_lastRunWasRetry ? 'Retry complete – no failures left.' : 'Run complete.');
    }
  }

  String _confirmText(int n) => switch (_channel) {
        Channel.sms when Platform.isIOS =>
          'iOS shows the Messages composer for every contact. Tap Send in each one; '
              'VaniBlast moves to the next contact automatically.',
        Channel.sms => 'Sending from ${_selectedSim?.label ?? 'the default SMS SIM'} with a '
            '${_delaySeconds.toStringAsFixed(1)} s gap. Carrier SMS charges apply. '
            'Android may ask you to allow "a large number of messages" – choose "Always allow".',
        Channel.whatsapp => 'WhatsApp opens with the message pre-filled. Tap Send, then come back '
            'to VaniBlast – the next chat opens after ${_delaySeconds.toStringAsFixed(1)} s.',
        Channel.gateway => '$n messages will be POSTed to ${Uri.tryParse(_gateway.url)?.host ?? _gateway.url}.',
      };

  /// Permission / capability checks before a run. Returns false to abort.
  Future<bool> _preflight() async {
    switch (_channel) {
      case Channel.sms:
        if (Platform.isAndroid) {
          final res = await [Permission.sms, Permission.phone].request();
          if (res.values.any((s) => s.isPermanentlyDenied)) {
            _snack('SMS permission is blocked. Enable it in App settings.', error: true, action: openAppSettings);
            return false;
          }
          if (res[Permission.sms]?.isGranted != true) {
            _snack('SMS permission is required to send from the SIM.', error: true);
            return false;
          }
          if (res[Permission.phone]?.isGranted == true && _sims.isEmpty) await _loadSims(requestPermission: false);
          if (_simSlot >= 0 && res[Permission.phone]?.isGranted != true) {
            _snack('Phone permission is required to choose SIM ${_simSlot + 1}.', error: true);
            return false;
          }
        } else if (!await MessagingBridge.canSendText()) {
          _snack('This device cannot send SMS (no SIM or Messages disabled).', error: true);
          return false;
        }
        return true;
      case Channel.whatsapp:
        final probe = Uri.parse('whatsapp://send?phone=0');
        if (!await canLaunchUrl(probe)) {
          _snack('WhatsApp is not installed – chats will open via wa.me in the browser.');
        }
        return true;
      case Channel.gateway:
        if (!_gateway.isConfigured) {
          await _editGateway();
          return _gateway.isConfigured;
        }
        return true;
    }
  }

  /// Returns a message when the whole run must stop (no point continuing).
  Future<String?> _sendSms(Contact c) async {
    final requestId = '${DateTime.now().microsecondsSinceEpoch}-${c.id}';
    final wantDelivery = _deliveryReports && Platform.isAndroid;
    if (wantDelivery) _byRequestId[requestId] = c;
    final sim = _selectedSim;
    try {
      final r = await MessagingBridge.sendSms(
        requestId: requestId,
        phone: c.smsNumber,
        message: c.message,
        simSlot: sim?.slotIndex ?? -1,
        subscriptionId: sim?.subscriptionId ?? -1,
        deliveryReport: wantDelivery,
      );
      setState(() {
        c.parts = (r['parts'] as num?)?.toInt();
        c.encoding = r['encoding'] as String?;
        c.status = switch (r['status']) {
          'sent' => c.status == SendStatus.delivered ? SendStatus.delivered : SendStatus.sent,
          'cancelled' => SendStatus.cancelled,
          _ => SendStatus.unconfirmed,
        };
        if (c.status == SendStatus.unconfirmed) {
          c.error = 'Radio did not confirm within 60 s – check the Messages app before resending.';
        }
      });
      return null;
    } on PlatformException catch (e) {
      if (e.code == 'APP_NOT_ACTIVE') {
        // iOS: user switched away while we tried to present the composer.
        await _waitUntil(() => !_appInBackground);
        if (!_stopRequested) return _sendSms(c);
      }
      setState(() {
        c.status = SendStatus.failed;
        c.error = '${e.code}: ${e.message ?? ''}';
      });
      const fatalCodes = {'PERMISSION_DENIED', 'SIM_NOT_AVAILABLE', 'NO_TELEPHONY', 'SMS_UNAVAILABLE'};
      return fatalCodes.contains(e.code) ? 'Stopped: ${e.message ?? e.code}' : null;
    } on MissingPluginException {
      setState(() {
        c.status = SendStatus.failed;
        c.error = 'Native SMS bridge not available on this platform';
      });
      return 'SIM SMS is only available on Android and iOS.';
    }
  }

  Future<String?> _sendWhatsApp(Contact c) async {
    // Uri.encodeComponent percent-encodes the UTF-8 bytes, so Devanagari,
    // emoji and line breaks arrive intact in WhatsApp's text box.
    final text = Uri.encodeComponent(c.message);
    final app = Uri.parse('whatsapp://send?phone=${c.waNumber}&text=$text');
    final web = Uri.parse('https://wa.me/${c.waNumber}?text=$text');

    var launched = false;
    try {
      launched = await canLaunchUrl(app) && await launchUrl(app, mode: LaunchMode.externalApplication);
      if (!launched) launched = await launchUrl(web, mode: LaunchMode.externalApplication);
    } catch (e) {
      launched = false;
    }

    if (!launched) {
      setState(() {
        c.status = SendStatus.failed;
        c.error = 'Could not open WhatsApp';
      });
      return null;
    }

    // "Opened" is the most a public API can know: WhatsApp gives no callback
    // telling us whether the user actually pressed Send.
    setState(() => c.status = SendStatus.opened);

    // Wait for the app to go to the background (max 5 s), then for the user
    // to return. Launching the next chat while backgrounded is blocked on
    // Android 10+ and impossible on iOS.
    final left = await _waitUntil(() => _appInBackground, timeout: const Duration(seconds: 5));
    if (left) await _waitUntil(() => !_appInBackground);
    return null;
  }

  Future<String?> _sendGateway(Contact c) async {
    final requestId = '${DateTime.now().microsecondsSinceEpoch}-${c.id}';
    try {
      await GatewaySender.send(_gateway, c, requestId);
      setState(() {
        c.status = SendStatus.sent;
        c.encoding = SmsCalculator.analyse(c.message).encoding;
      });
      return null;
    } catch (e) {
      setState(() {
        c.status = SendStatus.failed;
        c.error = e.toString();
      });
      // 401/403 will fail for every contact – stop early.
      final s = e.toString();
      return s.contains('HTTP 401') || s.contains('HTTP 403') ? 'Gateway rejected credentials ($s)' : null;
    }
  }

  void _onDelivered(String requestId, bool delivered) {
    final c = _byRequestId.remove(requestId);
    if (c == null || !mounted) return;
    setState(() {
      if (delivered) {
        c.status = SendStatus.delivered;
      } else {
        c.status = SendStatus.failed;
        c.error = 'Carrier reported non-delivery';
      }
    });
  }

  /// Polls a condition; stops early when the user presses Stop.
  Future<bool> _waitUntil(bool Function() cond, {Duration? timeout}) async {
    final sw = Stopwatch()..start();
    while (!cond()) {
      if (_stopRequested) return false;
      if (timeout != null && sw.elapsed > timeout) return false;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return true;
  }

  /// Delay that reacts to Stop within 100 ms instead of sleeping blindly.
  Future<void> _sleep(Duration d) async {
    final end = DateTime.now().add(d);
    while (DateTime.now().isBefore(end) && !_stopRequested) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  // ---------------------------------------------------------------------------
  // Menu actions
  // ---------------------------------------------------------------------------

  Future<void> _editGateway() async {
    final url = TextEditingController(text: _gateway.url);
    final token = TextEditingController(text: _gateway.bearerToken);
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('HTTP SMS gateway'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Each message is POSTed as JSON: {"to", "message", "requestId"}. '
                'Use this for unattended bulk sending on iOS or for DLT-registered sender IDs.'),
            const SizedBox(height: 16),
            TextField(
              controller: url,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(labelText: 'Endpoint URL', hintText: 'https://api.example.com/sms'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: token,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Bearer token (optional)'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      ),
    );
    if (saved == true) {
      setState(() {
        _gateway.url = url.text.trim();
        _gateway.bearerToken = token.text.trim();
      });
      if (!_gateway.isConfigured && _gateway.url.isNotEmpty) _snack('Enter a full URL including https://', error: true);
    }
  }

  Future<void> _exportReport() async {
    final rows = <List<String>>[
      ['Name', 'Phone', 'Status', 'Attempts', 'Parts', 'Encoding', 'Error', 'Message'],
      for (final c in _contacts)
        [c.name, '+${c.digits}', c.status.label, '${c.attempts}', '${c.parts ?? ''}', c.encoding ?? '', c.error ?? '', c.message],
    ];
    // UTF-8 BOM so Excel on Windows opens Hindi/Tamil/Telugu correctly.
    final csv = '﻿${const ListToCsvConverter().convert(rows)}';
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save report',
        fileName: 'vaniblast_report_${DateTime.now().millisecondsSinceEpoch}.csv',
        bytes: Uint8List.fromList(utf8.encode(csv)),
      );
      if (path != null) _snack('Report saved');
    } catch (e) {
      _snack('Could not save report: $e', error: true);
    }
  }

  void _resetQueue() {
    setState(() {
      for (final c in _contacts) {
        if (c.message.trim().isEmpty) continue;
        c
          ..status = SendStatus.pending
          ..error = null
          ..parts = null
          ..encoding = null;
      }
    });
  }

  void _snack(String msg, {bool error = false, VoidCallback? action, String actionLabel = 'Settings'}) {
    if (!mounted) return;
    final cs = Theme.of(context).colorScheme;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        behavior: SnackBarBehavior.floating,
        backgroundColor: error ? cs.error : null,
        duration: Duration(seconds: error ? 6 : 3),
        action: action == null
            ? null
            : SnackBarAction(label: actionLabel, textColor: error ? cs.onError : null, onPressed: action),
      ));
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final visible = _visible;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 12,
        title: Row(children: [
          const _BrandLogo(size: 34),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              const _BrandWordmark(fontSize: 19),
              Text(
                _table == null ? 'Unicode bulk broadcast' : _table!.fileName,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                overflow: TextOverflow.ellipsis,
              ),
            ]),
          ),
        ]),
        actions: [
          IconButton(
            tooltip: 'Import CSV / Excel / JSON',
            icon: const Icon(Icons.upload_file_outlined),
            onPressed: _running ? null : _import,
          ),
          PopupMenuButton<String>(
            enabled: !_running,
            onSelected: (v) async {
              switch (v) {
                case 'map':
                  if (_table != null) await _openMappingSheet(_table!);
                case 'gateway':
                  await _editGateway();
                case 'export':
                  await _exportReport();
                case 'reset':
                  _resetQueue();
                case 'clear':
                  setState(() {
                    _contacts = [];
                    _table = null;
                    _mapping = null;
                  });
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'map', enabled: _table != null, child: const Text('Edit mapping & template')),
              const PopupMenuItem(value: 'gateway', child: Text('Gateway settings')),
              PopupMenuItem(value: 'export', enabled: _contacts.isNotEmpty, child: const Text('Export report (CSV)')),
              PopupMenuItem(value: 'reset', enabled: _contacts.isNotEmpty, child: const Text('Reset queue to pending')),
              PopupMenuItem(value: 'clear', enabled: _contacts.isNotEmpty, child: const Text('Clear list')),
            ],
          ),
        ],
      ),
      body: SafeArea(
        bottom: false,
        child: Column(children: [
          _ProgressHeader(
            total: _contacts.length,
            sent: _sentCount,
            opened: _openedCount,
            failed: _failedCount,
            unconfirmed: _unconfirmedCount,
            pending: _pendingCount,
            running: _running,
            paused: _paused,
            stopping: _stopRequested && _running,
            retrying: _lastRunWasRetry && _running,
            runDone: _runDone,
            runTotal: _runTotal,
            current: _currentName,
            elapsed: _runClock.elapsed,
            eta: _eta,
          ),
          Expanded(
            child: CustomScrollView(slivers: [
              SliverToBoxAdapter(child: _buildControls(cs)),
              if (_contacts.isNotEmpty) SliverToBoxAdapter(child: _buildFilters()),
              if (_contacts.isEmpty)
                SliverFillRemaining(hasScrollBody: false, child: _EmptyState(onImport: _import))
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  sliver: SliverList.separated(
                    itemCount: visible.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (_, i) => _ContactTile(
                      contact: visible[i],
                      onMark: _running
                          ? null
                          : (s) => setState(() {
                                visible[i].status = s;
                                if (s != SendStatus.failed) visible[i].error = null;
                              }),
                    ),
                  ),
                ),
            ]),
          ),
        ]),
      ),
      bottomNavigationBar: _contacts.isEmpty ? null : _buildActionBar(cs),
    );
  }

  Widget _buildControls(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Card.outlined(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            SegmentedButton<Channel>(
              segments: [
                for (final ch in Channel.values) ButtonSegment(value: ch, label: Text(ch.label), icon: Icon(ch.icon)),
              ],
              selected: {_channel},
              showSelectedIcon: false,
              onSelectionChanged: _running ? null : (s) => setState(() => _channel = s.first),
            ),
            const SizedBox(height: 14),
            if (_channel == Channel.sms) ...[
              _buildSimSelector(cs),
              if (Platform.isAndroid)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('Request delivery reports'),
                  subtitle: const Text('Carrier confirms delivery (may cost extra on some plans)'),
                  value: _deliveryReports,
                  onChanged: _running ? null : (v) => setState(() => _deliveryReports = v),
                ),
            ],
            if (_channel == Channel.gateway)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.link),
                title: Text(_gateway.isConfigured ? Uri.parse(_gateway.url).host : 'Gateway not configured'),
                subtitle: const Text('Tap to configure endpoint and token'),
                onTap: _running ? null : _editGateway,
              ),
            Row(children: [
              const Icon(Icons.timer_outlined, size: 20),
              const SizedBox(width: 8),
              Text('Delay ${_delaySeconds.toStringAsFixed(1)} s',
                  style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
              Expanded(
                child: Slider(
                  value: _delaySeconds,
                  min: 0.5,
                  max: 5.0,
                  divisions: 9, // 0.5 s steps
                  label: '${_delaySeconds.toStringAsFixed(1)} s',
                  onChanged: (v) => setState(() => _delaySeconds = v), // adjustable mid-run
                ),
              ),
            ]),
          ]),
        ),
      ),
    );
  }

  Widget _buildSimSelector(ColorScheme cs) {
    if (Platform.isIOS) {
      return InputDecorator(
        decoration: const InputDecoration(labelText: 'Sending line', prefixIcon: Icon(Icons.sim_card_outlined)),
        child: Text(
          _sims.length > 1
              ? '${_sims.length} lines detected – iOS uses the line set in Settings › Messages'
              : 'iOS default line (Messages composer)',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      );
    }
    final items = <DropdownMenuItem<int>>[
      const DropdownMenuItem(value: -1, child: Text('System default SMS SIM')),
      for (final s in _sims.where((s) => s.selectable))
        DropdownMenuItem(
          value: s.slotIndex,
          child: Text('${s.label}${s.isDefaultSms ? '  (default)' : ''}', overflow: TextOverflow.ellipsis),
        ),
    ];
    return Row(children: [
      Expanded(
        child: InputDecorator(
          decoration: const InputDecoration(
            labelText: 'Send from',
            prefixIcon: Icon(Icons.sim_card_outlined),
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<int>(
              isExpanded: true,
              value: _simSlot,
              items: items,
              onChanged: _running ? null : (v) => setState(() => _simSlot = v ?? -1),
            ),
          ),
        ),
      ),
      IconButton(
        tooltip: 'Detect SIM cards',
        icon: const Icon(Icons.refresh),
        onPressed: _running ? null : () => _loadSims(requestPermission: true),
      ),
    ]);
  }

  Widget _buildFilters() {
    final counts = {
      ListFilter.all: _contacts.length,
      ListFilter.pending: _pendingCount,
      ListFilter.success: _sentCount + _unconfirmedCount,
      ListFilter.opened: _openedCount,
      ListFilter.failed: _failedCount,
    };
    const labels = {
      ListFilter.all: 'All',
      ListFilter.pending: 'Pending',
      ListFilter.success: 'Sent',
      ListFilter.opened: 'Opened',
      ListFilter.failed: 'Failed',
    };
    final cs = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
        child: Row(children: [
          for (final f in ListFilter.values)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilterChip(
                label: Text('${labels[f]} ${counts[f]}'),
                selected: _filter == f,
                onSelected: (_) => setState(() => _filter = f),
              ),
            ),
        ]),
      ),
      if (_filter == ListFilter.failed && _failedCount > 0 && !_running)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            decoration: BoxDecoration(
              color: cs.errorContainer,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(children: [
              Icon(Icons.error_outline, color: cs.onErrorContainer),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '$_failedCount message${_failedCount == 1 ? '' : 's'} failed or were cancelled. '
                  'Unconfirmed ones are never retried to avoid double-sending.',
                  style: TextStyle(color: cs.onErrorContainer, fontSize: 12),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cs.onErrorContainer),
                onPressed: () => _start(retryFailedOnly: true),
                icon: const Icon(Icons.replay, size: 18),
                label: const Text('Retry'),
              ),
            ]),
          ),
        ),
    ]);
  }

  Widget _buildActionBar(ColorScheme cs) {
    return Material(
      elevation: 3,
      color: cs.surfaceContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: _running
              ? Row(children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                      onPressed: _stopRequested ? null : _togglePause,
                      icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
                      label: Text(_paused ? 'Resume' : 'Pause'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                        backgroundColor: cs.error,
                        foregroundColor: cs.onError,
                      ),
                      onPressed: _stopRequested
                          ? null
                          : () => setState(() {
                                _stopRequested = true;
                                _paused = false;
                              }),
                      icon: const Icon(Icons.stop),
                      label: Text(_stopRequested ? 'Stopping…' : 'Stop'),
                    ),
                  ),
                ])
              : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  if (_failedCount > 0) ...[
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size.fromHeight(46),
                        foregroundColor: cs.error,
                        side: BorderSide(color: cs.error.withValues(alpha: 0.6)),
                      ),
                      onPressed: () => _start(retryFailedOnly: true),
                      icon: Badge(
                        label: Text('$_failedCount'),
                        backgroundColor: cs.error,
                        textColor: cs.onError,
                        child: const Icon(Icons.replay),
                      ),
                      label: const Text('Retry Failed Only'),
                    ),
                    if (_pendingCount > 0) const SizedBox(height: 10),
                  ],
                  if (_pendingCount > 0 || _failedCount == 0)
                    FilledButton.icon(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                      onPressed: _pendingCount == 0 ? null : () => _start(),
                      icon: Icon(_pendingCount == 0 ? Icons.done_all : _channel.icon),
                      label: Text(_pendingCount == 0
                          ? 'All contacts processed'
                          : 'Send $_pendingCount via ${_channel.label}'),
                    ),
                ]),
        ),
      ),
    );
  }
}

// =============================================================================
// Widgets
// =============================================================================

class _BrandLogo extends StatelessWidget {
  const _BrandLogo({this.size = 34});
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: _brandGradient,
        borderRadius: BorderRadius.circular(size * 0.3),
        boxShadow: [
          BoxShadow(
            color: _brandSeed.withValues(alpha: 0.35),
            blurRadius: size * 0.25,
            offset: Offset(0, size * 0.08),
          ),
        ],
      ),
      child: Stack(alignment: Alignment.center, children: [
        Icon(Icons.campaign_rounded, color: Colors.white.withValues(alpha: 0.22), size: size * 0.9),
        Icon(Icons.bolt_rounded, color: Colors.white, size: size * 0.6),
      ]),
    );
  }
}

class _BrandWordmark extends StatelessWidget {
  const _BrandWordmark({this.fontSize = 19});
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text(
        _brandName,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.4,
          color: cs.primary,
          height: 1.1,
        ),
      ),
      const SizedBox(width: 6),
      Container(
        padding: EdgeInsets.symmetric(horizontal: fontSize * 0.3, vertical: fontSize * 0.08),
        decoration: BoxDecoration(
          gradient: const LinearGradient(colors: [Color(0xFFF59E0B), Color(0xFFEA580C)]),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          'PRO',
          style: TextStyle(
            fontSize: fontSize * 0.5,
            fontWeight: FontWeight.w900,
            letterSpacing: 1.2,
            color: Colors.white,
          ),
        ),
      ),
    ]);
  }
}

String _fmtDuration(Duration d) {
  final h = d.inHours, m = d.inMinutes.remainder(60), s = d.inSeconds.remainder(60);
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

class _ProgressHeader extends StatelessWidget {
  const _ProgressHeader({
    required this.total,
    required this.sent,
    required this.opened,
    required this.failed,
    required this.unconfirmed,
    required this.pending,
    required this.running,
    required this.paused,
    required this.stopping,
    required this.retrying,
    required this.runDone,
    required this.runTotal,
    required this.current,
    required this.elapsed,
    required this.eta,
  });

  final int total, sent, opened, failed, unconfirmed, pending, runDone, runTotal;
  final bool running, paused, stopping, retrying;
  final String? current;
  final Duration elapsed;
  final Duration? eta;

  (String, IconData) get _headline {
    if (stopping) return ('Stopping…', Icons.stop_circle_outlined);
    if (running && paused) return ('Paused', Icons.pause_circle_outline);
    if (running && retrying) return ('Retrying failed', Icons.replay);
    if (running) return ('Broadcasting', Icons.cell_tower);
    if (total == 0) return ('Ready to broadcast', Icons.rocket_launch_outlined);
    if (pending == 0 && failed == 0) return ('Campaign complete', Icons.verified_outlined);
    if (pending == 0) return ('Needs attention', Icons.report_gmailerrorred);
    return ('Ready to send', Icons.send_outlined);
  }

  @override
  Widget build(BuildContext context) {
    final processed = sent + opened + failed + unconfirmed;
    final value = (running
            ? (runTotal == 0 ? 0.0 : runDone / runTotal)
            : (total == 0 ? 0.0 : processed / total))
        .clamp(0.0, 1.0);
    final (title, icon) = _headline;

    final subtitle = running
        ? '$runDone of $runTotal${current != null ? ' · $current' : ''}'
        : total == 0
            ? _brandTagline
            : '$processed of $total processed${unconfirmed > 0 ? ' · $unconfirmed unconfirmed' : ''}';

    const onBrand = Colors.white;
    final dim = onBrand.withValues(alpha: 0.78);

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        gradient: _brandGradient,
        borderRadius: BorderRadius.circular(22),
        boxShadow: [
          BoxShadow(color: _brandSeed.withValues(alpha: 0.25), blurRadius: 16, offset: const Offset(0, 6)),
        ],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          _ProgressRing(value: value),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(icon, color: onBrand, size: 18),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    title,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: onBrand, fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ]),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: dim, fontSize: 12, fontFeatures: const [FontFeature.tabularFigures()]),
              ),
              if (running) ...[
                const SizedBox(height: 8),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  _Pill(icon: Icons.timer_outlined, text: _fmtDuration(elapsed)),
                  _Pill(
                    icon: Icons.hourglass_bottom,
                    text: eta == null ? 'ETA –' : 'ETA ${_fmtDuration(eta!)}',
                  ),
                ]),
              ],
            ]),
          ),
        ]),
        const SizedBox(height: 14),
        _SegmentedBar(segments: [
          (sent, _successColor),
          (opened, _openedColor),
          (unconfirmed, _warnColor),
          (failed, _failColor),
          (pending, Colors.white.withValues(alpha: 0.18)),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          _Stat('Total', total, onBrand, Icons.groups_outlined),
          _Stat('Sent', sent, _successColor, Icons.check_circle_outline),
          _Stat('Opened', opened, _openedColor, Icons.open_in_new),
          _Stat('Failed', failed, _failColor, Icons.error_outline),
          _Stat('Pending', pending, onBrand, Icons.schedule),
        ]),
      ]),
    );
  }
}

class _ProgressRing extends StatelessWidget {
  const _ProgressRing({required this.value});
  final double value;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 72,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: value),
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOutCubic,
        builder: (_, v, __) => Stack(fit: StackFit.expand, children: [
          CircularProgressIndicator(value: 1, strokeWidth: 7, color: Colors.white.withValues(alpha: 0.18)),
          CircularProgressIndicator(value: v, strokeWidth: 7, strokeCap: StrokeCap.round, color: Colors.white),
          Center(
            child: Text(
              '${(v * 100).round()}%',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 17,
                fontWeight: FontWeight.w800,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _SegmentedBar extends StatelessWidget {
  const _SegmentedBar({required this.segments});
  final List<(int, Color)> segments;

  @override
  Widget build(BuildContext context) {
    final visible = segments.where((s) => s.$1 > 0).toList();
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        height: 8,
        child: visible.isEmpty
            ? ColoredBox(color: Colors.white.withValues(alpha: 0.18))
            : Row(children: [
                for (final s in visible) Expanded(flex: s.$1, child: ColoredBox(color: s.$2)),
              ]),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 13, color: Colors.white),
        const SizedBox(width: 4),
        Text(
          text,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      ]),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat(this.label, this.value, this.color, this.icon);
  final String label;
  final int value;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 2),
        padding: const EdgeInsets.symmetric(vertical: 7),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(height: 2),
          FittedBox(
            child: Text(
              '$value',
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: Colors.white,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Text(label, style: TextStyle(fontSize: 10, color: Colors.white.withValues(alpha: 0.8))),
        ]),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge(this.status);
  final SendStatus status;

  @override
  Widget build(BuildContext context) {
    final color = status.color(Theme.of(context).colorScheme);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(status.label, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w700)),
    );
  }
}

class _ContactTile extends StatelessWidget {
  const _ContactTile({required this.contact, required this.onMark});
  final Contact contact;
  final ValueChanged<SendStatus>? onMark;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final c = contact;
    final info = SmsCalculator.analyse(c.message);
    final meta = [
      '+${c.digits}',
      '${info.encoding} · ${c.parts ?? info.segments} part${(c.parts ?? info.segments) == 1 ? '' : 's'}',
      if (c.attempts > 1) '${c.attempts} attempts',
    ].join('  ·  ');

    return Card.outlined(
      child: InkWell(
        onLongPress: onMark == null
            ? null
            : () async {
                final s = await showModalBottomSheet<SendStatus>(
                  context: context,
                  showDragHandle: true,
                  builder: (ctx) => SafeArea(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      const ListTile(title: Text('Mark manually'), subtitle: Text('e.g. after checking WhatsApp')),
                      for (final s in [SendStatus.sent, SendStatus.failed, SendStatus.pending])
                        ListTile(leading: _StatusBadge(s), onTap: () => Navigator.pop(ctx, s)),
                    ]),
                  ),
                );
                if (s != null) onMark!(s);
              },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: Text(
                  c.name.isEmpty ? '+${c.digits}' : c.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              _StatusBadge(c.status),
            ]),
            const SizedBox(height: 2),
            Text(meta, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
            const SizedBox(height: 6),
            Text(c.message, maxLines: 3, overflow: TextOverflow.ellipsis),
            if (c.error != null) ...[
              const SizedBox(height: 6),
              Text(c.error!, style: TextStyle(color: cs.error, fontSize: 12)),
            ],
          ]),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onImport});
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        const _BrandLogo(size: 72),
        const SizedBox(height: 14),
        const _BrandWordmark(fontSize: 26),
        const SizedBox(height: 16),
        Text('No broadcast list loaded', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Import a CSV (UTF-8), Excel (.xlsx) or JSON file. The first row must contain column names.',
          textAlign: TextAlign.center,
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(onPressed: onImport, icon: const Icon(Icons.upload_file), label: const Text('Import contacts')),
      ]),
    );
  }
}

// =============================================================================
// Column mapping bottom sheet (with live template preview)
// =============================================================================

class ColumnMappingSheet extends StatefulWidget {
  const ColumnMappingSheet({super.key, required this.table, required this.initial});
  final ImportedTable table;
  final ColumnMapping initial;

  @override
  State<ColumnMappingSheet> createState() => _ColumnMappingSheetState();
}

class _ColumnMappingSheetState extends State<ColumnMappingSheet> {
  // -1 = "none" (DropdownButton cannot display a null-valued item).
  late int _nameCol = _valid(widget.initial.nameCol) ?? -1;
  late int _phoneCol = _valid(widget.initial.phoneCol) ?? 0;
  late int _messageCol = _valid(widget.initial.messageCol) ?? -1;
  late final _template = TextEditingController(text: widget.initial.template);
  late final _cc = TextEditingController(text: widget.initial.countryCode);
  late bool _skipDuplicates = widget.initial.skipDuplicates;

  int? _valid(int? i) => i != null && i >= 0 && i < widget.table.headers.length ? i : null;

  @override
  void dispose() {
    _template.dispose();
    _cc.dispose();
    super.dispose();
  }

  List<String> get _headers => widget.table.headers;

  Map<String, String> _fieldsFor(List<String> row) => {
        for (var i = 0; i < _headers.length; i++) TemplateEngine.normaliseKey(_headers[i]): row[i],
        'name': _nameCol >= 0 ? row[_nameCol] : '',
        'phone': PhoneUtils.normalise(row[_phoneCol], _cc.text) ?? row[_phoneCol],
      };

  void _insertTag(String header) {
    final tag = '{$header}';
    final sel = _template.selection;
    final text = _template.text;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    _template.value = TextEditingValue(
      text: text.replaceRange(start, end, tag),
      selection: TextSelection.collapsed(offset: start + tag.length),
    );
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.table;
    final sample = t.rows.firstWhere(
      (r) => PhoneUtils.normalise(r[_phoneCol], _cc.text) != null,
      orElse: () => t.rows.first,
    );
    final fields = _fieldsFor(sample);
    final preview = _messageCol >= 0
        ? TemplateEngine.render(sample[_messageCol], fields)
        : TemplateEngine.render(_template.text, fields);
    final unknown = TemplateEngine.tagsIn(_messageCol >= 0 ? sample[_messageCol] : _template.text)
        .where((tag) => !fields.containsKey(TemplateEngine.normaliseKey(tag)))
        .toList();
    final info = SmsCalculator.analyse(preview);
    final validCount = t.rows.where((r) => PhoneUtils.normalise(r[_phoneCol], _cc.text) != null).length;

    Widget dropdown<T>(String label, T value, List<DropdownMenuItem<T>> items, ValueChanged<T?> onChanged) =>
        InputDecorator(
          decoration: InputDecoration(labelText: label, contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4)),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<T>(isExpanded: true, value: value, items: items, onChanged: onChanged),
          ),
        );

    List<DropdownMenuItem<int>> optionalItems(String noneLabel) => [
          DropdownMenuItem(value: -1, child: Text(noneLabel)),
          for (var i = 0; i < _headers.length; i++)
            DropdownMenuItem(value: i, child: Text(_headers[i], overflow: TextOverflow.ellipsis)),
        ];

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.9,
        maxChildSize: 0.95,
        builder: (_, scroll) => ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            Text('Map columns', style: Theme.of(context).textTheme.titleLarge),
            Text('${t.fileName} · ${t.rows.length} rows · ${_headers.length} columns',
                style: TextStyle(color: cs.onSurfaceVariant)),
            const SizedBox(height: 20),
            dropdown<int>(
              'Phone number column *',
              _phoneCol,
              [for (var i = 0; i < _headers.length; i++) DropdownMenuItem(value: i, child: Text(_headers[i], overflow: TextOverflow.ellipsis))],
              (v) => setState(() => _phoneCol = v ?? 0),
            ),
            const SizedBox(height: 12),
            dropdown<int>('Name column', _nameCol, optionalItems('— No name column —'), (v) => setState(() => _nameCol = v ?? -1)),
            const SizedBox(height: 12),
            Row(children: [
              SizedBox(
                width: 110,
                child: TextField(
                  controller: _cc,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                  decoration: const InputDecoration(labelText: 'Country code', prefixText: '+'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  '$validCount of ${t.rows.length} numbers valid',
                  style: TextStyle(color: validCount == t.rows.length ? cs.primary : cs.error),
                ),
              ),
            ]),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Remove duplicate numbers'),
              value: _skipDuplicates,
              onChanged: (v) => setState(() => _skipDuplicates = v),
            ),
            const Divider(height: 24),
            dropdown<int>(
              'Message source',
              _messageCol,
              optionalItems('✏️ Use template below'),
              (v) => setState(() => _messageCol = v ?? -1),
            ),
            const SizedBox(height: 12),
            if (_messageCol < 0) ...[
              TextField(
                controller: _template,
                minLines: 3,
                maxLines: 8,
                decoration: const InputDecoration(
                  labelText: 'Message template',
                  hintText: 'Namaste {name}, your order {Order ID} is ready 🎉',
                  alignLabelWithHint: true,
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              Text('Tap to insert a variable:', style: Theme.of(context).textTheme.labelMedium),
              const SizedBox(height: 4),
              Wrap(spacing: 6, runSpacing: 6, children: [
                ActionChip(label: const Text('{name}'), onPressed: () => _insertTag('name')),
                for (final h in _headers) ActionChip(label: Text('{$h}'), onPressed: () => _insertTag(h)),
              ]),
            ],
            const SizedBox(height: 16),
            Card.filled(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    const Icon(Icons.visibility_outlined, size: 18),
                    const SizedBox(width: 6),
                    const Text('Live preview', style: TextStyle(fontWeight: FontWeight.w600)),
                    const Spacer(),
                    Text('${info.encoding} · ${info.units} ch · ${info.segments} SMS',
                        style: Theme.of(context).textTheme.labelSmall),
                  ]),
                  const SizedBox(height: 8),
                  Text(preview.isEmpty ? '(empty)' : preview),
                  if (unknown.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text('Unknown variable(s): ${unknown.map((u) => '{$u}').join(', ')}',
                        style: TextStyle(color: cs.error, fontSize: 12)),
                  ],
                  if (info.encoding == 'UCS-2') ...[
                    const SizedBox(height: 8),
                    Text('Unicode message: 70 characters per SMS (67 per part when split).',
                        style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
                  ],
                ]),
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
              onPressed: validCount == 0 || (_messageCol < 0 && _template.text.trim().isEmpty)
                  ? null
                  : () => Navigator.pop(
                        context,
                        ColumnMapping(
                          nameCol: _nameCol >= 0 ? _nameCol : null,
                          phoneCol: _phoneCol,
                          messageCol: _messageCol >= 0 ? _messageCol : null,
                          template: _template.text,
                          countryCode: _cc.text,
                          skipDuplicates: _skipDuplicates,
                        ),
                      ),
              icon: const Icon(Icons.check),
              label: Text('Import $validCount contacts'),
            ),
          ],
        ),
      ),
    );
  }
}
