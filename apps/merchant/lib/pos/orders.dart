import 'dart:async';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';
import 'order.dart';
import 'receipt.dart';

/// Orders: new online orders from the SWNTQ app to accept (with the countdown), open tickets, and today's paid
/// orders with their receipts and refunds.
class OrdersScreen extends StatefulWidget {
  const OrdersScreen({super.key, required this.pos, required this.events, this.onChanged});
  final PosClient pos;
  final EventStream events;
  final VoidCallback? onChanged;
  @override
  State<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends State<OrdersScreen> {
  List<Map<String, dynamic>>? _orders;
  String _tab = 'active';
  StreamSubscription<ServerEvent>? _sub;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _load();
    _sub = widget.events.events.listen((e) {
      if (const {'order_submitted', 'order_cancelled', 'tables', 'kitchen', 'payment'}.contains(e.name)) _load();
    });
    _tick = Timer.periodic(const Duration(seconds: 1), (t) {
      if (mounted) setState(() {});
      if (t.tick % 15 == 0) _load();
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final l = (await widget.pos.api.get('/v1/pos/orders?limit=150') as List).cast<Map<String, dynamic>>();
      if (mounted) setState(() => _orders = l);
      widget.onChanged?.call();
    } catch (e) {
      if (mounted && _orders == null) setState(() => _orders = []);
    }
  }

  List<Map<String, dynamic>> get _online => (_orders ?? []).where((o) => o['status'] == 'SUBMITTED').toList();

  @override
  Widget build(BuildContext context) {
    final all = _orders;
    if (all == null) return const Center(child: CircularProgressIndicator());
    final list = switch (_tab) {
      'online' => _online,
      'active' => all.where((o) => const {'DRAFT', 'OPEN', 'SUBMITTED'}.contains(o['status']) ||
          (o['status'] == 'PAID' && o['kitchenStatus'] != null && o['kitchenStatus'] != 'DONE')).toList(),
      'paid' => all.where((o) => o['status'] == 'PAID').toList(),
      _ => all,
    };
    return Column(children: [
      Padding(
        padding: const EdgeInsets.all(12),
        child: SegmentedButton<String>(
          segments: [
            ButtonSegment(value: 'online', label: Text(tr(context, 'App orders (${_online.length})', 'طلبات التطبيق (${_online.length})')), icon: const Icon(Icons.phone_iphone)),
            ButtonSegment(value: 'active', label: Text(tr(context, 'Open', 'مفتوحة'))),
            ButtonSegment(value: 'paid', label: Text(tr(context, 'Paid', 'مدفوعة'))),
            ButtonSegment(value: 'all', label: Text(tr(context, 'All', 'الكل'))),
          ],
          selected: {_tab},
          onSelectionChanged: (v) => setState(() => _tab = v.first),
        ),
      ),
      Expanded(
        child: RefreshIndicator(
          onRefresh: _load,
          child: list.isEmpty
              ? ListView(children: [EmptyState(icon: Icons.inbox_outlined, text: tr(context, 'No orders here yet', 'لا توجد طلبات هنا بعد'))])
              : ListView.separated(
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (c, i) => _OrderTile(order: list[i], pos: widget.pos, events: widget.events, onChanged: _load),
                ),
        ),
      ),
    ]);
  }
}

class _OrderTile extends StatelessWidget {
  const _OrderTile({required this.order, required this.pos, required this.events, required this.onChanged});
  final Map<String, dynamic> order;
  final PosClient pos;
  final EventStream events;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final o = order;
    final online = o['channel'] == 'ONLINE';
    final where = o['tableName'] != null ? tr(context, 'Table ${o['tableName']}', 'طاولة ${o['tableName']}') : serviceName(context, pos, 'TAKEAWAY');
    final at = DateTime.parse(o['createdAt'] as String).toLocal();
    final acceptBy = o['acceptBy'] == null ? null : DateTime.parse(o['acceptBy'] as String);
    final left = acceptBy?.difference(DateTime.now()).inSeconds;
    return ListTile(
      leading: CircleAvatar(
        backgroundColor: o['status'] == 'SUBMITTED' ? PosColors.amber : o['status'] == 'PAID' ? PosColors.free : PosColors.busy,
        child: online ? const Icon(Icons.phone_iphone, color: Colors.black87) : Text('${o['number']}', style: const TextStyle(color: Colors.black87, fontWeight: FontWeight.w700)),
      ),
      title: Text('#${o['number']} · $where${o['customerName'] != null ? ' · ${o['customerName']}' : ''}'),
      subtitle: Text([
        DateFormat.Hm().format(at),
        statusName(context, o['status'] as String),
        if (o['kitchenStatus'] != null) '${tr(context, 'kitchen', 'المطبخ')}: ${statusName(context, o['kitchenStatus'] as String)}',
        if (o['receiptNo'] != null) '${tr(context, 'receipt', 'إيصال')} #${o['receiptNo']}',
        if ((o['refunded'] as int? ?? 0) > 0) '${tr(context, 'refunded', 'مسترد')} ${egp(context, o['refunded'] as int)}',
      ].join(' · ')),
      trailing: o['status'] == 'SUBMITTED'
          ? Row(mainAxisSize: MainAxisSize.min, children: [
              if (left != null) Text('${(left ~/ 60).clamp(0, 99)}:${(left % 60).clamp(0, 59).toString().padLeft(2, '0')}  ', style: const TextStyle(color: PosColors.danger, fontWeight: FontWeight.w700)),
              IconButton.outlined(
                tooltip: tr(context, 'Reject', 'رفض'),
                icon: const Icon(Icons.close, color: PosColors.danger),
                onPressed: () async {
                  final reason = await _ask(context, tr(context, 'Why are you rejecting it? The customer gets the money back.', 'سبب الرفض؟ المبلغ يرجع للعميل.'));
                  if (reason == null) return;
                  try {
                    await pos.api.post('/v1/pos/orders/${o['id']}/reject', {'reason': reason});
                    onChanged();
                  } catch (e) {
                    if (context.mounted) showError(context, e);
                  }
                },
              ),
              const SizedBox(width: 6),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(100, 44), backgroundColor: PosColors.brand),
                onPressed: () async {
                  try {
                    await pos.api.post('/v1/pos/orders/${o['id']}/accept', {});
                    onChanged();
                  } catch (e) {
                    if (context.mounted) showError(context, e);
                  }
                },
                child: Text(tr(context, 'Accept', 'اقبل')),
              ),
            ])
          : Text(egp(context, o['total'] as int), style: const TextStyle(fontWeight: FontWeight.w700)),
      onTap: () async {
        if (o['status'] == 'DRAFT' || o['status'] == 'OPEN') {
          await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => OrderScreen(pos: pos, draft: OrderDraft.fromJson(o), events: events)));
          onChanged();
        } else {
          await showModalBottomSheet<void>(context: context, isScrollControlled: true, showDragHandle: true,
              builder: (_) => _OrderDetail(order: o, pos: pos, onChanged: onChanged));
        }
      },
    );
  }
}

class _OrderDetail extends StatelessWidget {
  const _OrderDetail({required this.order, required this.pos, required this.onChanged});
  final Map<String, dynamic> order;
  final PosClient pos;
  final VoidCallback onChanged;
  @override
  Widget build(BuildContext context) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(children: [
            Receipt(order: order, merchantName: pos.merchant?['name'] as String? ?? '', settings: pos.settings),
            const SizedBox(height: 16),
            if (order['status'] == 'PAID' && (order['paid'] as int) > (order['refunded'] as int? ?? 0))
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(minimumSize: const Size(220, 48)),
                icon: const Icon(Icons.undo),
                label: Text(tr(context, 'Refund', 'استرداد')),
                onPressed: () async {
                  final done = await showDialog<bool>(context: context, builder: (_) => RefundDialog(order: order, pos: pos));
                  if (done == true && context.mounted) {
                    Navigator.pop(context);
                    onChanged();
                  }
                },
              ),
          ]),
        ),
      );
}

/// PAY-08: refund chosen items or an amount, in cash from the drawer or back to the customer's SWNTQ wallet.
class RefundDialog extends StatefulWidget {
  const RefundDialog({super.key, required this.order, required this.pos});
  final Map<String, dynamic> order;
  final PosClient pos;
  @override
  State<RefundDialog> createState() => _RefundDialogState();
}

class _RefundDialogState extends State<RefundDialog> {
  final Map<String, int> _qty = {};
  final _amount = TextEditingController();
  final _reason = TextEditingController();
  late String _method = (widget.order['payments'] as List).cast<Map>().any((p) => p['method'] == 'SWNTQ') ? 'SWNTQ' : 'CASH';
  final _id = newId();

  @override
  Widget build(BuildContext context) {
    final lines = (widget.order['lines'] as List).cast<Map<String, dynamic>>().where((l) => l['voided'] != true && (l['qty'] as int) > (l['refundedQty'] as int? ?? 0));
    return AlertDialog(
      title: Text(tr(context, 'Refund order #${widget.order['number']}', 'استرداد الطلب #${widget.order['number']}')),
      content: SizedBox(
        width: 440,
        child: ListView(shrinkWrap: true, children: [
          Text(tr(context, 'Choose items, or type an amount below.', 'اختر الأصناف، أو اكتب المبلغ بالأسفل.')),
          for (final l in lines)
            ListTile(
              dense: true,
              title: Text(l['name'] as String),
              subtitle: Text(l['unit'] == 'KG' ? qtyLabel((l['qty'] as int) - (l['refundedQty'] as int? ?? 0), 'KG') : egp(context, l['unitPrice'] as int)),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                if (l['unit'] == 'KG')
                  // Weighed items go back whole.
                  Checkbox(
                    value: (_qty[l['id']] ?? 0) > 0,
                    onChanged: (v) => setState(() => _qty[l['id'] as String] = v == true ? (l['qty'] as int) - (l['refundedQty'] as int? ?? 0) : 0),
                  )
                else ...[
                  IconButton(onPressed: (_qty[l['id']] ?? 0) > 0 ? () => setState(() => _qty[l['id'] as String] = _qty[l['id']]! - 1) : null, icon: const Icon(Icons.remove_circle_outline)),
                  Text('${_qty[l['id']] ?? 0}/${(l['qty'] as int) - (l['refundedQty'] as int? ?? 0)}'),
                  IconButton(onPressed: (_qty[l['id']] ?? 0) < (l['qty'] as int) - (l['refundedQty'] as int? ?? 0) ? () => setState(() => _qty[l['id'] as String] = (_qty[l['id']] ?? 0) + 1) : null,
                      icon: const Icon(Icons.add_circle_outline)),
                ],
              ]),
            ),
          if (_qty.values.every((v) => v == 0)) AmountField(controller: _amount, label: tr(context, 'Amount', 'المبلغ')),
          const SizedBox(height: 12),
          SegmentedButton<String>(
            segments: [
              ButtonSegment(value: 'SWNTQ', label: Text(tr(context, 'Back via SWNTQ', 'استرداد عبر سونتك'))),
              ButtonSegment(value: 'CASH', label: Text(tr(context, 'Cash from drawer', 'كاش من الدرج'))),
              ButtonSegment(value: 'CREDIT', label: Text(tr(context, 'Store credit (exchange)', 'رصيد للاستبدال'))),
            ],
            selected: {_method},
            onSelectionChanged: (v) => setState(() => _method = v.first),
          ),
          const SizedBox(height: 12),
          TextField(controller: _reason, decoration: InputDecoration(labelText: tr(context, 'Reason (required)', 'السبب (مطلوب)'))),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr(context, 'Cancel', 'إلغاء'))),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
          onPressed: () async {
            if (_qty.values.every((v) => v == 0) && (parseEgp(_amount.text) ?? 0) <= 0) {
              toast(context, tr(context, 'Choose the items to refund, or type an amount', 'اختر الأصناف المرتجعة، أو اكتب المبلغ'));
              return;
            }
            if (_reason.text.trim().isEmpty) {
              toast(context, tr(context, 'Write the reason for the refund', 'اكتب سبب الاسترجاع'));
              return;
            }
            final body = {
              'id': _id, 'method': _method, 'reason': _reason.text.trim(),
              'lines': [for (final e in _qty.entries) if (e.value > 0) {'lineId': e.key, 'qty': e.value}],
              if (_qty.values.every((v) => v == 0)) 'amount': parseEgp(_amount.text) ?? 0,
            };
            final r = await withApproval(context, widget.pos, (a) => widget.pos.api.post('/v1/pos/orders/${widget.order['id']}/refunds', {...body, 'approval': ?a}));
            if (r != null && context.mounted) {
              final code = ((r as Map)['refunds'] as List?)?.cast<Map>().where((x) => x['id'] == _id).firstOrNull?['creditCode'];
              if (code != null) {
                await showDialog<void>(context: context, builder: (ctx) => AlertDialog(
                  icon: const Icon(Icons.card_giftcard, size: 40),
                  title: Text(tr(ctx, 'Store credit', 'رصيد المحل')),
                  content: Column(mainAxisSize: MainAxisSize.min, children: [
                    SelectableText('$code', style: Theme.of(ctx).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800, letterSpacing: 2)),
                    const SizedBox(height: 8),
                    Text(tr(ctx, 'Give this code to the customer. Choose "Store credit" when they pay for the exchange.',
                        'اعطِ الكود للعميل، واختر "رصيد المحل" عند دفع الاستبدال.'), textAlign: TextAlign.center),
                  ]),
                  actions: [FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(120, 44)), onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'OK', 'تمام')))],
                ));
              } else {
                toast(context, tr(context, 'Refunded', 'تم الاسترداد'));
              }
              if (context.mounted) Navigator.pop(context, true);
            }
          },
          child: Text(tr(context, 'Refund', 'استرداد')),
        ),
      ],
    );
  }
}

Future<String?> _ask(BuildContext context, String title) {
  final c = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(controller: c, autofocus: true),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
        FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(100, 44)), onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(tr(ctx, 'OK', 'تم'))),
      ],
    ),
  );
}
