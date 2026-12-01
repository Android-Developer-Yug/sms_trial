import 'package:flutter/material.dart';

import '../models/sim_info.dart';
import '../models/sms_recipient.dart';
import '../services/report_export_service.dart';
import '../services/sending_controller.dart';
import '../services/sms_service.dart';

/// Live sending dashboard + final report.
class SendingReportScreen extends StatefulWidget {
  const SendingReportScreen({
    super.key,
    required this.recipients,
    required this.sms,
    required this.sim,
    required this.minDelaySeconds,
    required this.maxDelaySeconds,
  });

  final List<SmsRecipient> recipients;
  final SmsService sms;
  final SimInfo? sim;
  final int minDelaySeconds;
  final int maxDelaySeconds;

  @override
  State<SendingReportScreen> createState() => _SendingReportScreenState();
}

enum _Filter { all, pending, sent, delivered, failed }

class _SendingReportScreenState extends State<SendingReportScreen> {
  late final SendingController _c;
  final ReportExportService _exporter = ReportExportService();
  _Filter _filter = _Filter.all;
  bool _exporting = false;

  @override
  void initState() {
    super.initState();
    _c = SendingController(
      recipients: widget.recipients,
      sms: widget.sms,
      sim: widget.sim,
      minDelaySeconds: widget.minDelaySeconds,
      maxDelaySeconds: widget.maxDelaySeconds,
    );
    if (widget.sms.isAndroid) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _c.startAndroid());
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  bool _matches(SmsRecipient r) => switch (_filter) {
        _Filter.all => true,
        _Filter.pending => r.status == SmsStatus.pending || r.status == SmsStatus.sending,
        _Filter.sent => r.status == SmsStatus.sent || r.status == SmsStatus.delivered,
        _Filter.delivered => r.status == SmsStatus.delivered,
        _Filter.failed => r.status == SmsStatus.failed,
      };

  Future<bool> _confirmLeave() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Stop sending?'),
        content: const Text('Messages already sent cannot be recalled. Unsent recipients will stay Pending.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep sending')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Stop & leave')),
        ],
      ),
    );
    if (leave == true) {
      _c.cancel();
      _c.cancelIos();
    }
    return leave == true;
  }

  Future<void> _export(ReportFormat format) async {
    setState(() => _exporting = true);
    try {
      await _exporter.exportAndShare(widget.recipients, format);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Export failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  void _showExportSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.table_view_outlined),
            title: const Text('Export as CSV'),
            subtitle: const Text('Opens in Excel / Sheets, UTF-8 with Hindi support'),
            onTap: () {
              Navigator.pop(ctx);
              _export(ReportFormat.csv);
            },
          ),
          ListTile(
            leading: const Icon(Icons.grid_on_outlined),
            title: const Text('Export as Excel (.xlsx)'),
            onTap: () {
              Navigator.pop(ctx);
              _export(ReportFormat.xlsx);
            },
          ),
        ]),
      ),
    );
  }

  Future<void> _retryFailed() async {
    final n = _c.requeueFailed();
    if (n == 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No retryable failures.')));
      return;
    }
    if (widget.sms.isAndroid) _c.startAndroid();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final visible = widget.recipients.where(_matches).toList();
        final isAndroid = widget.sms.isAndroid;

        return PopScope(
          canPop: !_c.running,
          onPopInvokedWithResult: (didPop, _) async {
            if (didPop) return;
            if (await _confirmLeave() && context.mounted) Navigator.pop(context);
          },
          child: Scaffold(
            appBar: AppBar(
              title: const Text('Sending Report'),
              actions: [
                IconButton(
                  tooltip: 'Export report',
                  onPressed: _exporting ? null : _showExportSheet,
                  icon: _exporting
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.ios_share),
                ),
              ],
            ),
            body: Column(
              children: [
                _ProgressHeader(c: _c, isAndroid: isAndroid, sim: widget.sim),
                if (_c.abortReason != null)
                  MaterialBanner(
                    backgroundColor: scheme.errorContainer,
                    content: Text('Stopped: ${_c.abortReason}', style: TextStyle(color: scheme.onErrorContainer)),
                    leading: Icon(Icons.error_outline, color: scheme.onErrorContainer),
                    actions: const [SizedBox.shrink()],
                  ),
                if (isAndroid) _AndroidControls(c: _c, onRetry: _retryFailed) else _IosPanel(c: _c),
                _FilterBar(
                  selected: _filter,
                  onChanged: (f) => setState(() => _filter = f),
                  c: _c,
                ),
                const Divider(height: 1),
                Expanded(
                  child: visible.isEmpty
                      ? const Center(child: Text('No recipients in this view.'))
                      : ListView.separated(
                          itemCount: visible.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (_, i) => _RecipientTile(r: visible[i]),
                        ),
                ),
              ],
            ),
            bottomNavigationBar: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: FilledButton.icon(
                  onPressed: _exporting ? null : _showExportSheet,
                  icon: const Icon(Icons.download_outlined),
                  label: const Text('Export Report to CSV / Excel'),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------

class _ProgressHeader extends StatelessWidget {
  const _ProgressHeader({required this.c, required this.isAndroid, required this.sim});
  final SendingController c;
  final bool isAndroid;
  final SimInfo? sim;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final status = c.isFinished
        ? 'Completed'
        : c.cancelled && !c.running
            ? 'Stopped'
            : c.paused
                ? 'Paused'
                : c.running
                    ? 'Sending...'
                    : isAndroid
                        ? 'Ready'
                        : 'Waiting for you';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text(status, style: Theme.of(context).textTheme.titleMedium),
            const Spacer(),
            Text('${c.doneCount} / ${c.total}  (${(c.progress * 100).toStringAsFixed(0)}%)'),
          ]),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(value: c.progress, minHeight: 10),
          ),
          if (isAndroid)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                sim == null ? 'Using default SIM' : 'Using ${sim!.title} - ${sim!.subtitle}',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          const SizedBox(height: 12),
          Row(children: [
            _StatCard('Total', c.total, scheme.primary),
            _StatCard('Sent', c.sentCount, Colors.green.shade600),
            _StatCard('Failed', c.failedCount, scheme.error),
            _StatCard('Pending', c.pendingCount, Colors.orange.shade700),
          ]),
        ],
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard(this.label, this.value, this.color);
  final String label;
  final int value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Card(
        margin: const EdgeInsets.symmetric(horizontal: 3),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Column(children: [
            Text('$value', style: Theme.of(context).textTheme.titleLarge?.copyWith(color: color, fontWeight: FontWeight.bold)),
            const SizedBox(height: 2),
            Text(label, style: Theme.of(context).textTheme.labelMedium),
          ]),
        ),
      ),
    );
  }
}

class _AndroidControls extends StatelessWidget {
  const _AndroidControls({required this.c, required this.onRetry});
  final SendingController c;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Wrap(spacing: 8, runSpacing: 4, children: [
        if (c.running && !c.paused)
          FilledButton.tonalIcon(onPressed: c.pause, icon: const Icon(Icons.pause), label: const Text('Pause')),
        if (c.running && c.paused)
          FilledButton.icon(onPressed: c.resume, icon: const Icon(Icons.play_arrow), label: const Text('Resume')),
        if (c.running)
          OutlinedButton.icon(
            onPressed: c.cancel,
            icon: const Icon(Icons.stop),
            label: const Text('Cancel'),
            style: OutlinedButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
          ),
        if (!c.running && c.pendingCount > 0)
          FilledButton.icon(onPressed: c.startAndroid, icon: const Icon(Icons.play_arrow), label: const Text('Continue sending')),
        if (!c.running && c.failedCount > 0)
          OutlinedButton.icon(onPressed: onRetry, icon: const Icon(Icons.refresh), label: const Text('Retry failed')),
      ]),
    );
  }
}

/// iOS: one-tap-per-recipient assisted queue.
class _IosPanel extends StatelessWidget {
  const _IosPanel({required this.c});
  final SendingController c;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final cur = c.currentIos;
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      color: scheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: cur == null
            ? Row(children: [
                const Icon(Icons.check_circle_outline),
                const SizedBox(width: 10),
                const Expanded(child: Text('Queue finished.')),
                if (c.failedCount > 0)
                  TextButton(
                    onPressed: c.requeueFailed,
                    child: const Text('Retry failed'),
                  ),
              ])
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Next: ${cur.phone}', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(
                  cur.message,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                if (cur.status == SmsStatus.pending)
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: c.openCurrentIos,
                      icon: const Icon(Icons.message_outlined),
                      label: const Text('Open Messages'),
                    ),
                  )
                else ...[
                  const Text('Did you tap Send in Messages?'),
                  const SizedBox(height: 8),
                  Row(children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () => c.confirmIos(sent: true),
                        icon: const Icon(Icons.check),
                        label: const Text('Yes, sent'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => c.confirmIos(sent: false),
                        icon: const Icon(Icons.close),
                        label: const Text('Skip'),
                      ),
                    ),
                    IconButton(tooltip: 'Reopen Messages', onPressed: c.openCurrentIos, icon: const Icon(Icons.replay)),
                  ]),
                ],
              ]),
      ),
    );
  }
}

class _FilterBar extends StatelessWidget {
  const _FilterBar({required this.selected, required this.onChanged, required this.c});
  final _Filter selected;
  final ValueChanged<_Filter> onChanged;
  final SendingController c;

  @override
  Widget build(BuildContext context) {
    final tabs = <_Filter, String>{
      _Filter.all: 'All (${c.total})',
      _Filter.pending: 'Pending (${c.pendingCount})',
      _Filter.sent: 'Sent (${c.sentCount})',
      _Filter.delivered: 'Delivered (${c.deliveredCount})',
      _Filter.failed: 'Failed (${c.failedCount})',
    };
    return SizedBox(
      height: 52,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        children: [
          for (final e in tabs.entries)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(e.value),
                selected: selected == e.key,
                onSelected: (_) => onChanged(e.key),
              ),
            ),
        ],
      ),
    );
  }
}

class _RecipientTile extends StatelessWidget {
  const _RecipientTile({required this.r});
  final SmsRecipient r;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (color, icon) = switch (r.status) {
      SmsStatus.pending => (scheme.outline, Icons.schedule),
      SmsStatus.sending => (Colors.orange.shade700, Icons.send),
      SmsStatus.sent => (Colors.green.shade600, Icons.done),
      SmsStatus.delivered => (Colors.green.shade800, Icons.done_all),
      SmsStatus.failed => (scheme.error, Icons.error_outline),
    };
    return ListTile(
      dense: true,
      leading: r.status == SmsStatus.sending
          ? SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5, color: color))
          : Icon(icon, color: color),
      title: Text(r.phone),
      subtitle: Text(
        r.error != null && r.error!.isNotEmpty ? r.error! : r.message,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: r.status == SmsStatus.failed ? TextStyle(color: scheme.error) : null,
      ),
      trailing: Chip(
        label: Text(r.status.label),
        visualDensity: VisualDensity.compact,
        side: BorderSide(color: color),
        labelStyle: TextStyle(color: color, fontSize: 12),
      ),
    );
  }
}
