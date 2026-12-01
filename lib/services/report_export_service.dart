import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/sms_recipient.dart';
import '../utils/web_download_stub.dart' if (dart.library.js_interop) '../utils/web_download_web.dart';

enum ReportFormat { csv, xlsx }

/// Builds the final delivery report. Mobile: opens the OS share sheet (Save to Files, Drive,
/// WhatsApp, email ...) so no storage permission is needed. Web: downloads the file.
class ReportExportService {
  static const List<String> _header = ['#', 'Phone', 'Status', 'Error / Note', 'Message', 'Last Updated'];

  static const _csvMime = 'text/csv';
  static const _xlsxMime = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

  List<List<String>> _rows(List<SmsRecipient> items) {
    return [
      for (var i = 0; i < items.length; i++)
        [
          '${i + 1}',
          items[i].phone,
          items[i].status.label,
          items[i].error ?? '',
          items[i].message,
          items[i].updatedAt?.toIso8601String() ?? '',
        ],
    ];
  }

  String _fileName(ReportFormat f) {
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp = '${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}';
    return 'sms_report_$stamp.${f == ReportFormat.csv ? 'csv' : 'xlsx'}';
  }

  /// Encodes the report in memory (platform independent).
  Uint8List encode(List<SmsRecipient> items, ReportFormat format) {
    if (format == ReportFormat.csv) {
      final csv = const ListToCsvConverter().convert([_header, ..._rows(items)]);
      // UTF-8 BOM so Excel renders Hindi/Unicode correctly.
      return Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode(csv)]);
    }
    final book = Excel.createExcel();
    final defaultName = book.getDefaultSheet() ?? 'Sheet1';
    book.rename(defaultName, 'Report');
    final sheet = book['Report'];
    sheet.appendRow(_header.map<CellValue>((h) => TextCellValue(h)).toList());
    for (final row in _rows(items)) {
      // Everything as text so "+91..." numbers are never turned into formulas/numbers.
      sheet.appendRow(row.map<CellValue>((c) => TextCellValue(c)).toList());
    }
    final bytes = book.encode();
    if (bytes == null) throw Exception('Could not encode the Excel file');
    return Uint8List.fromList(bytes);
  }

  /// Builds and shares (mobile) or downloads (web) the report.
  Future<void> exportAndShare(List<SmsRecipient> items, ReportFormat format) async {
    final bytes = encode(items, format);
    final name = _fileName(format);
    final mime = format == ReportFormat.csv ? _csvMime : _xlsxMime;

    if (kIsWeb) {
      downloadBytes(bytes, name, mime);
      return;
    }
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}$name');
    await file.writeAsBytes(bytes, flush: true);
    await Share.shareXFiles(
      [XFile(file.path, mimeType: mime)],
      subject: 'SMS delivery report',
      text: 'SMS delivery report (${items.length} recipients)',
    );
  }
}
