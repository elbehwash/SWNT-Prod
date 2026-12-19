import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';

/// The cashier's drawer (PAY-02, PAY-07): open with the starting cash, put cash in or take it out (a manager approves
/// taking out), check the X report during the shift, and close with a count. Any shortage is recorded with a note.
class SessionScreen extends StatefulWidget {
  const SessionScreen({super.key, required this.pos});
  final PosClient pos;
  @override
  State<SessionScreen> createState() => _SessionScreenState();
}

class _SessionScreenState extends State<SessionScreen> {
  Map<String, dynamic>? _report;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      await widget.pos.refreshMe();
      final s = widget.pos.session;
      _report = s == null ? null : (await widget.pos.api.get('/v1/pos/sessions/${s['id']}/report') as Map).cast();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _open() async {
    final c = TextEditingController(text: '0');
    final amount = await showDialog<int>(context: context, builder: (ctx) => AlertDialog(
      title: Text(tr(ctx, 'Open the drawer', 'افتح الدرج')),
      content: AmountField(controller: c, autofocus: true, label: tr(ctx, 'Cash in the drawer now', 'النقدية في الدرج الآن')),
      actions: [FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(140, 44)), onPressed: () => Navigator.pop(ctx, parseEgp(c.text)), child: Text(tr(ctx, 'Open session', 'افتح الجلسة')))],
    ));
    if (amount == null) return;
    try {
      await widget.pos.api.post('/v1/pos/sessions', {'openingCash': amount});
      await _load();
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _cash(String kind) async {
    final amount = TextEditingController();
    final reason = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: Text(kind == 'IN' ? tr(ctx, 'Put cash in', 'إيداع نقدية') : tr(ctx, 'Take cash out', 'سحب نقدية')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        AmountField(controller: amount, autofocus: true, label: tr(ctx, 'Amount', 'المبلغ')),
        const SizedBox(height: 12),
        TextField(controller: reason, decoration: InputDecoration(labelText: tr(ctx, 'Reason, e.g. change float, supplier', 'السبب: فكة، مورد…'))),
      ]),
      actions: [FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(120, 44)), onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Save', 'حفظ')))],
    ));
    if (ok != true || !mounted) return;
    final r = await withApproval(context, widget.pos, (a) => widget.pos.api.post('/v1/pos/sessions/${widget.pos.session!['id']}/cash',
        {'kind': kind, 'amount': parseEgp(amount.text) ?? 0, 'reason': reason.text.trim(), 'approval': ?a}));
    if (r != null) setState(() => _report = (r as Map).cast());
  }

  Future<void> _close() async {
    final counted = TextEditingController();
    final note = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: Text(tr(ctx, 'Close and count the drawer', 'اقفل الدرج واعدّ النقدية')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(tr(ctx, 'Count the cash and type what you have. The system compares it with what it expects.', 'عدّ النقدية واكتب المبلغ. النظام يقارنه بالمتوقع.')),
        const SizedBox(height: 12),
        AmountField(controller: counted, autofocus: true, label: tr(ctx, 'Cash counted', 'النقدية المعدودة')),
        const SizedBox(height: 12),
        TextField(controller: note, decoration: InputDecoration(labelText: tr(ctx, 'Note (needed if the count is off)', 'ملاحظة (مطلوبة لو فيه فرق)'))),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
        FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(140, 44)), onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Close session', 'اقفل الجلسة'))),
      ],
    ));
    if (ok != true || !mounted) return;
    final r = await withApproval(context, widget.pos, (a) => widget.pos.api.post('/v1/pos/sessions/${widget.pos.session!['id']}/close',
        {'countedCash': parseEgp(counted.text) ?? 0, if (note.text.trim().isNotEmpty) 'note': note.text.trim(), 'approval': ?a}));
    if (r == null || !mounted) return;
    await widget.pos.refreshMe();
    setState(() => _report = (r as Map).cast());
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final session = widget.pos.session;
    final r = _report;
    final closedZ = r != null && r['kind'] == 'Z';
    return ListView(padding: const EdgeInsets.all(16), children: [
      if (session == null && !closedZ)
        EmptyState(
          icon: Icons.point_of_sale,
          text: tr(context, 'Your drawer is closed. Open a session with the cash you start with to take payments.',
              'الدرج مقفول. افتح جلسة بالنقدية اللي بتبدأ بيها عشان تستلم مدفوعات.'),
          action: FilledButton.icon(style: FilledButton.styleFrom(minimumSize: const Size(200, 52)), onPressed: _open, icon: const Icon(Icons.lock_open), label: Text(tr(context, 'Open session', 'افتح جلسة'))),
        ),
      if (r != null) ReportCard(report: r),
      if (session != null) ...[
        const SizedBox(height: 16),
        Wrap(spacing: 12, runSpacing: 12, children: [
          OutlinedButton.icon(style: OutlinedButton.styleFrom(minimumSize: const Size(160, 48)), onPressed: () => _cash('IN'), icon: const Icon(Icons.add), label: Text(tr(context, 'Cash in', 'إيداع'))),
          OutlinedButton.icon(style: OutlinedButton.styleFrom(minimumSize: const Size(160, 48)), onPressed: () => _cash('OUT'), icon: const Icon(Icons.remove), label: Text(tr(context, 'Cash out', 'سحب'))),
          OutlinedButton.icon(style: OutlinedButton.styleFrom(minimumSize: const Size(160, 48)), onPressed: _load, icon: const Icon(Icons.refresh), label: Text(tr(context, 'Refresh X report', 'حدّث تقرير X'))),
          FilledButton.icon(style: FilledButton.styleFrom(minimumSize: const Size(200, 48), backgroundColor: PosColors.brandDark), onPressed: _close, icon: const Icon(Icons.lock), label: Text(tr(context, 'Close session (Z)', 'اقفل الجلسة (Z)'))),
        ]),
      ],
      if (closedZ && session == null) ...[
        const SizedBox(height: 16),
        Center(child: FilledButton.icon(style: FilledButton.styleFrom(minimumSize: const Size(220, 52)), onPressed: _open, icon: const Icon(Icons.lock_open), label: Text(tr(context, 'Open a new session', 'افتح جلسة جديدة')))),
      ],
    ]);
  }
}

/// X (during the shift) or Z (closed) report.
class ReportCard extends StatelessWidget {
  const ReportCard({super.key, required this.report});
  final Map<String, dynamic> report;
  @override
  Widget build(BuildContext context) {
    final r = report;
    final s = (r['session'] as Map).cast<String, dynamic>();
    final theme = Theme.of(context);
    Widget row(String a, int v, {bool strong = false, Color? color}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Expanded(child: Text(a, style: strong ? const TextStyle(fontWeight: FontWeight.w700) : null)),
            Text(egp(context, v), style: TextStyle(fontWeight: strong ? FontWeight.w800 : FontWeight.w500, color: color)),
          ]),
        );
    final diff = s['difference'] as int?;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Chip(label: Text(r['kind'] == 'X' ? tr(context, 'X report · open', 'تقرير X · مفتوحة') : tr(context, 'Z report · closed', 'تقرير Z · مقفولة')),
                backgroundColor: r['kind'] == 'X' ? PosColors.busy : PosColors.free),
            const SizedBox(width: 8),
            Expanded(child: Text(tr(context, 'Session #${s['number']} · ${s['staffName']} · ${s['businessDate']}', 'جلسة #${s['number']} · ${s['staffName']} · ${s['businessDate']}'),
                style: theme.textTheme.titleMedium)),
          ]),
          Text('${tr(context, 'Opened', 'فُتحت')} ${DateFormat('HH:mm').format(DateTime.parse(s['openedAt'] as String).toLocal())}'
              '${s['closedAt'] != null ? ' · ${tr(context, 'closed', 'قُفلت')} ${DateFormat('HH:mm').format(DateTime.parse(s['closedAt'] as String).toLocal())}' : ''}'),
          const Divider(),
          Text(tr(context, '${r['orders']} paid orders', '${r['orders']} طلب مدفوع'), style: theme.textTheme.titleSmall),
          row(tr(context, 'Sales before discounts', 'المبيعات قبل الخصم'), r['gross'] as int),
          if ((r['discounts'] as int) > 0) row(tr(context, 'Discounts', 'الخصومات'), -(r['discounts'] as int)),
          if ((r['serviceCharge'] as int) > 0) row(tr(context, 'Service charge', 'الخدمة'), r['serviceCharge'] as int),
          row(tr(context, 'VAT', 'ضريبة القيمة المضافة'), r['tax'] as int),
          row(tr(context, 'Paid by SWNTQ app', 'مدفوع بتطبيق سونتك'), r['swntqSales'] as int),
          if ((r['swntqRefunds'] as int) > 0) row(tr(context, 'Refunded to SWNTQ wallets', 'مسترد لمحافظ سونتك'), -(r['swntqRefunds'] as int)),
          if ((r['voids'] as int) > 0) Text(tr(context, '${r['voids']} voided item(s)', '${r['voids']} صنف ملغي'), style: const TextStyle(color: PosColors.danger)),
          const Divider(),
          Text(tr(context, 'Cash drawer', 'درج النقدية'), style: theme.textTheme.titleSmall),
          row(tr(context, 'Opening cash', 'نقدية البداية'), s['openingCash'] as int),
          row(tr(context, 'Cash sales', 'مبيعات كاش'), r['cashSales'] as int),
          if ((r['cashRefunds'] as int) > 0) row(tr(context, 'Cash refunds', 'استرداد كاش'), -(r['cashRefunds'] as int)),
          if ((r['cashIn'] as int) > 0) row(tr(context, 'Cash in', 'إيداع'), r['cashIn'] as int),
          if ((r['cashOut'] as int) > 0) row(tr(context, 'Cash out', 'سحب'), -(r['cashOut'] as int)),
          row(tr(context, 'Expected in drawer', 'المتوقع في الدرج'), r['expectedCash'] as int, strong: true),
          if (s['countedCash'] != null) ...[
            row(tr(context, 'Counted', 'المعدود'), s['countedCash'] as int, strong: true),
            row(diff == 0 ? tr(context, 'Difference: none', 'الفرق: لا يوجد') : diff! < 0 ? tr(context, 'Short', 'عجز') : tr(context, 'Over', 'زيادة'),
                diff ?? 0, strong: true, color: diff == 0 ? PosColors.brand : PosColors.danger),
            if (s['closeNote'] != null) Text('“${s['closeNote']}”'),
          ],
          if ((r['moves'] as List).isNotEmpty) ...[
            const Divider(),
            for (final m in (r['moves'] as List).cast<Map>())
              Text('${m['kind'] == 'IN' ? '+' : '−'} ${egp(context, m['amount'] as int)} · ${m['reason']} · ${m['staffName']}'),
          ],
          if ((r['topProducts'] as List).isNotEmpty) ...[
            const Divider(),
            Text(tr(context, 'Best sellers', 'الأكثر مبيعًا'), style: theme.textTheme.titleSmall),
            for (final p in (r['topProducts'] as List).cast<Map>().take(5)) Text('${p['qty']} × ${p['name']} · ${egp(context, p['total'] as int)}'),
          ],
        ]),
      ),
    );
  }
}
