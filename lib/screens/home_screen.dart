import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../models/sim_info.dart';
import '../models/sms_recipient.dart';
import '../services/file_parser_service.dart';
import '../services/sms_service.dart';
import '../utils/phone_utils.dart';
import '../utils/template_utils.dart';
import 'sending_report_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.themeMode, required this.onToggleTheme});

  final ThemeMode themeMode;
  final VoidCallback onToggleTheme;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

/// A candidate recipient before it becomes an [SmsRecipient].
class _Row {
  _Row(this.phone, this.vars);
  final String phone;
  final Map<String, String> vars;
}

/// Result of validating + de-duplicating the loaded data.
class _Prepared {
  _Prepared(this.valid, this.invalid, this.duplicates);
  final List<_Row> valid;
  final List<_Row> invalid;
  final int duplicates;
  static final empty = _Prepared(const [], const [], 0);
}

class _HomeScreenState extends State<HomeScreen> {
  final SmsService _sms = SmsService();
  final FileParserService _parser = FileParserService();

  final TextEditingController _msgCtrl = TextEditingController();
  final TextEditingController _numbersCtrl = TextEditingController();
  final FocusNode _msgFocus = FocusNode();

  ParsedFile? _file;
  bool _loading = false;
  String? _error;

  int _phoneCol = 0;
  bool _removeDuplicates = true;
  _Prepared _prepared = _Prepared.empty;

  // Android SIM state
  PermissionOutcome? _permission;
  List<SimInfo> _sims = const [];
  SimInfo? _selectedSim; // null => system default
  bool _simsLoading = false;

  RangeValues _delay = const RangeValues(2, 5);

  @override
  void initState() {
    super.initState();
    if (_sms.isAndroid) _loadSims(requestPermission: false);
  }

  @override
  void dispose() {
    _msgCtrl.dispose();
    _numbersCtrl.dispose();
    _msgFocus.dispose();
    _sms.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------------ SIMs

  Future<void> _loadSims({required bool requestPermission}) async {
    if (!_sms.isAndroid) return;
    setState(() => _simsLoading = true);
    var outcome = _permission;
    if (requestPermission || outcome == null) {
      outcome = requestPermission ? await _sms.ensureAndroidPermissions() : await _checkQuietly();
    }
    var sims = <SimInfo>[];
    if (outcome == PermissionOutcome.granted) sims = await _sms.getSimCards();
    if (!mounted) return;
    setState(() {
      _permission = outcome;
      _sims = sims;
      _simsLoading = false;
      if (_selectedSim == null || !sims.any((s) => s.subscriptionId == _selectedSim!.subscriptionId)) {
        _selectedSim = sims.isEmpty ? null : sims.firstWhere((s) => s.isDefaultSms, orElse: () => sims.first);
      }
    });
  }

  /// Check current grants without showing a dialog at app start.
  Future<PermissionOutcome> _checkQuietly() async {
    // ensureAndroidPermissions() prompts; for the silent check we try discovery directly:
    // it only returns SIMs when READ_PHONE_STATE is already granted.
    final sims = await _sms.getSimCards();
    return sims.isNotEmpty ? PermissionOutcome.granted : PermissionOutcome.denied;
  }

  // ------------------------------------------------------------------ file handling

  Future<void> _pickFile() async {
    setState(() {
      _error = null;
    });
    FilePickerResult? res;
    try {
      res = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: FileParserService.supportedExtensions,
        withData: true,
      );
    } catch (e) {
      setState(() => _error = 'Could not open the file picker: $e');
      return;
    }
    if (res == null || res.files.isEmpty) return;

    final picked = res.files.single;
    setState(() => _loading = true);
    try {
      Uint8List? bytes = picked.bytes;
      if (bytes == null && !kIsWeb && picked.path != null) bytes = await File(picked.path!).readAsBytes();
      if (bytes == null) throw FileParseException('The file could not be read. Try copying it to local storage first.');

      final parsed = await _parser.parse(fileName: picked.name, bytes: bytes);
      if (!mounted) return;
      setState(() {
        _file = parsed;
        _phoneCol = parsed.isTabular ? parsed.guessPhoneColumn() : 0;
        _numbersCtrl.text = parsed.extractedNumbers.join('\n');
        _recompute();
      });
    } on FileParseException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'Unexpected error while reading the file: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _clearFile() {
    setState(() {
      _file = null;
      _error = null;
      _numbersCtrl.clear();
      _prepared = _Prepared.empty;
    });
  }

  /// Validates + de-duplicates the loaded data. Called only when inputs change.
  void _recompute() {
    final f = _file;
    if (f == null) {
      _prepared = _Prepared.empty;
      return;
    }
    final seen = <String>{};
    final valid = <_Row>[];
    final invalid = <_Row>[];
    var dupes = 0;

    void add(String raw, Map<String, String> vars) {
      final n = PhoneUtils.normalize(raw);
      if (n == null) {
        invalid.add(_Row(raw.trim().isEmpty ? '(empty)' : raw.trim(), vars));
        return;
      }
      if (_removeDuplicates && !seen.add(n)) {
        dupes++;
        return;
      }
      valid.add(_Row(n, vars));
    }

    if (f.isTabular) {
      for (final row in f.rows) {
        add(row[_phoneCol], {for (var i = 0; i < f.headers.length; i++) f.headers[i]: row[i]});
      }
    } else {
      for (final token in _numbersCtrl.text.split(RegExp(r'[\n,;]+'))) {
        if (token.trim().isNotEmpty) add(token, const {});
      }
    }
    _prepared = _Prepared(valid, invalid, dupes);
  }

  // ------------------------------------------------------------------ composer

  void _insertVariable(String name) {
    final text = _msgCtrl.text;
    final sel = _msgCtrl.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final token = '{$name}';
    _msgCtrl.value = TextEditingValue(
      text: text.replaceRange(start, end, token),
      selection: TextSelection.collapsed(offset: start + token.length),
    );
    _msgFocus.requestFocus();
    setState(() {});
  }

  String get _previewMessage {
    final first = _prepared.valid.isEmpty ? null : _prepared.valid.first;
    return TemplateUtils.render(_msgCtrl.text, first?.vars ?? const {});
  }

  // ------------------------------------------------------------------ start

  Future<void> _start() async {
    final messenger = ScaffoldMessenger.of(context);
    if (_prepared.valid.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('There are no valid phone numbers to send to.')));
      return;
    }
    if (_msgCtrl.text.trim().isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('Please write a message first.')));
      return;
    }

    if (_sms.isAndroid) {
      final outcome = await _sms.ensureAndroidPermissions();
      if (outcome != PermissionOutcome.granted) {
        if (!mounted) return;
        setState(() => _permission = outcome);
        await _showPermissionDialog(outcome == PermissionOutcome.permanentlyDenied);
        return;
      }
      if (_sims.isEmpty) await _loadSims(requestPermission: false);
    }

    if (!mounted) return;
    final info = TemplateUtils.analyse(_previewMessage);
    final simText = !_sms.isAndroid
        ? 'You will confirm each message in the Messages app.'
        : _selectedSim == null
            ? 'Sending from the default SIM.'
            : 'Sending from ${_selectedSim!.title} (${_selectedSim!.subtitle}).';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Start sending?'),
        content: Text(
          '${_prepared.valid.length} message(s), about ${info.parts} SMS part(s) each (${info.encoding}).\n\n'
          '$simText\n\nCarrier charges apply to every SMS part.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Send')),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final template = _msgCtrl.text;
    var seq = DateTime.now().microsecondsSinceEpoch;
    final recipients = <SmsRecipient>[
      for (final r in _prepared.valid)
        SmsRecipient(
          id: 'r${seq++}',
          phone: r.phone,
          variables: r.vars,
          message: TemplateUtils.render(template, r.vars).trim(),
        ),
      // Keep invalid rows in the report so the user can see what was skipped.
      for (final r in _prepared.invalid)
        SmsRecipient(
          id: 'r${seq++}',
          phone: r.phone,
          variables: r.vars,
          message: TemplateUtils.render(template, r.vars).trim(),
          status: SmsStatus.failed,
          error: 'Invalid phone number',
        ),
    ];

    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SendingReportScreen(
        recipients: recipients,
        sms: _sms,
        sim: _selectedSim,
        minDelaySeconds: _delay.start.round(),
        maxDelaySeconds: _delay.end.round(),
      ),
    ));
  }

  Future<void> _showPermissionDialog(bool permanent) {
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.sms_failed_outlined),
        title: const Text('Permission needed'),
        content: Text(permanent
            ? 'SMS and Phone permissions are blocked. Open Settings > Permissions and allow "SMS" and "Phone" for this app.'
            : 'The app needs the SMS permission to send messages and the Phone permission to detect your SIM cards.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Not now')),
          if (permanent)
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                _sms.openSettings();
              },
              child: const Text('Open Settings'),
            ),
        ],
      ),
    );
  }

  void _showInvalidDialog() {
    final items = _prepared.invalid;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${items.length} invalid number(s)'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            shrinkWrap: true,
            children: [for (final r in items.take(100)) ListTile(dense: true, title: Text(r.phone))],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Bulk SMS Sender'),
        actions: [
          IconButton(
            tooltip: dark ? 'Switch to light mode' : 'Switch to dark mode',
            onPressed: widget.onToggleTheme,
            icon: Icon(dark ? Icons.light_mode_outlined : Icons.dark_mode_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_sms.isAssisted) const _IosBanner(),
                _section(1, 'Import contacts', _buildImport()),
                if (_file != null) _section(2, _file!.isTabular ? 'Map columns' : 'Review numbers', _buildMapping()),
                _section(3, 'Compose message', _buildComposer()),
                _section(4, _sms.isAndroid ? 'SIM & speed' : 'Sending mode', _sms.isAndroid ? _buildSimSection() : _buildIosInfo()),
                const SizedBox(height: 8),
                FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  onPressed: _loading ? null : _start,
                  icon: const Icon(Icons.send),
                  label: Text(_prepared.valid.isEmpty ? 'Start sending' : 'Send to ${_prepared.valid.length} recipient(s)'),
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _section(int step, String title, Widget child) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            CircleAvatar(radius: 13, child: Text('$step', style: const TextStyle(fontSize: 13))),
            const SizedBox(width: 10),
            Text(title, style: Theme.of(context).textTheme.titleMedium),
          ]),
          const SizedBox(height: 12),
          child,
        ]),
      ),
    );
  }

  // ---- 1. import

  Widget _buildImport() {
    final scheme = Theme.of(context).colorScheme;
    final f = _file;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (f == null)
        Text('CSV, Excel (.xlsx), PDF, Word (.docx) or text files.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant))
      else
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.description_outlined),
          title: Text(f.fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(f.isTabular ? '${f.rows.length} rows, ${f.headers.length} columns' : '${f.extractedNumbers.length} numbers found'),
          trailing: IconButton(onPressed: _clearFile, icon: const Icon(Icons.close), tooltip: 'Remove file'),
        ),
      const SizedBox(height: 8),
      FilledButton.tonalIcon(
        onPressed: _loading ? null : _pickFile,
        icon: _loading
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.upload_file),
        label: Text(f == null ? 'Choose file' : 'Choose a different file'),
      ),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(Icons.error_outline, size: 18, color: scheme.error),
            const SizedBox(width: 8),
            Expanded(child: Text(_error!, style: TextStyle(color: scheme.error))),
          ]),
        ),
    ]);
  }

  // ---- 2. mapping / review

  Widget _buildMapping() {
    final f = _file!;
    final scheme = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (f.isTabular) ...[
        DropdownButtonFormField<int>(
          key: ValueKey('phoneCol$_phoneCol'),
          initialValue: _phoneCol,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Phone number column', border: OutlineInputBorder()),
          items: [for (var i = 0; i < f.headers.length; i++) DropdownMenuItem(value: i, child: Text(f.headers[i], overflow: TextOverflow.ellipsis))],
          onChanged: (v) => setState(() {
            _phoneCol = v ?? 0;
            _recompute();
          }),
        ),
        const SizedBox(height: 12),
        Text('Preview (first ${f.rows.length < 5 ? f.rows.length : 5} rows)', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 6),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            headingRowHeight: 40,
            dataRowMinHeight: 36,
            dataRowMaxHeight: 40,
            columns: [
              for (var i = 0; i < f.headers.length; i++)
                DataColumn(
                  label: Row(children: [
                    if (i == _phoneCol) Icon(Icons.phone, size: 14, color: scheme.primary),
                    if (i == _phoneCol) const SizedBox(width: 4),
                    Text(f.headers[i], style: TextStyle(fontWeight: FontWeight.bold, color: i == _phoneCol ? scheme.primary : null)),
                  ]),
                ),
            ],
            rows: [
              for (final r in f.rows.take(5))
                DataRow(cells: [for (final c in r) DataCell(ConstrainedBox(constraints: const BoxConstraints(maxWidth: 180), child: Text(c, overflow: TextOverflow.ellipsis)))]),
            ],
          ),
        ),
      ] else ...[
        Text('Numbers were extracted automatically. Edit, add or delete lines - one number per line.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
        const SizedBox(height: 8),
        TextField(
          controller: _numbersCtrl,
          minLines: 4,
          maxLines: 10,
          keyboardType: TextInputType.multiline,
          decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '+919876543210'),
          onChanged: (_) => setState(_recompute),
        ),
      ],
      const SizedBox(height: 8),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Remove duplicate numbers'),
        value: _removeDuplicates,
        onChanged: (v) => setState(() {
          _removeDuplicates = v;
          _recompute();
        }),
      ),
      Wrap(spacing: 8, runSpacing: 6, children: [
        _pill(Icons.check_circle_outline, '${_prepared.valid.length} valid', Colors.green.shade600),
        if (_prepared.duplicates > 0) _pill(Icons.content_copy, '${_prepared.duplicates} duplicates removed', Colors.orange.shade700),
        if (_prepared.invalid.isNotEmpty)
          ActionChip(
            avatar: Icon(Icons.warning_amber, size: 18, color: scheme.error),
            label: Text('${_prepared.invalid.length} invalid (tap to view)'),
            onPressed: _showInvalidDialog,
          ),
      ]),
    ]);
  }

  Widget _pill(IconData icon, String label, Color color) => Chip(
        avatar: Icon(icon, size: 18, color: color),
        label: Text(label),
      );

  // ---- 3. composer

  Widget _buildComposer() {
    final f = _file;
    final scheme = Theme.of(context).colorScheme;
    final info = TemplateUtils.analyse(_previewMessage);
    final unknown = f != null && f.isTabular ? TemplateUtils.unknownVariables(_msgCtrl.text, f.headers) : const <String>[];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (f != null && f.isTabular) ...[
        Text('Tap a variable to insert it:', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final h in f.headers) ActionChip(label: Text('{$h}'), onPressed: () => _insertVariable(h)),
        ]),
        const SizedBox(height: 12),
      ],
      TextField(
        controller: _msgCtrl,
        focusNode: _msgFocus,
        minLines: 4,
        maxLines: 8,
        keyboardType: TextInputType.multiline,
        textCapitalization: TextCapitalization.sentences,
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          labelText: 'Message',
          hintText: f != null && f.isTabular && f.headers.isNotEmpty ? 'Hello {${f.headers.first}}, ...' : 'Type your message',
          helperText: '${info.length} chars - ${info.encoding} - ${info.parts} SMS part(s)',
        ),
        onChanged: (_) => setState(() {}),
      ),
      if (unknown.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text('Unknown variable(s): ${unknown.map((e) => '{$e}').join(', ')} - they will be sent as typed.',
              style: TextStyle(color: scheme.error)),
        ),
      if (_msgCtrl.text.trim().isNotEmpty && _prepared.valid.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text('Preview for ${_prepared.valid.first.phone}', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(12)),
          child: Text(_previewMessage),
        ),
      ],
    ]);
  }

  // ---- 4. SIM (Android)

  Widget _buildSimSection() {
    final scheme = Theme.of(context).colorScheme;
    final children = <Widget>[];

    if (_simsLoading) {
      children.add(const Padding(padding: EdgeInsets.all(8), child: LinearProgressIndicator()));
    } else if (_permission != PermissionOutcome.granted) {
      children.addAll([
        Text('Allow SMS and Phone access to detect your SIM cards and send messages.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant)),
        const SizedBox(height: 8),
        FilledButton.tonalIcon(
          onPressed: () async {
            await _loadSims(requestPermission: true);
            if (_permission == PermissionOutcome.permanentlyDenied && mounted) {
              await _showPermissionDialog(true);
            }
          },
          icon: const Icon(Icons.sim_card_outlined),
          label: const Text('Grant permissions'),
        ),
      ]);
    } else if (_sims.isEmpty) {
      children.add(const Text('No active SIM found. The message will use the system default SIM, if any.'));
    } else {
      children.add(RadioGroup<int>(
        groupValue: _selectedSim?.subscriptionId ?? -1,
        onChanged: (v) => setState(() {
          _selectedSim = v == -1 ? null : _sims.firstWhere((s) => s.subscriptionId == v);
        }),
        child: Column(children: [
          for (final s in _sims)
            RadioListTile<int>(
              contentPadding: EdgeInsets.zero,
              value: s.subscriptionId,
              title: Text(s.title + (s.isDefaultSms ? '  (default for SMS)' : '')),
              subtitle: Text(s.subtitle),
              secondary: const Icon(Icons.sim_card_outlined),
            ),
          const RadioListTile<int>(
            contentPadding: EdgeInsets.zero,
            value: -1,
            title: Text('System default'),
            secondary: Icon(Icons.phone_android),
          ),
        ]),
      ));
    }

    children.addAll([
      const SizedBox(height: 12),
      Text('Delay between messages: ${_delay.start.round()}-${_delay.end.round()} seconds', style: Theme.of(context).textTheme.labelLarge),
      RangeSlider(
        values: _delay,
        min: 1,
        max: 30,
        divisions: 29,
        labels: RangeLabels('${_delay.start.round()}s', '${_delay.end.round()}s'),
        onChanged: (v) => setState(() => _delay = v),
      ),
      Text(
        'Keep the app open while sending. Android may ask you to confirm when an app sends many messages; choose "Always allow".',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
    ]);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: children);
  }

  Widget _buildIosInfo() {
    return Text(
      'Messages are sent one by one through the Messages app. After each one, return here and tap "Yes, sent" to move to the next recipient.',
      style: Theme.of(context).textTheme.bodyMedium,
    );
  }
}

class _IosBanner extends StatelessWidget {
  const _IosBanner();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.tertiaryContainer,
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.info_outline, color: scheme.onTertiaryContainer),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'On iPhone, Apple does not allow apps to send SMS silently or choose a SIM. '
              'We open the Messages app with each number and text ready - you just tap Send once per recipient, '
              'and we keep track of the queue for you.',
              style: TextStyle(color: scheme.onTertiaryContainer),
            ),
          ),
        ]),
      ),
    );
  }
}
