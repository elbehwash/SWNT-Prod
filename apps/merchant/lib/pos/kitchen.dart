import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';

/// Kitchen display: tickets arrive when a waiter sends an order (or an app order is accepted), one per station.
/// Tap to move a ticket along: new, preparing, ready, served. Voided items show in red so the cook stops them.
class KitchenScreen extends StatefulWidget {
  const KitchenScreen({super.key, required this.pos, required this.events});
  final PosClient pos;
  final EventStream events;
  @override
  State<KitchenScreen> createState() => _KitchenScreenState();
}

class _KitchenScreenState extends State<KitchenScreen> {
  List<Map<String, dynamic>>? _tickets;
  String? _station;
  StreamSubscription<ServerEvent>? _sub;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    _sub = widget.events.events.where((e) => e.name == 'kitchen').listen((_) => _load());
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _load());
  }

  @override
  void dispose() {
    _sub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final t = (await widget.pos.api.get('/v1/pos/kitchen${_station == null ? '' : '?station=$_station'}') as List).cast<Map<String, dynamic>>();
      if (mounted) setState(() => _tickets = t);
    } catch (_) {
      if (mounted) setState(() => _tickets ??= []);
    }
  }

  Future<void> _move(Map<String, dynamic> t, String status) async {
    try {
      await widget.pos.api.post('/v1/pos/kitchen/${t['id']}', {'status': status});
      _load();
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tickets = _tickets;
    if (tickets == null) return const Center(child: CircularProgressIndicator());
    final columns = [
      ('NEW', tr(context, 'New', 'جديد'), const Color(0xFFFFE0B2)),
      ('PREPARING', tr(context, 'Preparing', 'يُحضَّر'), const Color(0xFFFFF59D)),
      ('READY', tr(context, 'Ready to serve', 'جاهز للتقديم'), PosColors.ready),
    ];
    return Container(
      color: const Color(0xFF1E2622),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.all(10),
          child: Row(children: [
            for (final s in [null, 'KITCHEN', 'BAR'])
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: ChoiceChip(
                  label: Text(s == null ? tr(context, 'All stations', 'كل الأقسام') : s == 'KITCHEN' ? tr(context, 'Kitchen', 'المطبخ') : tr(context, 'Bar', 'البار')),
                  selected: _station == s,
                  onSelected: (_) { setState(() => _station = s); _load(); },
                ),
              ),
            const Spacer(),
            Text(tr(context, '${tickets.where((t) => t['status'] != 'DONE').length} open', '${tickets.where((t) => t['status'] != 'DONE').length} مفتوحة'),
                style: const TextStyle(color: Colors.white70)),
          ]),
        ),
        Expanded(
          child: LayoutBuilder(builder: (context, c) {
            final narrow = c.maxWidth < 700;
            final cols = [
              for (final (status, label, color) in columns)
                _Column(
                  label: label, color: color,
                  tickets: tickets.where((t) => t['status'] == status).toList(),
                  onTap: (t) => _move(t, switch (status) { 'NEW' => 'PREPARING', 'PREPARING' => 'READY', _ => 'DONE' }),
                  action: switch (status) { 'NEW' => tr(context, 'Start', 'ابدأ'), 'PREPARING' => tr(context, 'Ready', 'جاهز'), _ => tr(context, 'Served', 'اتقدم') },
                ),
            ];
            if (narrow) return PageView(children: cols);
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [for (final w in cols) Expanded(child: w)]);
          }),
        ),
      ]),
    );
  }
}

class _Column extends StatelessWidget {
  const _Column({required this.label, required this.color, required this.tickets, required this.onTap, required this.action});
  final String label;
  final Color color;
  final List<Map<String, dynamic>> tickets;
  final void Function(Map<String, dynamic>) onTap;
  final String action;
  @override
  Widget build(BuildContext context) => Column(children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text('$label (${tickets.length})', style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
        ),
        Expanded(
          child: ListView(padding: const EdgeInsets.symmetric(horizontal: 8), children: [
            for (final t in tickets) _Ticket(ticket: t, color: color, action: action, onTap: () => onTap(t)),
          ]),
        ),
      ]);
}

class _Ticket extends StatelessWidget {
  const _Ticket({required this.ticket, required this.color, required this.action, required this.onTap});
  final Map<String, dynamic> ticket;
  final Color color;
  final String action;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final t = ticket;
    final age = DateTime.now().difference(DateTime.parse(t['createdAt'] as String)).inMinutes;
    final late = age >= 15;
    final where = t['tableName'] != null ? tr(context, 'Table ${t['tableName']}', 'طاولة ${t['tableName']}')
        : t['channel'] == 'ONLINE' ? tr(context, 'App · ${t['customerName'] ?? ''}', 'التطبيق · ${t['customerName'] ?? ''}') : tr(context, 'Takeaway', 'تيك أواي');
    return Card(
      color: color,
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Text('#${t['orderNumber']}', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: Colors.black87)),
              const SizedBox(width: 8),
              Expanded(child: Text(where, style: const TextStyle(fontWeight: FontWeight.w600, color: Colors.black87), overflow: TextOverflow.ellipsis)),
              if ((t['seq'] as int? ?? 1) > 1) Chip(label: Text(tr(context, 'round ${t['seq']}', 'دفعة ${t['seq']}')), visualDensity: VisualDensity.compact),
              Text(' $age′', style: TextStyle(fontWeight: FontWeight.w700, color: late ? PosColors.danger : Colors.black54)),
            ]),
            const Divider(color: Colors.black26),
            for (final l in (t['lines'] as List).cast<Map>())
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text((l['qty'] as int) < 0 ? '✕ ${tr(context, 'CANCEL', 'إلغاء')} ${-(l['qty'] as int)} × ${l['name']}' : '${l['qty']} × ${l['name']}',
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: (l['qty'] as int) < 0 ? PosColors.danger : Colors.black87,
                          decoration: (l['qty'] as int) < 0 ? TextDecoration.lineThrough : null)),
                  for (final o in (l['options'] as List? ?? []).cast<Map>())
                    if (o['variant'] != true) Text('   + ${o['name']}', style: const TextStyle(color: Colors.black87)),
                  if (l['note'] != null) Text('   “${l['note']}”', style: const TextStyle(fontStyle: FontStyle.italic, color: Colors.black87)),
                ]),
              ),
            if (t['note'] != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text('📝 ${t['note']}', style: const TextStyle(color: Colors.black87))),
            const SizedBox(height: 8),
            Align(alignment: AlignmentDirectional.centerEnd, child: FilledButton.tonal(
              style: FilledButton.styleFrom(minimumSize: const Size(100, 40), backgroundColor: Colors.black87, foregroundColor: Colors.white),
              onPressed: onTap, child: Text(action))),
          ]),
        ),
      ),
    );
  }
}
