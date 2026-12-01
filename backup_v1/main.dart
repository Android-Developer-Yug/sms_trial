import 'dart:convert';
import 'dart:io';

import 'package:csv/csv.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

void main() {
  runApp(const BulkSenderApp());
}

class BulkSenderApp extends StatelessWidget {
  const BulkSenderApp({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'VaniBlast Pro',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0F766E),
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF8FAFC),
        cardTheme: CardThemeData(
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: Colors.grey.shade200),
          ),
        ),
      ),
      home: const DashboardScreen(),
    );
  }
}

class ContactRecord {
  final String name;
  final String rawPhone;
  final String message;
  String status; // 'Pending', 'Sent', 'Opened', 'Failed'
  String? errorDetails;

  ContactRecord({
    required this.name,
    required this.rawPhone,
    required this.message,
    this.status = 'Pending',
    this.errorDetails,
  });

  String get formattedPhone => rawPhone.replaceAll(RegExp(r'[^\d+]'), '');
}

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({Key? key}) : super(key: key);

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  static const platform = MethodChannel('com.example.sms_trial/sms');

  List<ContactRecord> _contacts = [];
  List<List<dynamic>> _rawCsvData = [];
  bool _isProcessing = false;
  int _currentIndex = 0;
  double _delaySeconds = 2.0;
  int _selectedSimSlot = 0; // 0 = SIM 1, 1 = SIM 2

  int get _successCount =>
      _contacts.where((c) => c.status == 'Sent' || c.status == 'Opened').length;
  int get _failedCount => _contacts.where((c) => c.status == 'Failed').length;

  Future<void> _importCSV() async {
    try {
      FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['csv'],
        withData: true, // Unicode UTF-8 handling ke liye safe byte array
      );

      if (result != null) {
        List<List<dynamic>> fields = [];
        if (result.files.single.bytes != null) {
          final csvString = utf8.decode(
            result.files.single.bytes!,
            allowMalformed: true,
          );
          fields = const CsvToListConverter().convert(csvString);
        } else if (result.files.single.path != null) {
          final input = File(result.files.single.path!).openRead();
          fields = await input
              .transform(utf8.decoder)
              .transform(const CsvToListConverter())
              .toList();
        }

        if (fields.isEmpty) return;

        setState(() {
          _rawCsvData = fields;
        });

        _showColumnMappingBottomSheet(
          fields.first.map((e) => e.toString()).toList(),
        );
      }
    } catch (e) {
      _showSnackBar('Error reading CSV file: $e', isError: true);
    }
  }

  void _showColumnMappingBottomSheet(List<String> headers) {
    int nameColIndex = 0;
    int phoneColIndex = headers.length > 1 ? 1 : 0;
    int messageColIndex = headers.length > 2 ? 2 : (headers.length > 1 ? 1 : 0);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            return Padding(
              padding: EdgeInsets.only(
                top: 24,
                left: 20,
                right: 20,
                bottom: MediaQuery.of(context).viewInsets.bottom + 24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: const [
                      Icon(Icons.tune_rounded, color: Color(0xFF0F766E)),
                      SizedBox(width: 8),
                      Text(
                        'Map CSV Columns',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  _buildDropdownSelect('Name Column', nameColIndex, headers, (
                    val,
                  ) {
                    setModalState(() => nameColIndex = val!);
                  }),
                  const SizedBox(height: 12),
                  _buildDropdownSelect(
                    'Phone Number Column',
                    phoneColIndex,
                    headers,
                    (val) {
                      setModalState(() => phoneColIndex = val!);
                    },
                  ),
                  const SizedBox(height: 12),
                  _buildDropdownSelect(
                    'Message Text Column',
                    messageColIndex,
                    headers,
                    (val) {
                      setModalState(() => messageColIndex = val!);
                    },
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0F766E),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: () {
                        _mapCsvToContacts(
                          nameColIndex,
                          phoneColIndex,
                          messageColIndex,
                        );
                        Navigator.pop(context);
                      },
                      child: const Text(
                        'Confirm Mapping & Import',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildDropdownSelect(
    String label,
    int currentValue,
    List<String> headers,
    ValueChanged<int?> onChanged,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontWeight: FontWeight.w600,
            fontSize: 13,
            color: Colors.black,
          ),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: const Color(0xFFF1F5F9),
            borderRadius: BorderRadius.circular(10),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<int>(
              isExpanded: true,
              value: currentValue,
              items: List.generate(
                headers.length,
                (i) => DropdownMenuItem(
                  value: i,
                  child: Text(
                    headers[i].isEmpty ? 'Column ${i + 1}' : headers[i],
                  ),
                ),
              ),
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );
  }

  void _mapCsvToContacts(int nameIndex, int phoneIndex, int messageIndex) {
    List<ContactRecord> loaded = [];
    for (int i = 1; i < _rawCsvData.length; i++) {
      final row = _rawCsvData[i];
      if (row.length > phoneIndex && row.length > messageIndex) {
        final name = row.length > nameIndex
            ? row[nameIndex].toString().trim()
            : 'User';
        final phone = row[phoneIndex].toString().trim();
        var msg = row[messageIndex].toString().trim();

        msg = msg.replaceAll('{name}', name);

        if (phone.isNotEmpty && msg.isNotEmpty) {
          loaded.add(ContactRecord(name: name, rawPhone: phone, message: msg));
        }
      }
    }
    setState(() {
      _contacts = loaded;
      _currentIndex = 0;
    });
    _showSnackBar('Successfully imported ${loaded.length} contacts');
  }

  Future<void> _startBulkSMS({bool retryFailedOnly = false}) async {
    var smsStatus = await Permission.sms.request();
    var phoneStatus = await Permission.phone.request();

    if (!smsStatus.isGranted || !phoneStatus.isGranted) {
      _showSnackBar(
        'SMS and Phone state permissions are required',
        isError: true,
      );
      return;
    }

    setState(() {
      _isProcessing = true;
      _currentIndex = 0;
    });

    for (int i = 0; i < _contacts.length; i++) {
      if (!_isProcessing) break;
      if (retryFailedOnly && _contacts[i].status != 'Failed') continue;

      setState(() => _currentIndex = i + 1);

      try {
        await platform.invokeMethod('sendSMS', {
          'phone': _contacts[i].formattedPhone,
          'message': _contacts[i].message,
          'simSlot': _selectedSimSlot,
        });
        setState(() {
          _contacts[i].status = 'Sent';
          _contacts[i].errorDetails = null;
        });
      } catch (e) {
        setState(() {
          _contacts[i].status = 'Failed';
          _contacts[i].errorDetails = e.toString();
        });
      }

      await Future.delayed(
        Duration(milliseconds: (_delaySeconds * 1000).toInt()),
      );
    }

    setState(() => _isProcessing = false);
    _showSnackBar('SMS Processing Complete');
  }

  Future<void> _startBulkWhatsApp() async {
    setState(() {
      _isProcessing = true;
      _currentIndex = 0;
    });

    for (int i = 0; i < _contacts.length; i++) {
      if (!_isProcessing) break;

      setState(() => _currentIndex = i + 1);

      final cleanPhone = _contacts[i].formattedPhone;
      final encodedMsg = Uri.encodeComponent(_contacts[i].message);
      final waUri = Uri.parse(
        "whatsapp://send?phone=$cleanPhone&text=$encodedMsg",
      );

      if (await canLaunchUrl(waUri)) {
        await launchUrl(waUri, mode: LaunchMode.externalApplication);
        setState(() => _contacts[i].status = 'Opened');
      } else {
        setState(() {
          _contacts[i].status = 'Failed';
          _contacts[i].errorDetails = 'WhatsApp app not installed';
        });
      }

      await Future.delayed(
        Duration(milliseconds: (_delaySeconds * 1000).toInt()),
      );
    }

    setState(() => _isProcessing = false);
    _showSnackBar('WhatsApp Dispatch Complete');
  }

  void _cancelDispatch() {
    setState(() => _isProcessing = false);
  }

  void _showSnackBar(String msg, {bool isError = false}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: isError
            ? Colors.red.shade700
            : const Color(0xFF0F766E),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            // Dynamic VaniBlast Pro Logo Badge
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF0F766E), Color(0xFF14B8A6)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(10),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF0F766E).withOpacity(0.3),
                    blurRadius: 6,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: const Icon(
                Icons.bolt_rounded,
                color: Colors.white,
                size: 20,
              ),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                Text(
                  'VaniBlast Pro',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                    color: Color(0xFF0F766E),
                  ),
                ),
                Text(
                  'Unicode & SIM Suite',
                  style: TextStyle(
                    fontSize: 10,
                    color: Colors.grey,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ],
        ),
        backgroundColor: Colors.white,
        elevation: 0.5,
        actions: [
          IconButton(
            icon: const Icon(
              Icons.file_upload_outlined,
              color: Color(0xFF0F766E),
            ),
            tooltip: 'Import CSV',
            onPressed: _isProcessing ? null : _importCSV,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Column(
        children: [
          // Control Panel Dashboard
          Container(
            padding: const EdgeInsets.all(16.0),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(bottom: Radius.circular(20)),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    _buildStatCard(
                      'Total',
                      '${_contacts.length}',
                      Colors.blueGrey,
                      Icons.group_outlined,
                    ),
                    const SizedBox(width: 8),
                    _buildStatCard(
                      'Sent',
                      '$_successCount',
                      Colors.teal,
                      Icons.check_circle_outline,
                    ),
                    const SizedBox(width: 8),
                    _buildStatCard(
                      'Failed',
                      '$_failedCount',
                      Colors.red,
                      Icons.error_outline,
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // SIM & Speed Control Bar
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.sim_card_outlined,
                        size: 20,
                        color: Color(0xFF0F766E),
                      ),
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value: _selectedSimSlot,
                          items: const [
                            DropdownMenuItem(
                              value: 0,
                              child: Text('SIM 1 Slot'),
                            ),
                            DropdownMenuItem(
                              value: 1,
                              child: Text('SIM 2 Slot'),
                            ),
                          ],
                          onChanged: _isProcessing
                              ? null
                              : (val) =>
                                    setState(() => _selectedSimSlot = val!),
                        ),
                      ),
                      const Spacer(),
                      Text(
                        'Delay: ${_delaySeconds.toStringAsFixed(1)}s',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      SizedBox(
                        width: 90,
                        child: Slider(
                          value: _delaySeconds,
                          min: 0.5,
                          max: 5.0,
                          divisions: 9,
                          activeColor: const Color(0xFF0F766E),
                          onChanged: _isProcessing
                              ? null
                              : (v) => setState(() => _delaySeconds = v),
                        ),
                      ),
                    ],
                  ),
                ),

                if (_isProcessing) ...[
                  const SizedBox(height: 16),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: LinearProgressIndicator(
                      value: _contacts.isEmpty
                          ? 0
                          : _currentIndex / _contacts.length,
                      minHeight: 8,
                      backgroundColor: Colors.grey.shade200,
                      valueColor: const AlwaysStoppedAnimation<Color>(
                        Color(0xFF0F766E),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Processing $_currentIndex of ${_contacts.length}...',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade700,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      InkWell(
                        onTap: _cancelDispatch,
                        child: const Text(
                          'STOP',
                          style: TextStyle(
                            color: Colors.red,
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 8),

          // Queue List
          Expanded(
            child: _contacts.isEmpty
                ? Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.dashboard_customize_outlined,
                          size: 64,
                          color: Colors.grey.shade300,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'No Broadcast List Loaded',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: Colors.grey.shade700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Import a CSV file to begin sending messages.',
                          style: TextStyle(
                            fontSize: 13,
                            color: Colors.grey.shade500,
                          ),
                        ),
                        const SizedBox(height: 16),
                        OutlinedButton.icon(
                          onPressed: _importCSV,
                          icon: const Icon(Icons.add_rounded),
                          label: const Text('Select CSV File'),
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 6,
                    ),
                    itemCount: _contacts.length,
                    itemBuilder: (context, index) {
                      final item = _contacts[index];
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 4,
                          ),
                          leading: CircleAvatar(
                            backgroundColor: const Color(
                              0xFF0F766E,
                            ).withOpacity(0.1),
                            child: Text(
                              '${index + 1}',
                              style: const TextStyle(
                                color: Color(0xFF0F766E),
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          title: Row(
                            children: [
                              Text(
                                item.name,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                '(${item.rawPhone})',
                                style: TextStyle(
                                  color: Colors.grey.shade600,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                          subtitle: Text(
                            item.message,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.grey.shade700,
                              fontSize: 12,
                            ),
                          ),
                          trailing: _buildStatusBadge(item.status),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),

      // Actions Panel
      bottomNavigationBar: _contacts.isEmpty
          ? null
          : Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(20),
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.04),
                    blurRadius: 10,
                    offset: const Offset(0, -2),
                  ),
                ],
              ),
              child: SafeArea(
                child: Row(
                  children: [
                    if (_failedCount > 0 && !_isProcessing) ...[
                      IconButton.filledTonal(
                        icon: const Icon(
                          Icons.refresh_rounded,
                          color: Colors.red,
                        ),
                        tooltip: 'Retry Failed Only',
                        onPressed: () => _startBulkSMS(retryFailedOnly: true),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: _isProcessing ? null : () => _startBulkSMS(),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF0F766E),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        icon: const Icon(Icons.textsms_outlined, size: 18),
                        label: const Text(
                          'Send SMS',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: _isProcessing ? null : _startBulkWhatsApp,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF16A34A),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        icon: const Icon(Icons.chat_outlined, size: 18),
                        label: const Text(
                          'WhatsApp',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildStatCard(
    String label,
    String value,
    Color color,
    IconData icon,
  ) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        decoration: BoxDecoration(
          color: color.withOpacity(0.08),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(height: 2),
            Text(
              value,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: color.withOpacity(0.8),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusBadge(String status) {
    Color bg;
    Color fg;

    switch (status) {
      case 'Sent':
      case 'Opened':
        bg = Colors.green.shade50;
        fg = Colors.green.shade700;
        break;
      case 'Failed':
        bg = Colors.red.shade50;
        fg = Colors.red.shade700;
        break;
      default:
        bg = Colors.grey.shade100;
        fg = Colors.grey.shade600;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        status,
        style: TextStyle(color: fg, fontSize: 11, fontWeight: FontWeight.bold),
      ),
    );
  }
}
