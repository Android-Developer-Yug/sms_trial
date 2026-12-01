import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:csv/csv.dart';
import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

import '../utils/phone_utils.dart';

/// Thrown with a user-presentable message.
class FileParseException implements Exception {
  FileParseException(this.message);
  final String message;
  @override
  String toString() => 'FileParseException: $message';
}

/// Result of parsing a picked file.
class ParsedFile {
  ParsedFile.tabular({
    required this.fileName,
    required this.headers,
    required this.rows,
  })  : isTabular = true,
        extractedNumbers = const [];

  ParsedFile.unstructured({
    required this.fileName,
    required this.extractedNumbers,
  })  : isTabular = false,
        headers = const [],
        rows = const [];

  final String fileName;
  final bool isTabular;

  /// Tabular: unique header names (blank headers become "Column N").
  final List<String> headers;

  /// Tabular: data rows, each padded to `headers.length`. Fully empty rows are removed.
  final List<List<String>> rows;

  /// Unstructured: valid numbers found by RegEx (may contain duplicates).
  final List<String> extractedNumbers;

  /// Best guess for the phone column: header name first, then column content.
  int guessPhoneColumn() {
    const hints = ['phone', 'mobile', 'mob', 'contact', 'cell', 'whatsapp', 'number', 'tel', 'msisdn'];
    for (final hint in hints) {
      for (var i = 0; i < headers.length; i++) {
        if (headers[i].toLowerCase().contains(hint)) return i;
      }
    }
    var best = 0;
    var bestScore = -1;
    for (var c = 0; c < headers.length; c++) {
      var score = 0;
      for (final r in rows.take(50)) {
        if (PhoneUtils.normalize(r[c]) != null) score++;
      }
      if (score > bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best;
  }
}

/// Parses CSV / XLSX / XLS / PDF / DOCX / TXT into a [ParsedFile].
/// Heavy work runs in a background isolate so the UI never janks.
class FileParserService {
  static const supportedExtensions = ['csv', 'xlsx', 'xls', 'pdf', 'docx', 'txt'];

  Future<ParsedFile> parse({required String fileName, required Uint8List bytes}) async {
    if (bytes.isEmpty) throw FileParseException('The selected file is empty.');
    final ext = fileName.contains('.') ? fileName.split('.').last.toLowerCase() : '';
    if (!supportedExtensions.contains(ext)) {
      throw FileParseException('Unsupported file type ".$ext". Use CSV, XLSX, XLS, PDF, DOCX or TXT.');
    }
    try {
      final result = await compute(_parseInIsolate, _ParseJob(ext, bytes));
      return result.toParsedFile(fileName);
    } catch (e) {
      // Exceptions crossing the isolate boundary may be re-wrapped; keep our messages clean.
      final msg = e.toString();
      const prefix = 'FileParseException: ';
      final i = msg.indexOf(prefix);
      if (i >= 0) throw FileParseException(msg.substring(i + prefix.length).trim());
      throw FileParseException('Could not read "$fileName". The file may be corrupted or password protected.');
    }
  }
}

// ---------------------------------------------------------------------------
// Isolate-side implementation (top-level so it can be sent through compute()).
// ---------------------------------------------------------------------------

class _ParseJob {
  _ParseJob(this.ext, this.bytes);
  final String ext;
  final Uint8List bytes;
}

/// Plain-data result (isolate-sendable).
class _ParseResult {
  _ParseResult.table(this.headers, this.rows) : numbers = const [];
  _ParseResult.text(this.numbers)
      : headers = const [],
        rows = const [];
  final List<String> headers;
  final List<List<String>> rows;
  final List<String> numbers;

  ParsedFile toParsedFile(String name) => headers.isNotEmpty
      ? ParsedFile.tabular(fileName: name, headers: headers, rows: rows)
      : ParsedFile.unstructured(fileName: name, extractedNumbers: numbers);
}

_ParseResult _parseInIsolate(_ParseJob job) {
  switch (job.ext) {
    case 'csv':
      return _tableFromRows(_csvRows(_decodeText(job.bytes)));
    case 'xlsx':
    case 'xls':
      return _parseExcel(job.bytes);
    case 'pdf':
      return _textResult(_pdfText(job.bytes));
    case 'docx':
      return _textResult(_docxText(job.bytes));
    default: // txt
      return _textResult(_decodeText(job.bytes));
  }
}

_ParseResult _textResult(String text) {
  final numbers = PhoneUtils.extractFromText(text);
  if (numbers.isEmpty) {
    throw FileParseException('No valid phone numbers were found in this file.');
  }
  return _ParseResult.text(numbers);
}

/// UTF-8 (BOM stripped), UTF-16LE (BOM) or Latin-1 fallback for legacy exports.
String _decodeText(Uint8List bytes) {
  var data = bytes;
  if (data.length >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF) {
    data = Uint8List.sublistView(data, 3);
  }
  if (data.length >= 2 && data[0] == 0xFF && data[1] == 0xFE) {
    final units = <int>[for (var i = 2; i + 1 < data.length; i += 2) data[i] | (data[i + 1] << 8)];
    return String.fromCharCodes(units);
  }
  try {
    return utf8.decode(data);
  } on FormatException {
    return latin1.decode(data);
  }
}

List<List<String>> _csvRows(String text) {
  final normalised = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final firstLine = normalised.split('\n').firstWhere((l) => l.trim().isNotEmpty, orElse: () => '');
  // Auto-detect the delimiter (Excel in many locales exports ';' or tabs).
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
    shouldParseNumbers: false, // keep "+91..." and leading zeros intact
    allowInvalid: true,
  ).convert(normalised);
  return rows.map((r) => r.map((c) => (c ?? '').toString()).toList()).toList();
}

_ParseResult _parseExcel(Uint8List bytes) {
  Excel book;
  try {
    book = Excel.decodeBytes(bytes);
  } catch (_) {
    // OLE2 header = genuine legacy binary .xls, which the pure-Dart reader cannot open.
    final isBinaryXls = bytes.length > 4 && bytes[0] == 0xD0 && bytes[1] == 0xCF;
    if (isBinaryXls) {
      throw FileParseException(
          'Legacy binary .xls files are not supported. Open it in Excel, choose "Save As" .xlsx or .csv, then pick it again.');
    }
    // Some ".xls" files are really CSV/text exports.
    return _tableFromRows(_csvRows(_decodeText(bytes)));
  }

  for (final name in book.tables.keys) {
    final sheet = book.tables[name]!;
    final rows = <List<String>>[
      for (final row in sheet.rows) row.map((c) => _cellText(c?.value)).toList(),
    ];
    if (rows.any((r) => r.any((c) => c.trim().isNotEmpty))) return _tableFromRows(rows);
  }
  throw FileParseException('The spreadsheet contains no data.');
}

String _cellText(CellValue? v) {
  if (v == null) return '';
  if (v is TextCellValue) return v.value.toString();
  if (v is IntCellValue) return v.value.toString();
  if (v is DoubleCellValue) {
    final d = v.value;
    return d == d.truncateToDouble() ? d.toInt().toString() : d.toString();
  }
  if (v is BoolCellValue) return v.value.toString();
  return v.toString();
}

_ParseResult _tableFromRows(List<List<String>> raw) {
  final rows = raw.where((r) => r.any((c) => c.trim().isNotEmpty)).toList();
  if (rows.isEmpty) throw FileParseException('The file contains no data rows.');
  final width = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);

  // Unique, non-blank headers (duplicates would collide as template variables).
  final seen = <String>{};
  final headers = <String>[];
  for (var i = 0; i < width; i++) {
    var h = i < rows.first.length ? rows.first[i].trim().replaceAll('﻿', '') : '';
    h = h.replaceAll(RegExp(r'[{}]'), ''); // braces would break {Variable} syntax
    if (h.isEmpty) h = 'Column ${i + 1}';
    var unique = h;
    var n = 2;
    while (!seen.add(unique.toLowerCase())) {
      unique = '$h $n';
      n++;
    }
    headers.add(unique);
  }

  final data = <List<String>>[
    for (final r in rows.skip(1)) [for (var i = 0; i < width; i++) i < r.length ? r[i].trim() : ''],
  ];
  if (data.isEmpty) {
    throw FileParseException('Only a header row was found - there are no recipients.');
  }
  return _ParseResult.table(headers, data);
}

String _pdfText(Uint8List bytes) {
  final doc = PdfDocument(inputBytes: bytes);
  try {
    return PdfTextExtractor(doc).extractText();
  } finally {
    doc.dispose();
  }
}

String _docxText(Uint8List bytes) {
  final archive = ZipDecoder().decodeBytes(bytes);
  final entry = archive.findFile('word/document.xml');
  if (entry == null) throw FileParseException('This is not a valid .docx file.');
  var xml = utf8.decode(entry.content as List<int>, allowMalformed: true);
  xml = xml
      .replaceAll(RegExp(r'</w:p>|<w:br\s*/>'), '\n')
      .replaceAll(RegExp(r'</w:tc>|<w:tab\s*/>'), '\t')
      .replaceAll(RegExp(r'<[^>]+>'), '');
  return xml
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
}
