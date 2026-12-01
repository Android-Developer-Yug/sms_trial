import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sms_trial/services/file_parser_service.dart';
import 'package:sms_trial/utils/phone_utils.dart';
import 'package:sms_trial/utils/template_utils.dart';

void main() {
  group('PhoneUtils.normalize', () {
    test('accepts Indian and international formats', () {
      expect(PhoneUtils.normalize('9876543210'), '+919876543210');
      expect(PhoneUtils.normalize('098765 43210'), '+919876543210');
      expect(PhoneUtils.normalize('+91 98765-43210'), '+919876543210');
      expect(PhoneUtils.normalize('919876543210'), '+919876543210');
      expect(PhoneUtils.normalize('0091 9876543210'), '+919876543210');
      expect(PhoneUtils.normalize('+1 (415) 555-2671'), '+14155552671');
      expect(PhoneUtils.normalize('+44 20 7946 0958'), '+442079460958');
    });
    test('repairs Excel artefacts', () {
      expect(PhoneUtils.normalize('9876543210.0'), '+919876543210');
      expect(PhoneUtils.normalize('9.87654321E9'), '+919876543210');
    });
    test('rejects invalid input', () {
      for (final bad in ['', '   ', '12345', '5876543210', 'abc', 'Ref9876543210', '+0123456789', '+9112345']) {
        expect(PhoneUtils.normalize(bad), isNull, reason: bad);
      }
    });
  });

  group('PhoneUtils.extractFromText', () {
    test('finds numbers across lines and ignores dates', () {
      const text = 'Call Rahul 98765 43210 or +91-9123456780.\n'
          'Date 2024-01-15, amount 1500.\nUS: +1 415 555 2671\n9876543210\n9988776655';
      expect(PhoneUtils.extractFromText(text),
          ['+919876543210', '+919123456780', '+14155552671', '+919876543210', '+919988776655']);
    });
  });

  group('TemplateUtils', () {
    test('renders case-insensitively, keeps unknown and Unicode', () {
      expect(TemplateUtils.render('नमस्ते {name} {Amount} {x}', {'Name': 'राहुल', 'amount': '500'}), 'नमस्ते राहुल 500 {x}');
    });
    test('detects unknown variables', () {
      expect(TemplateUtils.unknownVariables('{Name} {oops}', ['Name']), ['oops']);
    });
    test('segment counting', () {
      expect(TemplateUtils.analyse('a' * 160).parts, 1);
      expect(TemplateUtils.analyse('a' * 161).parts, 2);
      final u = TemplateUtils.analyse('नमस्ते ' * 12);
      expect(u.encoding, 'Unicode');
      expect(u.parts, 2);
    });
  });

  group('FileParserService', () {
    final parser = FileParserService();
    Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

    test('parses CSV with BOM, semicolons, blank rows, duplicate headers', () async {
      final f = await parser.parse(
        fileName: 'a.csv',
        bytes: bytes('\uFEFFName;Phone;Name\nRahul;9876543210;x\n;;\nAsha;+919123456780;y\n'),
      );
      expect(f.isTabular, isTrue);
      expect(f.headers, ['Name', 'Phone', 'Name 2']);
      expect(f.rows.length, 2);
      expect(f.guessPhoneColumn(), 1);
      expect(f.rows[1][1], '+919123456780');
    });

    test('TXT extraction and friendly errors', () async {
      final f = await parser.parse(fileName: 'a.txt', bytes: bytes('x 9876543210 y'));
      expect(f.isTabular, isFalse);
      expect(f.extractedNumbers, ['+919876543210']);
      expect(() => parser.parse(fileName: 'a.txt', bytes: bytes('no numbers here')), throwsA(isA<FileParseException>()));
      expect(() => parser.parse(fileName: 'a.csv', bytes: Uint8List(0)), throwsA(isA<FileParseException>()));
      expect(() => parser.parse(fileName: 'a.exe', bytes: bytes('x')), throwsA(isA<FileParseException>()));
    });
  });
}
