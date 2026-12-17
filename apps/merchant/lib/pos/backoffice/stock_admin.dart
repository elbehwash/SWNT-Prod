import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import 'backoffice.dart';

/// Stock on hand for every tracked product (per variant, per batch), with low-stock and expiry alerts,
/// receiving, counts, write-offs and the history of every movement.
class StockAdmin extends StatefulWidget {
  const StockAdmin({super.key, required this.pos});
  final PosClient pos;
  @override
  State<StockAdmin> createState() => _StockAdminState();
}

class _StockAdminState extends State<StockAdmin> {
  String _filter = 'ALL'; // ALL, LOW, EXPIRING, EXPIRED, MOVES
  String _query = '';

  Future<List<Map<String, dynamic>>> _items() async => (await widget.pos.api.get('/v1/pos/stock') as List).cast<Map<String, dynamic>>();

  Future<void> _changed(VoidCallback reload) async {
    reload();
    try {
      await widget.pos.refreshMenu();
    } catch (_) {}
  }

  bool _match(Map<String, dynamic> i) {
    final batches = (i['batches'] as List).cast<Map<String, dynamic>>();
    final ok = switch (_filter) {
      'LOW' => i['low'] == true,
      'EXPIRING' => batches.any((b) => b['expiringSoon'] == true),
      'EXPIRED' => batches.any((b) => b['expired'] == true),
      _ => true,
    };
    if (!ok) return false;
    if (_query.isEmpty) return true;
    final q = _query.toLowerCase();
    return '${i['name']} ${i['variantName'] ?? ''} ${i['barcode'] ?? ''}'.toLowerCase().contains(q);
  }

  @override
  Widget build(BuildContext context) {
    final chips = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Wrap(spacing: 8, runSpacing: 8, children: [
        for (final f in [
          ('ALL', tr(context, 'All', 'الكل'), Icons.inventory_2_outlined),
          ('LOW', tr(context, 'Low stock', 'مخزون منخفض'), Icons.trending_down),
          ('EXPIRING', tr(context, 'Expiring soon', 'قارب على الانتهاء'), Icons.schedule),
          ('EXPIRED', tr(context, 'Expired', 'منتهي الصلاحية'), Icons.block),
          ('MOVES', tr(context, 'History', 'السجل'), Icons.history),
        ])
          ChoiceChip(avatar: Icon(f.$3, size: 18), label: Text(f.$2), selected: _filter == f.$1, onSelected: (_) => setState(() => _filter = f.$1)),
      ]),
    );
    if (_filter == 'MOVES') {
      return Loader<List<Map<String, dynamic>>>(
        key: const ValueKey('moves'),
        load: () async => (await widget.pos.api.get('/v1/pos/stock/moves?limit=200') as List).cast<Map<String, dynamic>>(),
        builder: (context, moves, reload) => OfficePage(maxWidth: 900, children: [
          SectionTitle(tr(context, 'Stock', 'المخزون')),
          chips,
          const SizedBox(height: 8),
          if (moves.isEmpty) EmptyState(icon: Icons.history, text: tr(context, 'No stock movements yet.', 'لا توجد حركات مخزون بعد.')),
          for (final m in moves)
            ListTile(
              dense: true,
              leading: Icon((m['qty'] as int) >= 0 ? Icons.add_circle_outline : Icons.remove_circle_outline,
                  color: (m['qty'] as int) >= 0 ? PosColors.brand : PosColors.danger),
              title: Text('${m['productName']}${m['batchNo'] != null ? ' · ${m['batchNo']}' : ''}'),
              subtitle: Text([
                _reasonName(context, m['reason'] as String),
                if (m['staffName'] != null) '${m['staffName']}',
                _when(context, m['at'] as String),
                if (m['note'] != null) '${m['note']}',
              ].join(' · ')),
              trailing: Text('${(m['qty'] as int) > 0 ? '+' : '-'}${stockText((m['qty'] as int).abs(), m['unit'] as String? ?? 'EACH')}', style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
        ]),
      );
    }
    return Loader<List<Map<String, dynamic>>>(
      key: const ValueKey('items'),
      load: _items,
      builder: (context, all, reload) {
        final items = all.where(_match).toList();
        return OfficePage(maxWidth: 900, children: [
          SectionTitle(tr(context, 'Stock', 'المخزون')),
          chips,
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: TextField(
              decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: tr(context, 'Search by name or barcode', 'ابحث بالاسم أو الباركود')),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          if (all.isEmpty)
            EmptyState(
              icon: Icons.inventory_2_outlined,
              text: tr(context, 'No product counts stock yet. Turn on "Count stock" on a product in Products.',
                  'لا يوجد صنف يتابع المخزون بعد. فعّل "متابعة المخزون" من الأصناف.'),
            )
          else if (items.isEmpty)
            Padding(padding: const EdgeInsets.all(24), child: Text(tr(context, 'Nothing here.', 'لا يوجد شيء هنا.'), textAlign: TextAlign.center)),
          for (final i in items) _ItemTile(item: i, onReceive: () => _receive(context, i, reload), onAdjust: (b) => _adjust(context, i, b, reload)),
        ]);
      },
    );
  }

  Future<void> _receive(BuildContext context, Map<String, dynamic> i, VoidCallback reload) async {
    final kg = i['unit'] == 'KG';
    final batched = (i['batches'] as List).isNotEmpty || await _tracksBatches(i['productId'] as String);
    if (!context.mounted) return;
    final qty = TextEditingController(), batch = TextEditingController(), cost = TextEditingController(), note = TextEditingController();
    DateTime? expires;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr(ctx, 'Receive stock', 'استلام مخزون')),
          content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(_itemName(i), style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              TextField(
                controller: qty,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: tr(ctx, 'Quantity received', 'الكمية المستلمة'), suffixText: kg ? 'kg' : null),
              ),
              if (batched) ...[
                const SizedBox(height: 12),
                TextField(controller: batch, decoration: InputDecoration(labelText: tr(ctx, 'Batch number', 'رقم التشغيلة'))),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  icon: const Icon(Icons.event),
                  label: Text(expires == null ? tr(ctx, 'Expiry date', 'تاريخ الانتهاء') : _date(expires!)),
                  onPressed: () async {
                    final now = DateTime.now();
                    final d = await showDatePicker(
                      context: ctx,
                      initialDate: now.add(const Duration(days: 365)),
                      firstDate: now.add(const Duration(days: 1)),
                      lastDate: now.add(const Duration(days: 3650)),
                    );
                    if (d != null) set(() => expires = d);
                  },
                ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: cost,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: tr(ctx, 'Total cost (optional)', 'التكلفة الإجمالية (اختياري)'), prefixText: 'EGP '),
              ),
              const SizedBox(height: 12),
              TextField(controller: note, decoration: InputDecoration(labelText: tr(ctx, 'Supplier or note (optional)', 'المورد أو ملاحظة (اختياري)'))),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Receive', 'استلام'))),
          ],
        ),
      ),
    );
    if (ok != true || !context.mounted) return;
    final q = _units(qty.text, kg);
    if (q == null || q <= 0) {
      toast(context, tr(context, 'Enter the quantity received', 'أدخل الكمية المستلمة'));
      return;
    }
    final body = {
      'productId': i['productId'],
      'key': i['key'],
      'qty': q,
      if (batched) 'batchNo': batch.text.trim(),
      if (batched && expires != null) 'expiresOn': _iso(expires!),
      'cost': ?parseEgp(cost.text),
      if (note.text.trim().isNotEmpty) 'note': note.text.trim(),
    };
    await withApproval(context, widget.pos, (_) async {
      await widget.pos.api.post('/v1/pos/stock/receive', body);
      if (context.mounted) toast(context, tr(context, 'Stock received', 'تم استلام المخزون'));
      await _changed(reload);
      return true;
    });
  }

  Future<bool> _tracksBatches(String productId) async {
    final p = widget.pos.menu?.products.where((p) => p.id == productId).firstOrNull;
    return p?.trackBatches ?? false;
  }

  /// [batch] is set when counting or writing off one batch.
  Future<void> _adjust(BuildContext context, Map<String, dynamic> i, Map<String, dynamic>? batch, VoidCallback reload) async {
    final kg = i['unit'] == 'KG';
    String reason = batch?['expired'] == true ? 'EXPIRED' : 'COUNT';
    final qty = TextEditingController(), note = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr(ctx, 'Count or write off', 'جرد أو إعدام')),
          content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(batch == null ? _itemName(i) : '${_itemName(i)} · ${batch['batchNo']}', style: Theme.of(ctx).textTheme.titleMedium),
              Text(tr(ctx, 'On record: ${stockText(batch?['qty'] as int? ?? i['qty'] as int, i['unit'] as String)}',
                  'المسجل: ${stockText(batch?['qty'] as int? ?? i['qty'] as int, i['unit'] as String)}')),
              const SizedBox(height: 12),
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(value: 'COUNT', label: Text(tr(ctx, 'Count', 'جرد'))),
                  ButtonSegment(value: 'DAMAGE', label: Text(tr(ctx, 'Damaged', 'تالف'))),
                  ButtonSegment(value: 'EXPIRED', label: Text(tr(ctx, 'Expired', 'منتهي'))),
                ],
                selected: {reason},
                onSelectionChanged: (v) => set(() => reason = v.first),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: qty,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: reason == 'COUNT' ? tr(ctx, 'Counted on the shelf', 'العدد الفعلي على الرف') : tr(ctx, 'Quantity to write off', 'الكمية المعدومة'),
                  suffixText: kg ? 'kg' : null,
                ),
              ),
              const SizedBox(height: 12),
              TextField(controller: note, decoration: InputDecoration(labelText: tr(ctx, 'Note (optional)', 'ملاحظة (اختياري)'))),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Save', 'حفظ'))),
          ],
        ),
      ),
    );
    if (ok != true || !context.mounted) return;
    final q = _units(qty.text, kg);
    if (q == null) {
      toast(context, tr(context, 'Enter a quantity', 'أدخل الكمية'));
      return;
    }
    await withApproval(context, widget.pos, (_) async {
      await widget.pos.api.post('/v1/pos/stock/adjust', {
        'productId': i['productId'],
        'key': i['key'],
        if (batch != null) 'batchId': batch['id'],
        'qty': q,
        'reason': reason,
        if (note.text.trim().isNotEmpty) 'note': note.text.trim(),
      });
      if (context.mounted) toast(context, tr(context, 'Stock updated', 'تم تحديث المخزون'));
      await _changed(reload);
      return true;
    });
  }
}

class _ItemTile extends StatelessWidget {
  const _ItemTile({required this.item, required this.onReceive, required this.onAdjust});
  final Map<String, dynamic> item;
  final VoidCallback onReceive;
  final void Function(Map<String, dynamic>? batch) onAdjust;

  @override
  Widget build(BuildContext context) {
    final i = item;
    final unit = i['unit'] as String;
    final batches = (i['batches'] as List).cast<Map<String, dynamic>>();
    final low = i['low'] == true;
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_itemName(i), style: const TextStyle(fontWeight: FontWeight.w600)),
                Text(
                  [
                    if (i['category'] != null) '${i['category']}',
                    if (i['barcode'] != null) '${i['barcode']}',
                    if (i['reorderLevel'] != null) tr(context, 'warn below ${stockText(i['reorderLevel'] as int, unit)}', 'تنبيه أقل من ${stockText(i['reorderLevel'] as int, unit)}'),
                  ].join(' · '),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ]),
            ),
            Text(stockText(i['qty'] as int, unit),
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: low ? PosColors.danger : null)),
            if (low) Padding(padding: const EdgeInsetsDirectional.only(start: 6), child: Icon(Icons.warning_amber, color: PosColors.danger, size: 20)),
            PopupMenuButton<String>(
              onSelected: (k) => k == 'receive' ? onReceive() : onAdjust(null),
              itemBuilder: (c) => [
                PopupMenuItem(value: 'receive', child: Text(tr(c, 'Receive stock', 'استلام مخزون'))),
                if (batches.isEmpty) PopupMenuItem(value: 'adjust', child: Text(tr(c, 'Count or write off', 'جرد أو إعدام'))),
              ],
            ),
          ]),
          for (final b in batches)
            InkWell(
              onTap: () => onAdjust(b),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(children: [
                  Icon(b['expired'] == true ? Icons.block : (b['expiringSoon'] == true ? Icons.schedule : Icons.check_circle_outline),
                      size: 18, color: b['expired'] == true ? PosColors.danger : (b['expiringSoon'] == true ? Colors.orange.shade800 : PosColors.brand)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('${b['batchNo']} · ${tr(context, 'expires', 'تنتهي')} ${b['expiresOn']}'
                        '${b['expired'] == true ? ' · ${tr(context, 'expired, not sold', 'منتهية، لا تباع')}' : ''}'),
                  ),
                  Text(stockText(b['qty'] as int, unit)),
                  const SizedBox(width: 40),
                ]),
              ),
            ),
        ]),
      ),
    );
  }
}

String _itemName(Map<String, dynamic> i) => i['variantName'] == null ? '${i['name']}' : '${i['name']} · ${i['variantName']}';

int? _units(String text, bool kg) {
  final v = double.tryParse(text.trim().replaceAll(',', '.'));
  if (v == null || v < 0) return null;
  return kg ? (v * 1000).round() : v.round();
}

String _iso(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
String _date(DateTime d) => _iso(d);

String _when(BuildContext c, String at) {
  final t = DateTime.tryParse(at)?.toLocal();
  if (t == null) return at;
  return '${_iso(t)} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

String _reasonName(BuildContext c, String r) => switch (r) {
      'RECEIVE' => tr(c, 'Received', 'استلام'),
      'SALE' => tr(c, 'Sold', 'بيع'),
      'REFUND' => tr(c, 'Returned', 'مرتجع'),
      'COUNT' => tr(c, 'Count', 'جرد'),
      'DAMAGE' => tr(c, 'Damaged', 'تالف'),
      'EXPIRED' => tr(c, 'Expired', 'منتهي'),
      _ => r,
    };
