import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import '../session.dart';
import 'backoffice.dart';

String _d(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// Sales by business day, payment method, product, channel and staff.
class SalesReport extends StatefulWidget {
  const SalesReport({super.key, required this.pos});
  final PosClient pos;
  @override
  State<SalesReport> createState() => _SalesReportState();
}

class _SalesReportState extends State<SalesReport> {
  late DateTimeRange _range = DateTimeRange(start: DateTime.now().subtract(const Duration(days: 6)), end: DateTime.now());

  @override
  Widget build(BuildContext context) {
    final presets = <(String, int)>[(tr(context, 'Today', 'اليوم'), 0), (tr(context, '7 days', '٧ أيام'), 6), (tr(context, '30 days', '٣٠ يوماً'), 29)];
    return Loader<Map<String, dynamic>>(
      key: ValueKey(_range),
      load: () async => (await widget.pos.api.get('/v1/pos/reports/sales?from=${_d(_range.start)}&to=${_d(_range.end)}') as Map).cast<String, dynamic>(),
      builder: (context, r, reload) {
        final t = (r['totals'] as Map).cast<String, dynamic>();
        List<Map<String, dynamic>> list(String k) => (r[k] as List).cast<Map<String, dynamic>>();
        final byDay = list('byDay');
        final maxDay = byDay.fold<int>(1, (m, d) => (d['total'] as int) > m ? d['total'] as int : m);
        return OfficePage(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              for (final p in presets)
                ChoiceChip(
                  label: Text(p.$1),
                  selected: _d(_range.end) == _d(DateTime.now()) && _range.end.difference(_range.start).inDays == p.$2,
                  onSelected: (_) => setState(() => _range = DateTimeRange(start: DateTime.now().subtract(Duration(days: p.$2)), end: DateTime.now())),
                ),
              ActionChip(
                avatar: const Icon(Icons.date_range, size: 18),
                label: Text('${_d(_range.start)} → ${_d(_range.end)}'),
                onPressed: () async {
                  final picked = await showDateRangePicker(context: context, firstDate: DateTime(2024), lastDate: DateTime.now(), initialDateRange: _range);
                  if (picked != null) setState(() => _range = picked);
                },
              ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Wrap(spacing: 12, runSpacing: 12, children: [
              _Kpi(tr(context, 'Net sales', 'صافي المبيعات'), egp(context, t['net'] as int), strong: true),
              _Kpi(tr(context, 'Orders', 'الطلبات'), '${t['orders']}'),
              _Kpi(tr(context, 'Average order', 'متوسط الطلب'), egp(context, (t['orders'] as int) == 0 ? 0 : (t['total'] as int) ~/ (t['orders'] as int))),
              _Kpi(tr(context, 'VAT', 'الضريبة'), egp(context, t['tax'] as int)),
              _Kpi(tr(context, 'Service', 'الخدمة'), egp(context, t['serviceCharge'] as int)),
              _Kpi(tr(context, 'Discounts', 'الخصومات'), egp(context, t['discounts'] as int)),
              _Kpi(tr(context, 'Refunds', 'المرتجعات'), egp(context, t['refunded'] as int)),
            ]),
          ),
          if (byDay.isNotEmpty) ...[
            SectionTitle(tr(context, 'By day', 'حسب اليوم')),
            SizedBox(
              height: 180,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(crossAxisAlignment: CrossAxisAlignment.end, mainAxisAlignment: MainAxisAlignment.center, children: [
                  for (final d in byDay)
                    SizedBox(
                      width: (MediaQuery.sizeOf(context).width / byDay.length).clamp(12, 56).toDouble(),
                      child: Tooltip(
                        message: '${d['date']}: ${egp(context, d['total'] as int)} · ${d['orders']}',
                        child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
                          Container(
                            margin: const EdgeInsets.symmetric(horizontal: 3),
                            height: 140 * (d['total'] as int) / maxDay,
                            decoration: const BoxDecoration(color: PosColors.brand, borderRadius: BorderRadius.vertical(top: Radius.circular(4))),
                          ),
                          const SizedBox(height: 4),
                          Text('${d['date']}'.substring(8), style: Theme.of(context).textTheme.labelSmall),
                        ]),
                      ),
                    ),
                ]),
              ),
            ),
          ],
          _Table(
            title: tr(context, 'Payment methods', 'طرق الدفع'),
            rows: [for (final m in list('byMethod')) ['${m['method']}' == 'CASH' ? tr(context, 'Cash', 'نقدي') : 'SWNTQ', '${m['count']}', egp(context, m['amount'] as int)]],
          ),
          _Table(
            title: tr(context, 'Channels', 'القنوات'),
            rows: [
              for (final m in list('byChannel'))
                [
                  '${m['channel'] == 'ONLINE' ? tr(context, 'SWNTQ app', 'تطبيق سونتك') : tr(context, 'Register', 'الكاشير')} · ${m['service'] == 'DINE_IN' ? tr(context, 'dine-in', 'صالة') : tr(context, 'takeaway', 'تيك أواي')}',
                  '${m['orders']}',
                  egp(context, m['total'] as int),
                ],
            ],
          ),
          _Table(
            title: tr(context, 'Best sellers', 'الأكثر مبيعاً'),
            rows: [for (final p in list('byProduct')) ['${p['name']}${p['category'] == null ? '' : ' · ${p['category']}'}', '× ${p['qty']}', egp(context, p['total'] as int)]],
          ),
          _Table(
            title: tr(context, 'Staff', 'الموظفون'),
            rows: [for (final s in list('byStaff')) ['${s['name']}', '${s['orders']}', egp(context, s['total'] as int)]],
          ),
        ]);
      },
    );
  }
}

class _Kpi extends StatelessWidget {
  const _Kpi(this.label, this.value, {this.strong = false});
  final String label;
  final String value;
  final bool strong;
  @override
  Widget build(BuildContext context) => SizedBox(
        width: 190,
        child: Card(
          color: strong ? PosColors.brand : null,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: TextStyle(color: strong ? Colors.white70 : null)),
              const SizedBox(height: 6),
              Text(value, style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700, color: strong ? Colors.white : null)),
            ]),
          ),
        ),
      );
}

class _Table extends StatelessWidget {
  const _Table({required this.title, required this.rows});
  final String title;
  final List<List<String>> rows;
  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SectionTitle(title),
        if (rows.isEmpty) Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Text(tr(context, 'No sales in this period.', 'لا مبيعات في هذه الفترة.'))),
        for (final r in rows)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(children: [
              Expanded(flex: 5, child: Text(r[0])),
              Expanded(flex: 2, child: Text(r[1], textAlign: TextAlign.end)),
              Expanded(flex: 3, child: Text(r[2], textAlign: TextAlign.end, style: const TextStyle(fontWeight: FontWeight.w600))),
            ]),
          ),
      ]);
}

/// Every cashier session with its X or Z report.
class SessionsHistory extends StatelessWidget {
  const SessionsHistory({super.key, required this.pos});
  final PosClient pos;
  @override
  Widget build(BuildContext context) => Loader<List<Map<String, dynamic>>>(
        load: () async => (await pos.api.get('/v1/pos/sessions') as List).cast<Map<String, dynamic>>(),
        builder: (context, sessions, reload) => sessions.isEmpty
            ? EmptyState(icon: Icons.point_of_sale_outlined, text: tr(context, 'No cashier sessions yet.', 'لا توجد ورديات بعد.'))
            : OfficePage(maxWidth: 820, children: [
                SectionTitle(tr(context, 'Cashier sessions', 'ورديات الكاشير')),
                for (final s in sessions)
                  ListTile(
                    leading: Icon(s['status'] == 'OPEN' ? Icons.lock_open : Icons.lock_outline, color: s['status'] == 'OPEN' ? PosColors.brand : null),
                    title: Text('#${s['number']} · ${s['staffName']} · ${s['businessDate']}'),
                    subtitle: Text(s['status'] == 'OPEN'
                        ? tr(context, 'Open since ${'${s['openedAt']}'.substring(11, 16)}', 'مفتوحة منذ ${'${s['openedAt']}'.substring(11, 16)}')
                        : [
                            tr(context, 'Counted ${egp(context, s['countedCash'] as int? ?? 0)}', 'المعدود ${egp(context, s['countedCash'] as int? ?? 0)}'),
                            if ((s['difference'] as int? ?? 0) != 0) tr(context, 'difference ${egp(context, s['difference'] as int)}', 'الفرق ${egp(context, s['difference'] as int)}'),
                          ].join(' · ')),
                    trailing: (s['difference'] as int? ?? 0) != 0 ? const Icon(Icons.warning_amber, color: PosColors.amber) : const Icon(Icons.chevron_right),
                    onTap: () async {
                      try {
                        final r = (await pos.api.get('/v1/pos/sessions/${s['id']}/report') as Map).cast<String, dynamic>();
                        if (!context.mounted) return;
                        await showDialog<void>(
                          context: context,
                          builder: (ctx) => Dialog(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 480), child: SingleChildScrollView(child: ReportCard(report: r)))),
                        );
                      } catch (e) {
                        if (context.mounted) showError(context, e);
                      }
                    },
                  ),
              ]),
      );
}

/// The tamper-evident log of sensitive actions: voids, discounts, refunds, cash moves, price and staff changes.
class AuditLog extends StatefulWidget {
  const AuditLog({super.key, required this.pos});
  final PosClient pos;
  @override
  State<AuditLog> createState() => _AuditLogState();
}

class _AuditLogState extends State<AuditLog> {
  Map<String, dynamic>? _check;

  @override
  Widget build(BuildContext context) => Loader<List<Map<String, dynamic>>>(
        load: () async => (await widget.pos.api.get('/v1/pos/audit?limit=200') as List).cast<Map<String, dynamic>>(),
        builder: (context, rows, reload) => OfficePage(children: [
          SectionTitle(tr(context, 'Audit log', 'سجل العمليات'),
              trailing: OutlinedButton.icon(
                icon: const Icon(Icons.verified_outlined),
                label: Text(tr(context, 'Check integrity', 'فحص السلامة')),
                onPressed: () async {
                  try {
                    final c = (await widget.pos.api.get('/v1/pos/audit/verify') as Map).cast<String, dynamic>();
                    setState(() => _check = c);
                  } catch (e) {
                    if (context.mounted) showError(context, e);
                  }
                },
              )),
          if (_check != null)
            Card(
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              color: _check!['intact'] == true ? PosColors.free : const Color(0xFFFDE2E1),
              child: ListTile(
                leading: Icon(_check!['intact'] == true ? Icons.verified : Icons.gpp_bad, color: _check!['intact'] == true ? PosColors.brand : PosColors.danger),
                title: Text(_check!['intact'] == true
                    ? tr(context, 'All ${_check!['rows']} records are intact.', 'كل السجلات (${_check!['rows']}) سليمة.')
                    : tr(context, 'Record ${_check!['brokenAt']} was changed.', 'السجل ${_check!['brokenAt']} تم تغييره.')),
                subtitle: Text(tr(context, 'Each record is chained to the one before it, so a change or deletion shows up here.',
                    'كل سجل مربوط بالسابق له، لذلك يظهر هنا أي تعديل أو حذف.')),
              ),
            ),
          for (final r in rows)
            ListTile(
              dense: true,
              leading: Icon(_icon(r['action'] as String)),
              title: Text('${_action(context, r['action'] as String)} · ${r['staffName'] ?? ''}'),
              subtitle: Text([
                _time(r['at'] as String),
                ..._details(context, (r['data'] as Map?)?.cast<String, dynamic>() ?? {}),
              ].join(' · ')),
              trailing: Text('#${r['id']}', style: Theme.of(context).textTheme.labelSmall),
            ),
        ]),
      );

  static const _money = {'amount', 'total', 'tendered', 'openingCash', 'countedCash', 'expected', 'counted', 'difference', 'price', 'oldPrice', 'newPrice', 'change', 'discount'};

  Iterable<String> _details(BuildContext context, Map<String, dynamic> d) => d.entries
      .where((e) => e.value != null && e.value is! Map && e.value is! List)
      .take(4)
      .map((e) => '${e.key}: ${_money.contains(e.key) && e.value is int ? egp(context, e.value as int) : e.value}');

  String _time(String iso) {
    final t = DateTime.parse(iso).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  IconData _icon(String a) => a.contains('VOID') || a.contains('CANCEL')
      ? Icons.remove_circle_outline
      : a.contains('REFUND')
          ? Icons.undo
          : a.contains('DISCOUNT')
              ? Icons.percent
              : a.contains('CASH') || a.contains('SESSION')
                  ? Icons.payments_outlined
                  : a.contains('STAFF')
                      ? Icons.badge_outlined
                      : Icons.edit_note;

  String _action(BuildContext c, String a) => a.replaceAll('_', ' ').toLowerCase().replaceFirstMapped(RegExp(r'^.'), (m) => m[0]!.toUpperCase());
}
