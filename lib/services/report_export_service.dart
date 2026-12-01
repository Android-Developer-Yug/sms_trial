import 'dart:convert';
import 'dart:io';

import 'package:csv/csv.dart';
import 'package:excel/excel.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/sms_recipient.dart';

enum ReportFormat { csv, xlsx }

/// Builds the final delivery report and hands it to the OS share sheet
/// (Save to Files / Drive / WhatsApp / email ...), which avoids any storage permission.
class ReportExportService {
  static const List<String> _header = ['#', 'Phone', 'Status', 'Error / Note', 'Message', 'Last Updated'];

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

  /// Writes the report to the temp directory and returns the file.
  Future<File> build(List<SmsRecipient> items, ReportFormat format) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}${_fileName(format)}');

    if (format == ReportFormat.csv) {
      final csv = const ListToCsvConverter().convert([_header, ..._rows(items)]);
      // UTF-8 BOM so Excel renders Hindi/Unicode correctly.
      await file.writeAsBytes([0xEF, 0xBB, 0xBF, ...utf8.encode(csv)], flush: true);
    } else {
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
      if (bytes == null) throw const FileSystemException('Could not encode the Excel file');
      await file.writeAsBytes(bytes, flush: true);
    }
    return file;
  }

  /// Builds and shares the report. Returns the saved file.
  Future<File> exportAndShare(List<SmsRecipient> items, ReportFormat format) async {
    final file = await build(items, format);
    await Share.shareXFiles(
      [XFile(file.path, mimeType: format == ReportFormat.csv ? 'text/csv' : 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet')],
      subject: 'SMS delivery report',
      text: 'SMS delivery report (${items.length} recipients)',
    );
    return file;
  }
}
