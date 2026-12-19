import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';
import 'payment.dart';
import 'scan_sheet.dart';

/// The register: menu on one side, the ticket on the other. Lines are edited on the device and priced locally; the
/// order is saved when it is sent to the kitchen, paid, or left (queued if offline). Removing what the kitchen already
/// has, or a large discount, asks for a manager's PIN.
///
/// [onFinished]: the counter register (shops without tables) shows this screen in place, without a back button;
/// it is called when the sale is paid, held or cancelled, to start the next one.
class OrderScreen extends StatefulWidget {
  const OrderScreen({super.key, required this.pos, required this.draft, required this.events, this.onFinished});
  final PosClient pos;
  final OrderDraft draft;
  final EventStream events;
  final VoidCallback? onFinished;
  @override
  State<OrderScreen> createState() => _OrderScreenState();
}

class _OrderScreenState extends State<OrderScreen> {
  late OrderDraft d = widget.draft;
  String? _category;
  String _search = '';
  bool _dirty = false;
  bool _busy = false;
  bool _showTicket = false; // phone layout

  PosMenu get menu => widget.pos.menu ?? PosMenu([], []);
  bool get _editable => d.status == 'DRAFT' || d.status == 'OPEN';
  bool get _embedded => widget.onFinished != null;
  final _searchCtl = TextEditingController();

  /// Leaves the order: back to the floor plan, or on to the next sale at the counter.
  void _leave() {
    if (_embedded) {
      widget.onFinished!();
    } else {
      Navigator.pop(context);
    }
  }

  void _changed() => setState(() => _dirty = true);

  /// Saves the order; returns false if the server refused or the user cancelled an approval.
  Future<bool> _save() async {
    if (!_dirty && d.server != null) return true;
    if (d.live.isEmpty && d.server == null) return true;
    setState(() => _busy = true);
    try {
      final r = await withApproval(context, widget.pos, (approval) => widget.pos.saveOrder(d, approval: approval).then((v) => v ?? <String, dynamic>{'_queued': true}));
      if (r == null) return false;
      if (r['_queued'] != true) {
        setState(() => d = OrderDraft.fromJson(r)..tableName = r['tableName'] as String? ?? d.tableName);
      } else if (mounted) {
        toast(context, tr(context, 'Saved on this device. It will sync when the connection is back.', 'تم الحفظ على الجهاز، وسيتزامن عند عودة الاتصال.'));
      }
      _dirty = false;
      return true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    if (!await _save()) return;
    try {
      final r = await widget.pos.sendToKitchen(d.id);
      if (r != null) setState(() => d = OrderDraft.fromJson(r));
      if (mounted) toast(context, tr(context, 'Sent to the kitchen', 'اتبعت للمطبخ'));
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _pay() async {
    if (d.live.isEmpty) return;
    if (!await _save()) return;
    if (!mounted) return;
    if (d.server == null) {
      // Offline: cash only, recorded on the device and synced later.
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PaymentScreen(pos: widget.pos, draft: d, events: widget.events, offline: true)));
      if (mounted) _leave();
      return;
    }
    final done = await Navigator.of(context).push<bool>(MaterialPageRoute(builder: (_) => PaymentScreen(pos: widget.pos, draft: d, events: widget.events)));
    if (done == true && mounted) _leave();
    if (done != true) await _reload();
  }

  Future<void> _reload() async {
    try {
      final r = (await widget.pos.api.get('/v1/pos/orders/${d.id}') as Map).cast<String, dynamic>();
      if (mounted) setState(() { d = OrderDraft.fromJson(r); _dirty = false; });
    } catch (_) {}
  }

  /// Adds a product: straight onto the ticket, or through the options sheet for variants, extras, weight or a prescription.
  /// [variantKey] and [grams] come from a scanned barcode.
  Future<void> _add(PosProduct p, {String? variantKey, int? grams}) async {
    if (!_editable) return;
    if (!p.available) {
      toast(context, tr(context, '${p.name} is sold out', '${p.name} خلصان'));
      return;
    }
    final modifiers = p.options.any((g) => !g.isVariant);
    // A scanned variant (size and colour) or a scale label is complete: no questions unless the item needs some.
    if (variantKey != null && !modifiers && !p.needsPrescription) {
      final chosen = chosenFromKey(variantKey);
      final priced = priceWithOptions(p, chosen);
      final same = d.live.where((l) => l.productId == p.id && l.name == priced.label && l.note == null && l.discountBps == 0).firstOrNull;
      if (same != null) {
        same.qty++;
      } else {
        d.lines.add(DraftLine(id: newId(), productId: p.id, name: priced.label, unitPrice: priced.unitPrice, options: chosen, station: p.station));
      }
    } else if (grams != null && !p.hasOptions && !p.needsPrescription) {
      d.lines.add(DraftLine(id: newId(), productId: p.id, name: p.name, unitPrice: p.price, qty: grams, station: p.station, unit: 'KG'));
    } else if (p.hasOptions || p.isWeighed || p.needsPrescription) {
      final line = await showModalBottomSheet<DraftLine>(
        context: context, isScrollControlled: true, showDragHandle: true,
        builder: (_) => OptionsSheet(product: p, grams: grams, variantKey: variantKey),
      );
      if (line == null) return;
      d.lines.add(line);
    } else {
      final same = d.live.where((l) => l.productId == p.id && l.options.isEmpty && l.note == null && l.discountBps == 0).firstOrNull;
      if (same != null) {
        same.qty++;
      } else {
        d.lines.add(DraftLine(id: newId(), productId: p.id, name: p.name, unitPrice: p.price, station: p.station));
      }
    }
    _changed();
  }

  /// A code from the camera, a USB scanner (typed into the search box) or the demo list.
  void _scanned(String code) {
    final hit = lookupBarcode(menu, code);
    _searchCtl.clear();
    setState(() => _search = '');
    if (hit == null) {
      toast(context, tr(context, 'No product has the barcode $code', 'لا يوجد منتج بالباركود $code'));
      return;
    }
    _add(hit.product, variantKey: hit.variantKey, grams: hit.grams);
  }

  Future<void> _scan() async {
    final code = await showModalBottomSheet<String>(context: context, isScrollControlled: true, showDragHandle: true, builder: (_) => ScanSheet(pos: widget.pos));
    if (code != null && mounted) _scanned(code);
  }

  /// Parks the sale (the customer went to fetch something) and starts the next one. Held sales stay on the counter.
  Future<void> _hold() async {
    if (d.live.isEmpty) return;
    if (await _save() && mounted) {
      toast(context, tr(context, 'Sale #${d.number} is on hold', 'البيع #${d.number} في الانتظار'));
      _leave();
    }
  }

  Future<void> _editLine(DraftLine l) async {
    if (!_editable) return;
    final r = await showModalBottomSheet<String>(
      context: context, isScrollControlled: true, showDragHandle: true,
      builder: (_) => _LineSheet(line: l),
    );
    if (r == 'remove') d.lines.remove(l);
    _changed();
  }

  Future<void> _more(String action) async {
    switch (action) {
      case 'discount':
        final v = await _askNumber(context, tr(context, 'Discount on the whole order (%)', 'خصم على الطلب كله (٪)'), d.discountBps ~/ 100);
        if (v == null) return;
        d.discountBps = (v.clamp(0, 100)) * 100;
        _changed();
      case 'guests':
        final v = await _askNumber(context, tr(context, 'Guests', 'عدد الأفراد'), d.guests ?? 2);
        if (v == null) return;
        d.guests = v;
        _changed();
      case 'note':
        final c = TextEditingController(text: d.note);
        final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
          title: Text(tr(ctx, 'Order note', 'ملاحظة على الطلب')),
          content: TextField(controller: c, maxLength: 300, decoration: InputDecoration(hintText: tr(ctx, 'e.g. birthday, no onions', 'مثلًا: عيد ميلاد، بدون بصل'))),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Save', 'حفظ')))],
        ));
        if (ok == true) { d.note = c.text.trim(); _changed(); }
      case 'split':
        if (!await _save() || !mounted) return;
        if (d.server == null) return;
        final r = await showDialog<Map<String, dynamic>>(context: context, builder: (_) => _SplitDialog(order: d));
        if (r == null || !mounted) return;
        try {
          final n = (await widget.pos.api.post('/v1/pos/orders/${d.id}/split', r) as Map).cast<String, dynamic>();
          await _reload();
          if (!mounted) return;
          toast(context, tr(context, 'Moved to a new bill #${n['number']}', 'اتنقل لفاتورة جديدة #${n['number']}'));
          await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => OrderScreen(pos: widget.pos, draft: OrderDraft.fromJson(n), events: widget.events)));
          await _reload();
        } catch (e) {
          if (mounted) showError(context, e);
        }
      case 'transfer':
        if (!await _save() || !mounted || d.server == null) return;
        final floors = (await widget.pos.api.get('/v1/pos/floors') as List).cast<Map<String, dynamic>>();
        if (!mounted) return;
        final t = await showDialog<Map<String, dynamic>>(context: context, builder: (ctx) => SimpleDialog(
          title: Text(tr(ctx, 'Move to table', 'انقل لطاولة')),
          children: [
            for (final f in floors)
              for (final t in (f['tables'] as List).cast<Map<String, dynamic>>())
                if (t['openOrderId'] == null)
                  SimpleDialogOption(onPressed: () => Navigator.pop(ctx, t), child: Text('${f['name']} · ${t['name']}')),
          ],
        ));
        if (t == null) return;
        try {
          final r = (await widget.pos.api.post('/v1/pos/orders/${d.id}/transfer', {'tableId': t['id']}) as Map).cast<String, dynamic>();
          setState(() => d = OrderDraft.fromJson(r));
        } catch (e) {
          if (mounted) showError(context, e);
        }
      case 'customer':
        final c = TextEditingController(text: d.server?['customerName'] as String?);
        final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
          title: Text(tr(ctx, 'Customer name', 'اسم العميل')),
          content: TextField(controller: c, autofocus: true, maxLength: 120),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Save', 'حفظ')))],
        ));
        if (ok == true) {
          d.customerName = c.text.trim().isEmpty ? null : c.text.trim();
          _changed();
        }
      case 'cancel':
        if (d.server == null) {
          if (mounted) _leave();
          return;
        }
        final reason = TextEditingController();
        final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
          title: Text(tr(ctx, 'Cancel this order?', 'إلغاء الطلب؟')),
          content: TextField(controller: reason, decoration: InputDecoration(labelText: tr(ctx, 'Reason', 'السبب'))),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Keep', 'رجوع'))),
            FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(120, 44), backgroundColor: PosColors.danger),
                onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Cancel order', 'إلغاء الطلب'))),
          ],
        ));
        if (ok != true || !mounted) return;
        final r = await withApproval(context, widget.pos, (a) => widget.pos.api.post('/v1/pos/orders/${d.id}/cancel', {'reason': reason.text, 'approval': ?a}));
        if (r != null && mounted) _leave();
    }
  }

  @override
  Widget build(BuildContext context) {
    final wide = isWide(context);
    final title = d.service == 'TAKEAWAY'
        ? (widget.pos.useTables ? tr(context, 'Takeaway', 'تيك أواي') : tr(context, 'Sale', 'بيع'))
        : tr(context, 'Table ${d.tableName ?? ''}', 'طاولة ${d.tableName ?? ''}');
    return PopScope(
      canPop: !_dirty || _embedded,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _save() && context.mounted) Navigator.pop(context);
      },
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !_embedded,
          toolbarHeight: _embedded ? 48 : null,
          title: Text(d.number > 0 ? '$title · #${d.number}' : title),
          actions: [
            if (_embedded && _editable && d.live.isNotEmpty)
              TextButton.icon(onPressed: _busy ? null : _hold, icon: const Icon(Icons.pause_circle_outline), label: Text(tr(context, 'Hold', 'انتظار'))),
            if (!wide)
              TextButton.icon(
                onPressed: () => setState(() => _showTicket = !_showTicket),
                icon: Badge(label: Text('${d.live.fold<int>(0, (a, l) => a + l.qty)}'), child: const Icon(Icons.receipt)),
                label: Text(_showTicket ? tr(context, 'Menu', 'المنيو') : tr(context, 'Ticket', 'الفاتورة')),
              ),
            if (_editable)
              PopupMenuButton<String>(
                onSelected: _more,
                itemBuilder: (c) => [
                  PopupMenuItem(value: 'discount', child: ListTile(leading: const Icon(Icons.percent), title: Text(tr(c, 'Order discount', 'خصم على الطلب')))),
                  if (d.service == 'DINE_IN') PopupMenuItem(value: 'guests', child: ListTile(leading: const Icon(Icons.group_outlined), title: Text(tr(c, 'Guests', 'عدد الأفراد')))),
                  if (d.service == 'TAKEAWAY') PopupMenuItem(value: 'customer', child: ListTile(leading: const Icon(Icons.person_outline), title: Text(tr(c, 'Customer name', 'اسم العميل')))),
                  PopupMenuItem(value: 'note', child: ListTile(leading: const Icon(Icons.sticky_note_2_outlined), title: Text(tr(c, 'Order note', 'ملاحظة')))),
                  if (widget.pos.useTables) PopupMenuItem(value: 'split', child: ListTile(leading: const Icon(Icons.call_split), title: Text(tr(c, 'Split bill by items', 'قسّم الفاتورة')))),
                  if (d.service == 'DINE_IN') PopupMenuItem(value: 'transfer', child: ListTile(leading: const Icon(Icons.swap_horiz), title: Text(tr(c, 'Move to another table', 'انقل لطاولة أخرى')))),
                  PopupMenuItem(value: 'cancel', child: ListTile(leading: const Icon(Icons.delete_outline, color: PosColors.danger), title: Text(tr(c, 'Cancel order', 'إلغاء الطلب')))),
                ],
              ),
          ],
        ),
        body: wide
            ? Row(children: [
                Expanded(child: _menuPane()),
                const VerticalDivider(width: 1),
                SizedBox(width: 380, child: _ticketPane()),
              ])
            : (_showTicket ? _ticketPane() : _menuPane()),
      ),
    );
  }

  Widget _menuPane() {
    final cats = menu.categories.where((c) => c.active).toList();
    final products = menu.products.where((p) => !p.archived &&
        (_category == null || p.categoryId == _category) &&
        (_search.isEmpty || p.name.toLowerCase().contains(_search.toLowerCase()) || (p.barcode ?? '') == _search)).toList();
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: TextField(
          controller: _searchCtl,
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search), hintText: tr(context, 'Search or scan a barcode', 'ابحث أو امسح الباركود'), isDense: true,
            suffixIcon: IconButton(tooltip: tr(context, 'Scan with the camera', 'امسح بالكاميرا'), icon: const Icon(Icons.qr_code_scanner), onPressed: _scan),
          ),
          onChanged: (v) => setState(() => _search = v.trim()),
          // A USB barcode scanner types the code and presses Enter.
          onSubmitted: (v) {
            if (lookupBarcode(menu, v) != null) {
              _scanned(v);
            } else {
              final only = menu.products.where((p) => !p.archived && p.name.toLowerCase().contains(v.trim().toLowerCase())).toList();
              if (only.length == 1) _add(only.first);
            }
          },
        ),
      ),
      SizedBox(
        height: 52,
        child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), children: [
          Padding(padding: const EdgeInsetsDirectional.only(end: 8), child: ChoiceChip(label: Text(tr(context, 'All', 'الكل')), selected: _category == null, onSelected: (_) => setState(() => _category = null))),
          for (final c in cats)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: ChoiceChip(
                avatar: CircleAvatar(backgroundColor: _color(c.color), radius: 6),
                label: Text(c.name), selected: _category == c.id, onSelected: (_) => setState(() => _category = c.id)),
            ),
        ]),
      ),
      Expanded(
        child: GridView.builder(
          padding: const EdgeInsets.all(12),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 180, mainAxisExtent: 112, crossAxisSpacing: 10, mainAxisSpacing: 10),
          itemCount: products.length,
          itemBuilder: (c, i) {
            final p = products[i];
            final cat = menu.categories.where((x) => x.id == p.categoryId).firstOrNull;
            return _ProductTile(product: p, color: _color(cat?.color), onTap: () => _add(p), onLongPress: widget.pos.atLeast('CASHIER') ? () => _toggleSoldOut(p) : null);
          },
        ),
      ),
    ]);
  }

  Future<void> _toggleSoldOut(PosProduct p) async {
    try {
      await widget.pos.api.post('/v1/pos/products/${p.id}/availability', {'available': !p.available});
      await widget.pos.refreshMenu();
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Widget _ticketPane() {
    final t = d.totals(widget.pos.taxRules);
    final theme = Theme.of(context);
    final unsent = d.live.where((l) => l.unsent && l.station != 'NONE').fold<int>(0, (a, l) => a + (l.weighed ? 1 : l.qty - l.sentQty));
    return Container(
      color: theme.colorScheme.surfaceContainerLowest,
      child: Column(children: [
        if (d.status != 'DRAFT')
          Container(
            width: double.infinity,
            color: d.status == 'PAID' ? PosColors.free : PosColors.busy,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text('${statusName(context, d.status)}${d.server?['kitchenStatus'] != null ? ' · ${tr(context, 'Kitchen', 'المطبخ')}: ${statusName(context, d.server!['kitchenStatus'] as String)}' : ''}'),
          ),
        Expanded(
          child: d.lines.isEmpty
              ? EmptyState(icon: Icons.touch_app_outlined, text: tr(context, 'Tap products to add them', 'اضغط على المنتجات لإضافتها'))
              : ListView(children: [
                  for (final l in d.lines)
                    ListTile(
                      onTap: l.voided ? null : () => _editLine(l),
                      leading: CircleAvatar(
                        radius: 16,
                        backgroundColor: l.voided ? Colors.black12 : (l.unsent && l.station != 'NONE' && widget.pos.useKitchen ? PosColors.amber : PosColors.free),
                        child: l.weighed
                            ? const Icon(Icons.scale_outlined, size: 18, color: Colors.black87)
                            : Text('${l.qty}', style: const TextStyle(fontWeight: FontWeight.w700, color: Colors.black87)),
                      ),
                      title: Text(l.name, style: l.voided ? const TextStyle(decoration: TextDecoration.lineThrough, color: Colors.black38) : null),
                      subtitle: Text([
                        if (l.weighed) '${l.qtyText} × ${egp(context, l.unitPrice)}/${tr(context, 'kg', 'كجم')}',
                        if (l.rx != null) 'Rx: ${l.rx}',
                        ...l.optionLabels,
                        if (l.note?.isNotEmpty == true) '“${l.note}”',
                        if (l.discountBps > 0) '-${l.discountBps / 100}%',
                        if (l.voided) tr(context, 'void', 'ملغي'),
                        if (l.sentQty > 0 && !l.voided && widget.pos.useKitchen && l.station != 'NONE') tr(context, '${l.sentQty} sent', '${l.sentQty} اتبعت'),
                      ].join(' · ')),
                      trailing: Text(egp(context, l.voided ? 0 : l.total), style: const TextStyle(fontWeight: FontWeight.w600)),
                    ),
                ]),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Column(children: [
            if (t.discount > 0) _row(tr(context, 'Discount ${d.discountBps / 100}%', 'خصم ${d.discountBps / 100}٪'), '-${egp(context, t.discount)}'),
            if (t.serviceCharge > 0) _row(tr(context, 'Service', 'خدمة'), egp(context, t.serviceCharge)),
            _row(widget.pos.taxRules.pricesIncludeTax ? tr(context, 'Includes VAT', 'شامل الضريبة') : tr(context, 'VAT', 'ضريبة القيمة المضافة'), egp(context, t.tax)),
            if (d.paid > 0) _row(tr(context, 'Paid', 'مدفوع'), egp(context, d.paid)),
            Row(children: [
              Text(tr(context, 'Total', 'الإجمالي'), style: theme.textTheme.titleLarge),
              const Spacer(),
              Text(egp(context, t.total), style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
            ]),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(children: [
            if (widget.pos.useKitchen) ...[
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(56)),
                  onPressed: _busy || unsent == 0 || !_editable ? null : _send,
                  icon: Badge(isLabelVisible: unsent > 0, label: Text('$unsent'), child: Icon(widget.pos.businessType == 'CAFE' ? Icons.local_cafe_outlined : Icons.soup_kitchen_outlined)),
                  label: Text(widget.pos.businessType == 'CAFE' ? tr(context, 'Send', 'للبار') : tr(context, 'Send', 'للمطبخ')),
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              flex: 2,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56), backgroundColor: PosColors.brand),
                onPressed: _busy || d.live.isEmpty || !_editable ? null : _pay,
                icon: const Icon(Icons.payments_outlined),
                label: Text(tr(context, 'Pay ${egp(context, t.total - d.paid)}', 'ادفع ${egp(context, t.total - d.paid)}')),
              ),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _row(String a, String b) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(children: [Text(a), const Spacer(), Text(b)]),
      );
}

Color _color(String? hex) {
  if (hex == null || !hex.startsWith('#') || hex.length != 7) return PosColors.brand;
  return Color(int.parse('FF${hex.substring(1)}', radix: 16));
}

class _ProductTile extends StatelessWidget {
  const _ProductTile({required this.product, required this.color, required this.onTap, this.onLongPress});
  final PosProduct product;
  final Color color;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  @override
  Widget build(BuildContext context) {
    final p = product;
    final low = p.lowStock || (p.trackStock && p.reorderLevel == null && (p.stockQty ?? 0) <= 5);
    final out = p.trackStock && (p.stockQty ?? 0) == 0;
    return Material(
      color: Theme.of(context).colorScheme.surface,
      elevation: 1,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Opacity(
          opacity: p.available && !out ? 1 : 0.45,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(height: 6, color: color),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Expanded(child: Text(p.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
                    if (p.needsPrescription)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(color: PosColors.danger, borderRadius: BorderRadius.circular(4)),
                        child: const Text('Rx', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700)),
                      ),
                  ]),
                  const Spacer(),
                  Row(children: [
                    Expanded(
                      child: Text(
                        p.isWeighed
                            ? '${egp(context, p.price)}/${tr(context, 'kg', 'كجم')}'
                            : p.price == 0 && p.hasOptions
                                ? tr(context, 'from ${egp(context, p.options.first.options.map((o) => o.price).reduce((a, b) => a < b ? a : b))}', 'من ${egp(context, p.options.first.options.map((o) => o.price).reduce((a, b) => a < b ? a : b))}')
                                : egp(context, p.price),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w700),
                      ),
                    ),
                    if (!p.available || out) Text(tr(context, 'Sold out', 'خلصان'), style: const TextStyle(color: PosColors.danger, fontSize: 12))
                    else if (low) Text('${stockText(p.stockQty ?? 0, p.unit)} ${tr(context, 'left', 'متبقي')}', style: const TextStyle(color: PosColors.danger, fontSize: 12))
                    else if (p.isService && p.durationMinutes != null) Text(tr(context, '${p.durationMinutes} min', '${p.durationMinutes} د'), style: const TextStyle(fontSize: 12))
                    else if (p.isWeighed) const Icon(Icons.scale_outlined, size: 16)
                    else if (p.hasOptions) const Icon(Icons.tune, size: 16),
                  ]),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Choose variants (exactly one) and modifiers (up to the group's maximum), quantity and a note.
class _LineSheet extends StatefulWidget {
  const _LineSheet({required this.line});
  final DraftLine line;
  @override
  State<_LineSheet> createState() => _LineSheetState();
}

class _LineSheetState extends State<_LineSheet> {
  late final _note = TextEditingController(text: widget.line.note);
  late final _disc = TextEditingController(text: widget.line.discountBps == 0 ? '' : '${widget.line.discountBps / 100}');
  late final _kg = TextEditingController(text: (widget.line.qty / 1000).toStringAsFixed(3));

  @override
  Widget build(BuildContext context) {
    final l = widget.line;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(l.name, style: Theme.of(context).textTheme.titleLarge),
        if (l.sentQty > 0)
          Text(tr(context, '${l.sentQty} already sent to the kitchen. Going below that needs a manager.', '${l.sentQty} اتبعت للمطبخ. التقليل عن كده يحتاج موافقة المدير.'),
              style: const TextStyle(color: PosColors.danger)),
        const SizedBox(height: 12),
        Row(children: [
          if (l.weighed)
            SizedBox(
              width: 150,
              child: TextField(
                controller: _kg, keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: tr(context, 'Weight', 'الوزن'), suffixText: tr(context, 'kg', 'كجم'), isDense: true),
                onChanged: (v) {
                  final g = ((double.tryParse(v.trim().replaceAll(',', '.')) ?? 0) * 1000).round();
                  if (g > 0) setState(() => l.qty = g);
                },
              ),
            )
          else ...[
            IconButton.outlined(onPressed: l.qty > 1 ? () => setState(() => l.qty--) : null, icon: const Icon(Icons.remove)),
            Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Text('${l.qty}', style: Theme.of(context).textTheme.headlineSmall)),
            IconButton.outlined(onPressed: () => setState(() => l.qty++), icon: const Icon(Icons.add)),
          ],
          const Spacer(),
          Text(egp(context, l.total), style: Theme.of(context).textTheme.titleLarge),
        ]),
        const SizedBox(height: 12),
        TextField(controller: _note, decoration: InputDecoration(labelText: l.station == 'NONE' ? tr(context, 'Note', 'ملاحظة') : tr(context, 'Note for the kitchen', 'ملاحظة للمطبخ'))),
        const SizedBox(height: 12),
        TextField(controller: _disc, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr(context, 'Discount on this item (%)', 'خصم على الصنف (٪)'))),
        const SizedBox(height: 16),
        Row(children: [
          TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: PosColors.danger),
            onPressed: () => Navigator.pop(context, 'remove'),
            icon: const Icon(Icons.delete_outline),
            label: Text(l.sentQty > 0 ? tr(context, 'Void', 'إلغاء الصنف') : tr(context, 'Remove', 'حذف')),
          ),
          const Spacer(),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(140, 48)),
            onPressed: () {
              l.note = _note.text.trim().isEmpty ? null : _note.text.trim();
              l.discountBps = ((double.tryParse(_disc.text.trim()) ?? 0).clamp(0, 100) * 100).round();
              Navigator.pop(context, 'ok');
            },
            child: Text(tr(context, 'Done', 'تم')),
          ),
        ]),
      ]),
    );
  }
}

class _SplitDialog extends StatefulWidget {
  const _SplitDialog({required this.order});
  final OrderDraft order;
  @override
  State<_SplitDialog> createState() => _SplitDialogState();
}

class _SplitDialogState extends State<_SplitDialog> {
  final Map<String, int> _move = {};
  @override
  Widget build(BuildContext context) {
    final lines = widget.order.live;
    return AlertDialog(
      title: Text(tr(context, 'Split: choose what moves to the new bill', 'قسّم: اختار اللي ينتقل للفاتورة الجديدة')),
      content: SizedBox(
        width: 420,
        child: ListView(shrinkWrap: true, children: [
          for (final l in lines)
            ListTile(
              title: Text(l.name),
              subtitle: Text(egp(context, l.unitPrice)),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(onPressed: (_move[l.id] ?? 0) > 0 ? () => setState(() => _move[l.id] = _move[l.id]! - 1) : null, icon: const Icon(Icons.remove_circle_outline)),
                Text('${_move[l.id] ?? 0} / ${l.qty}'),
                IconButton(onPressed: (_move[l.id] ?? 0) < l.qty ? () => setState(() => _move[l.id] = (_move[l.id] ?? 0) + 1) : null, icon: const Icon(Icons.add_circle_outline)),
              ]),
            ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, 'Cancel', 'إلغاء'))),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
          onPressed: _move.values.any((v) => v > 0)
              ? () => Navigator.pop(context, {
                    'newOrderId': newId(),
                    'lines': [for (final e in _move.entries) if (e.value > 0) {'lineId': e.key, 'qty': e.value}],
                  })
              : null,
          child: Text(tr(context, 'Split', 'قسّم')),
        ),
      ],
    );
  }
}

Future<int?> _askNumber(BuildContext context, String title, int initial) async {
  final c = TextEditingController(text: '$initial');
  return showDialog<int>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(controller: c, autofocus: true, keyboardType: TextInputType.number),
      actions: [FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(100, 44)), onPressed: () => Navigator.pop(ctx, int.tryParse(c.text.trim())), child: Text(tr(ctx, 'OK', 'تم')))],
    ),
  );
}
