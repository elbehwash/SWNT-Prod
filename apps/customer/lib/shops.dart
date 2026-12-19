import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';
import 'package:uuid/uuid.dart';

import 'pay.dart';

String _egp(BuildContext c, int p) => Money.format(p, locale: S.of(c).lang);

/// Restaurants and shops that take orders in the app.
class ShopsScreen extends StatefulWidget {
  const ShopsScreen({super.key, required this.api, this.egyptPost});
  final ApiClient api;
  final Map<String, dynamic>? egyptPost;
  @override
  State<ShopsScreen> createState() => _ShopsScreenState();
}

class _ShopsScreenState extends State<ShopsScreen> {
  List<Map<String, dynamic>>? _shops;
  List<Map<String, dynamic>> _orders = [];
  List<Map<String, dynamic>> _bookings = [];
  String? _type; // null = all

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final shops = (await widget.api.get('/v1/shops') as List).cast<Map<String, dynamic>>();
      final orders = (await widget.api.get('/v1/orders?limit=10') as List).cast<Map<String, dynamic>>();
      final bookings = (await widget.api.get('/v1/bookings?limit=20') as List).cast<Map<String, dynamic>>();
      if (mounted) setState(() { _shops = shops; _orders = orders; _bookings = bookings; });
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _cancelBooking(Map<String, dynamic> b) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr(ctx, 'Cancel this booking?', 'إلغاء هذا الحجز؟')),
        content: Text('${b['serviceName']} · ${bookingTime(ctx, b['startsAt'] as String)}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Keep', 'إبقاء'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Cancel booking', 'إلغاء الحجز'))),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.api.post('/v1/bookings/${b['id']}/cancel', {});
      await _load();
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final upcoming = _bookings.where((b) => b['status'] == 'BOOKED').toList();
    final types = {for (final s in _shops ?? <Map<String, dynamic>>[]) s['category'] as String? ?? 'OTHER'}.toList()
      ..sort((a, b) => _typeOrder.indexOf(a).compareTo(_typeOrder.indexOf(b)));
    final active = _orders.where((o) => const {'PLACED', 'SUBMITTED', 'OPEN'}.contains(o['status']) || (o['status'] == 'PAID' && o['kitchenStatus'] != null && o['kitchenStatus'] != 'DONE')).toList();
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, 'Shops', 'المحلات'))),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          if (active.isNotEmpty) ...[
            Text(tr(context, 'Your orders', 'طلباتك'), style: Theme.of(context).textTheme.titleMedium),
            for (final o in active)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.receipt_long),
                  title: Text('${o['merchantName']} · #${o['number']}'),
                  subtitle: Text(orderStatusText(context, o)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => OrderStatusScreen(api: widget.api, orderId: o['id'] as String, egyptPost: widget.egyptPost)));
                    _load();
                  },
                ),
              ),
            const SizedBox(height: 16),
          ],
          if (upcoming.isNotEmpty) ...[
            Text(tr(context, 'Your bookings', 'حجوزاتك'), style: Theme.of(context).textTheme.titleMedium),
            for (final b in upcoming)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.event_available),
                  title: Text('${b['serviceName']} · ${b['shopName'] ?? ''}'),
                  subtitle: Text('${bookingTime(context, b['startsAt'] as String)} · ${b['staffName']}'),
                  trailing: TextButton(onPressed: () => _cancelBooking(b), child: Text(tr(context, 'Cancel', 'إلغاء'))),
                ),
              ),
            const SizedBox(height: 16),
          ],
          if (types.length > 1)
            SizedBox(
              height: 48,
              child: ListView(scrollDirection: Axis.horizontal, children: [
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 8),
                  child: ChoiceChip(label: Text(tr(context, 'All', 'الكل')), selected: _type == null, onSelected: (_) => setState(() => _type = null)),
                ),
                for (final t in types)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 8),
                    child: ChoiceChip(
                      avatar: Icon(shopTypeIcon(t), size: 18),
                      label: Text(shopTypeName(context, t)),
                      selected: _type == t,
                      onSelected: (_) => setState(() => _type = t),
                    ),
                  ),
              ]),
            ),
          Text(tr(context, 'Order from', 'اطلب من'), style: Theme.of(context).textTheme.titleMedium),
          if (_shops == null) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
          if (_shops != null && _shops!.isEmpty)
            Padding(padding: const EdgeInsets.all(24), child: Text(tr(context, 'No shops take app orders yet.', 'لا توجد محلات تستقبل الطلبات بعد.'), textAlign: TextAlign.center)),
          for (final s in (_shops ?? <Map<String, dynamic>>[]).where((s) => _type == null || (s['category'] ?? 'OTHER') == _type))
            Card(
              child: ListTile(
                leading: CircleAvatar(child: Icon(shopTypeIcon(s['category'] as String? ?? 'OTHER'))),
                title: Text('${s['name']}'),
                subtitle: Text.rich(TextSpan(children: [
                  TextSpan(text: '${shopTypeName(context, s['category'] as String? ?? 'OTHER')} · '),
                  TextSpan(
                    text: s['open'] == true ? tr(context, 'Open now', 'مفتوح الآن') : tr(context, 'Closed now', 'مغلق الآن'),
                    style: TextStyle(color: s['open'] == true ? Colors.green.shade700 : null),
                  ),
                  if (s['booking'] == true) TextSpan(text: ' · ${tr(context, 'Book online', 'احجز أونلاين')}'),
                ])),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => ShopMenuScreen(api: widget.api, code: s['code'] as String, egyptPost: widget.egyptPost)));
                  _load();
                },
              ),
            ),
        ]),
      ),
    );
  }
}

const _typeOrder = ['RESTAURANT', 'CAFE', 'GROCERY', 'PHARMACY', 'RETAIL', 'SERVICES', 'OTHER'];

String shopTypeName(BuildContext c, String t) => switch (t) {
      'RESTAURANT' => tr(c, 'Restaurants', 'مطاعم'),
      'CAFE' => tr(c, 'Cafés', 'كافيهات'),
      'GROCERY' => tr(c, 'Grocery', 'بقالة'),
      'PHARMACY' => tr(c, 'Pharmacies', 'صيدليات'),
      'RETAIL' => tr(c, 'Shops', 'محلات'),
      'SERVICES' => tr(c, 'Services', 'خدمات'),
      _ => tr(c, 'Other', 'أخرى'),
    };

IconData shopTypeIcon(String t) => switch (t) {
      'RESTAURANT' => Icons.restaurant,
      'CAFE' => Icons.local_cafe,
      'GROCERY' => Icons.local_grocery_store,
      'PHARMACY' => Icons.local_pharmacy,
      'RETAIL' => Icons.checkroom,
      'SERVICES' => Icons.content_cut,
      _ => Icons.storefront,
    };

/// "Sun 14 Dec · 10:30" in the phone's time.
String bookingTime(BuildContext c, String iso) {
  final t = DateTime.parse(iso).toLocal();
  final ar = S.of(c).lang == 'ar';
  final days = ar ? ['الاثنين', 'الثلاثاء', 'الأربعاء', 'الخميس', 'الجمعة', 'السبت', 'الأحد'] : ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  final months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${days[t.weekday - 1]} ${t.day}${ar ? '/${t.month}' : ' ${months[t.month - 1]}'} · ${_hm(t)}';
}

String _hm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

String orderStatusText(BuildContext c, Map<String, dynamic> o) {
  final paidBack = (o['refunded'] as int? ?? 0) > 0;
  return switch (o['status']) {
    'PLACED' => tr(c, 'Not paid yet', 'لم يُدفع بعد'),
    'SUBMITTED' => tr(c, 'Waiting for the shop to accept', 'في انتظار قبول المحل'),
    'REJECTED' => paidBack ? tr(c, 'The shop could not take it. Refunded.', 'المحل لم يستطع قبوله. تم رد المبلغ.') : tr(c, 'Rejected', 'مرفوض'),
    'EXPIRED' => paidBack ? tr(c, 'Not accepted in time. Refunded.', 'لم يُقبل في الوقت. تم رد المبلغ.') : tr(c, 'Expired', 'انتهت المهلة'),
    'CANCELLED' => paidBack ? tr(c, 'Cancelled. Refunded.', 'ملغي. تم رد المبلغ.') : tr(c, 'Cancelled', 'ملغي'),
    _ => switch (o['kitchenStatus']) {
        'READY' => o['tableName'] != null ? tr(c, 'Ready, coming to your table', 'جاهز، في الطريق لطاولتك') : tr(c, 'Ready for pickup', 'جاهز للاستلام'),
        'DONE' => tr(c, 'Served. Enjoy!', 'تم التقديم. بالهنا!'),
        'PREPARING' => tr(c, 'Being prepared', 'يتم التحضير'),
        _ => tr(c, 'Accepted', 'تم القبول'),
      },
  };
}

/// A shop's menu, the cart and checkout. With [tableQr] the order goes to that table (dine-in).
class ShopMenuScreen extends StatefulWidget {
  const ShopMenuScreen({super.key, required this.api, required this.code, this.tableQr, this.tableName, this.egyptPost});
  final ApiClient api;
  final String code;
  final String? tableQr;
  final String? tableName;
  final Map<String, dynamic>? egyptPost;
  @override
  State<ShopMenuScreen> createState() => _ShopMenuScreenState();
}

class _ShopMenuScreenState extends State<ShopMenuScreen> {
  Map<String, dynamic>? _shop;
  PosMenu? _menu;
  final List<DraftLine> _cart = [];
  String? _category;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final s = (await widget.api.get('/v1/shops/${widget.code}') as Map).cast<String, dynamic>();
      if (mounted) setState(() { _shop = s; _menu = PosMenu.fromJson((s['menu'] as Map).cast()); });
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  PosTaxRules get _rules => PosTaxRules.fromJson(_shop!);
  PosTotals get _totals => PosPricing.totals([for (final l in _cart) l.total], 0, widget.tableQr != null, _rules);

  bool get _booking => _shop!['booking'] == true;

  Future<void> _add(PosProduct p) async {
    if (!p.available) return;
    if (p.isService && _booking) {
      final booked = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => BookingScreen(api: widget.api, shop: _shop!, service: p)));
      if (booked == true && mounted) Navigator.pop(context);
      return;
    }
    if (!p.hasOptions && !p.isWeighed) {
      final same = _cart.where((l) => l.productId == p.id && l.options.isEmpty && l.note == null).firstOrNull;
      setState(() => same != null ? same.qty++ : _cart.add(DraftLine(id: const Uuid().v4(), productId: p.id, name: p.name, unitPrice: p.price, station: p.station)));
      return;
    }
    final line = await showModalBottomSheet<DraftLine>(context: context, isScrollControlled: true, showDragHandle: true, builder: (_) => OptionsSheet(product: p, forCustomer: true));
    if (line != null) setState(() => _cart.add(line));
  }

  Future<void> _checkout() async {
    final placed = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _Checkout(api: widget.api, shop: _shop!, cart: _cart, tableQr: widget.tableQr, tableName: widget.tableName, totals: _totals, onChanged: () => setState(() {})),
    );
    if (placed == null || !mounted) return;
    await Navigator.pushReplacement(context, MaterialPageRoute<void>(
      builder: (_) => OrderStatusScreen(api: widget.api, orderId: placed['id'] as String, egyptPost: widget.egyptPost, payNow: true),
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (_shop == null) return Scaffold(appBar: AppBar(), body: const Center(child: CircularProgressIndicator()));
    final menu = _menu!;
    final cats = menu.categories.where((c) => menu.products.any((p) => p.categoryId == c.id)).toList();
    final shown = menu.products.where((p) => _category == null || p.categoryId == _category).toList();
    final count = _cart.fold<int>(0, (a, l) => a + (l.weighed ? 1 : l.qty));
    return Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${_shop!['name']}'),
          Text(
            widget.tableName != null
                ? tr(context, 'Table ${widget.tableName}', 'طاولة ${widget.tableName}')
                : _shop!['open'] == true ? tr(context, 'Pickup · open now', 'استلام · مفتوح الآن') : tr(context, 'Closed now', 'مغلق الآن'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ]),
      ),
      body: Column(children: [
        SizedBox(
          height: 52,
          child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8), children: [
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: ChoiceChip(label: Text(tr(context, 'All', 'الكل')), selected: _category == null, onSelected: (_) => setState(() => _category = null)),
            ),
            for (final c in cats)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: ChoiceChip(label: Text(c.name), selected: _category == c.id, onSelected: (_) => setState(() => _category = c.id)),
              ),
          ]),
        ),
        if (_shop!['open'] != true)
          MaterialBanner(
            content: Text(tr(context, 'The shop is closed now. You can look at the menu, but orders open with the shop.', 'المحل مغلق الآن. يمكنك تصفح المنيو، والطلب يفتح مع فتح المحل.')),
            actions: const [SizedBox.shrink()],
          ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 96),
            itemCount: shown.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final p = shown[i];
              final inCart = _cart.where((l) => l.productId == p.id).fold<int>(0, (a, l) => a + (l.weighed ? 1 : l.qty));
              return ListTile(
                contentPadding: const EdgeInsets.symmetric(vertical: 6),
                enabled: p.available,
                title: Text(p.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (p.description != null) Text(p.description!, maxLines: 2, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 4),
                  Text(
                      !p.available
                          ? tr(context, 'Sold out', 'نفد')
                          : '${p.options.any((g) => g.isVariant && g.options.any((o) => o.price > 0)) ? tr(context, 'from ', 'من ') : ''}${_egp(context, p.price)}'
                              '${p.isWeighed ? tr(context, ' / kg', ' / كجم') : ''}'
                              '${p.isService && p.durationMinutes != null ? tr(context, ' · ${p.durationMinutes} min', ' · ${p.durationMinutes} دقيقة') : ''}',
                      style: TextStyle(color: p.available ? Theme.of(context).colorScheme.primary : Colors.red.shade700, fontWeight: FontWeight.w600)),
                ]),
                trailing: inCart > 0
                    ? CircleAvatar(radius: 16, child: Text('$inCart'))
                    : p.isService && _booking
                        ? FilledButton.tonal(onPressed: p.available ? () => _add(p) : null, child: Text(tr(context, 'Book', 'احجز')))
                        : IconButton.filledTonal(onPressed: p.available ? () => _add(p) : null, icon: const Icon(Icons.add)),
                onTap: p.available ? () => _add(p) : null,
              );
            },
          ),
        ),
      ]),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: _cart.isEmpty
          ? null
          : Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: FilledButton(
                key: const Key('cart'),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
                onPressed: _checkout,
                child: Row(children: [
                  CircleAvatar(radius: 14, backgroundColor: Colors.white24, child: Text('$count', style: const TextStyle(color: Colors.white))),
                  const SizedBox(width: 12),
                  Expanded(child: Text(tr(context, 'View order', 'عرض الطلب'))),
                  Text(_egp(context, _totals.total)),
                ]),
              ),
            ),
    );
  }
}

class _Checkout extends StatefulWidget {
  const _Checkout({required this.api, required this.shop, required this.cart, required this.tableQr, required this.tableName, required this.totals, required this.onChanged});
  final ApiClient api;
  final Map<String, dynamic> shop;
  final List<DraftLine> cart;
  final String? tableQr;
  final String? tableName;
  final PosTotals totals;
  final VoidCallback onChanged;
  @override
  State<_Checkout> createState() => _CheckoutState();
}

class _CheckoutState extends State<_Checkout> {
  final _note = TextEditingController();
  final _id = const Uuid().v4();
  bool _busy = false;

  PosTotals get _t => PosPricing.totals([for (final l in widget.cart) l.total], 0, widget.tableQr != null, PosTaxRules.fromJson(widget.shop));

  Future<void> _place() async {
    setState(() => _busy = true);
    try {
      final o = (await widget.api.post('/v1/orders', {
        'id': _id,
        if (widget.tableQr != null) 'tableQr': widget.tableQr else 'merchantCode': widget.shop['code'],
        if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
        'lines': [for (final l in widget.cart) l.toInput()],
      }) as Map).cast<String, dynamic>();
      if (mounted) Navigator.pop(context, o);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _t;
    Widget row(String a, int v, {bool bold = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(children: [
            Expanded(child: Text(a, style: bold ? const TextStyle(fontWeight: FontWeight.w700, fontSize: 18) : null)),
            Text(_egp(context, v), style: bold ? const TextStyle(fontWeight: FontWeight.w700, fontSize: 18) : null),
          ]),
        );
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.85),
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 20), children: [
          Text(widget.tableName != null ? tr(context, 'Your order · Table ${widget.tableName}', 'طلبك · طاولة ${widget.tableName}') : tr(context, 'Your order · Pickup', 'طلبك · استلام'),
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          for (final l in widget.cart)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(children: [
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: Icon(l.qty == 1 || l.weighed ? Icons.delete_outline : Icons.remove),
                  onPressed: () {
                    setState(() => l.qty == 1 || l.weighed ? widget.cart.remove(l) : l.qty--);
                    widget.onChanged();
                    if (widget.cart.isEmpty) Navigator.pop(context);
                  },
                ),
                Text(l.weighed ? l.qtyText : '${l.qty}×'),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(l.name),
                    if (l.optionLabels.isNotEmpty || l.note != null)
                      Text([...l.optionLabels, ?l.note].join(', '), style: Theme.of(context).textTheme.bodySmall),
                  ]),
                ),
                Text(_egp(context, l.total)),
              ]),
            ),
          const Divider(),
          row(tr(context, 'Subtotal', 'المجموع'), t.subtotal),
          if (t.serviceCharge > 0) row(tr(context, 'Service', 'الخدمة'), t.serviceCharge),
          if (!PosTaxRules.fromJson(widget.shop).pricesIncludeTax) row(tr(context, 'VAT', 'الضريبة'), t.tax),
          row(tr(context, 'Total', 'الإجمالي'), t.total, bold: true),
          if (PosTaxRules.fromJson(widget.shop).pricesIncludeTax)
            Text(tr(context, 'Includes VAT ${_egp(context, t.tax)}', 'شامل الضريبة ${_egp(context, t.tax)}'), style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 12),
          TextField(controller: _note, maxLength: 200, decoration: InputDecoration(labelText: tr(context, 'Note for the shop', 'ملاحظة للمحل'), isDense: true)),
          FilledButton(
            key: const Key('place-order'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _busy || (widget.shop['open'] != true) ? null : _place,
            child: Text(tr(context, 'Place order and pay ${_egp(context, t.total)}', 'أرسل الطلب وادفع ${_egp(context, t.total)}')),
          ),
          const SizedBox(height: 8),
          Text(tr(context, 'The shop accepts your order after you pay. If it does not, you get your money back automatically.',
              'يقبل المحل طلبك بعد الدفع. وإذا لم يقبله يُرد المبلغ تلقائياً.'), textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodySmall),
        ]),
      ),
    );
  }
}

/// Live status of one order, with pay and cancel.
class OrderStatusScreen extends StatefulWidget {
  const OrderStatusScreen({super.key, required this.api, required this.orderId, this.egyptPost, this.payNow = false});
  final ApiClient api;
  final String orderId;
  final Map<String, dynamic>? egyptPost;
  final bool payNow;
  @override
  State<OrderStatusScreen> createState() => _OrderStatusScreenState();
}

class _OrderStatusScreenState extends State<OrderStatusScreen> {
  Map<String, dynamic>? _o;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load().then((_) {
      if (widget.payNow && _o?['status'] == 'PLACED') _pay();
    });
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final o = (await widget.api.get('/v1/orders/${widget.orderId}') as Map).cast<String, dynamic>();
      if (mounted) setState(() => _o = o);
    } catch (_) {}
  }

  Future<void> _pay() async {
    try {
      final payee = (await widget.api.post('/v1/qr/resolve', {'qr': _o!['qr']}) as Map).cast<String, dynamic>();
      if (!mounted) return;
      await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => PayScreen(api: widget.api, payee: payee, egyptPost: widget.egyptPost)));
      await _load();
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _cancel() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr(ctx, 'Cancel this order?', 'إلغاء الطلب؟')),
        content: Text(_o!['status'] == 'SUBMITTED' ? tr(ctx, 'Your money comes back to your wallet.', 'يرجع المبلغ إلى محفظتك.') : ''),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Keep it', 'إبقاء'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Cancel order', 'إلغاء الطلب'))),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final o = (await widget.api.post('/v1/orders/${widget.orderId}/cancel', {}) as Map).cast<String, dynamic>();
      if (mounted) setState(() => _o = o);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final o = _o;
    if (o == null) return Scaffold(appBar: AppBar(), body: const Center(child: CircularProgressIndicator()));
    final status = o['status'] as String;
    final kitchen = o['kitchenStatus'] as String?;
    final step = switch (status) {
      'PLACED' => 0,
      'SUBMITTED' => 1,
      'OPEN' || 'PAID' => kitchen == 'READY' || kitchen == 'DONE' ? 3 : 2,
      _ => -1,
    };
    final acceptBy = o['acceptBy'] == null ? null : DateTime.parse(o['acceptBy'] as String);
    final left = acceptBy?.difference(DateTime.now());
    final steps = [
      tr(context, 'Pay', 'الدفع'),
      tr(context, 'Shop accepts', 'قبول المحل'),
      tr(context, 'Preparing', 'التحضير'),
      o['tableName'] != null ? tr(context, 'Served', 'التقديم') : tr(context, 'Ready for pickup', 'جاهز للاستلام'),
    ];
    return Scaffold(
      appBar: AppBar(title: Text('${o['merchantName']} · #${o['number']}')),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        Text(orderStatusText(context, o), key: const Key('order-status'), style: Theme.of(context).textTheme.headlineSmall),
        if (status == 'SUBMITTED' && left != null && !left.isNegative)
          Text(tr(context, 'The shop has ${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')} to accept.', 'أمام المحل ${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')} للقبول.')),
        const SizedBox(height: 16),
        if (step >= 0)
          for (var i = 0; i < steps.length; i++)
            ListTile(
              dense: true,
              leading: Icon(i < step || (i == step && step == 3) ? Icons.check_circle : i == step ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                  color: i <= step ? Theme.of(context).colorScheme.primary : Theme.of(context).disabledColor),
              title: Text(steps[i], style: TextStyle(fontWeight: i == step ? FontWeight.w700 : null)),
            ),
        const Divider(),
        if (o['tableName'] != null) Text(tr(context, 'Table ${o['tableName']}', 'طاولة ${o['tableName']}')),
        for (final l in (o['lines'] as List).cast<Map<String, dynamic>>().where((l) => l['voided'] != true))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(children: [Expanded(child: Text('${l['qty']}× ${l['name']}')), Text(_egp(context, l['total'] as int))]),
          ),
        const Divider(),
        Row(children: [
          Expanded(child: Text(tr(context, 'Total', 'الإجمالي'), style: const TextStyle(fontWeight: FontWeight.w700))),
          Text(_egp(context, o['total'] as int), style: const TextStyle(fontWeight: FontWeight.w700)),
        ]),
        if ((o['refunded'] as int? ?? 0) > 0)
          Row(children: [Expanded(child: Text(tr(context, 'Refunded', 'تم رده'))), Text(_egp(context, o['refunded'] as int))]),
        if (o['receiptNo'] != null) Text(tr(context, 'Receipt no. ${o['receiptNo']}', 'إيصال رقم ${o['receiptNo']}'), style: Theme.of(context).textTheme.bodySmall),
        if (o['eReceipt'] is Map && (o['eReceipt'] as Map)['uuid'] != null) ...[
          const SizedBox(height: 4),
          Text(tr(context, 'ETA e-receipt', 'إيصال إلكتروني من مصلحة الضرائب'), style: Theme.of(context).textTheme.bodySmall),
          SelectableText('${(o['eReceipt'] as Map)['shareUrl'] ?? (o['eReceipt'] as Map)['uuid']}', style: Theme.of(context).textTheme.bodySmall),
        ],
        const SizedBox(height: 24),
        if (status == 'PLACED')
          FilledButton(key: const Key('pay-order'), style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)), onPressed: _pay,
              child: Text(tr(context, 'Pay ${_egp(context, o['due'] as int? ?? o['total'] as int)}', 'ادفع ${_egp(context, o['due'] as int? ?? o['total'] as int)}'))),
        if (status == 'PLACED' || status == 'SUBMITTED')
          TextButton(onPressed: _cancel, child: Text(tr(context, 'Cancel order', 'إلغاء الطلب'))),
      ]),
    );
  }
}

/// Book a service: pick a day, who (or anyone), and a free time. Paid at the shop after the visit.
class BookingScreen extends StatefulWidget {
  const BookingScreen({super.key, required this.api, required this.shop, required this.service});
  final ApiClient api;
  final Map<String, dynamic> shop;
  final PosProduct service;
  @override
  State<BookingScreen> createState() => _BookingScreenState();
}

class _BookingScreenState extends State<BookingScreen> {
  late final List<DateTime> _days = [
    for (var i = 0; i < 14; i++) DateTime.now().add(Duration(days: i)),
  ];
  late DateTime _day = _days.first;
  String? _staff; // null = anyone
  List<Map<String, dynamic>>? _slots;
  String? _picked;
  final _note = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  String _iso(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Future<void> _load() async {
    setState(() { _slots = null; _picked = null; });
    try {
      final r = await widget.api.get('/v1/shops/${widget.shop['code']}/slots?productId=${widget.service.id}&date=${_iso(_day)}') as List;
      if (mounted) setState(() => _slots = r.cast<Map<String, dynamic>>());
    } catch (e) {
      if (mounted) {
        setState(() => _slots = []);
        showError(context, e);
      }
    }
  }

  Future<void> _book() async {
    setState(() => _busy = true);
    try {
      await widget.api.post('/v1/bookings', {
        'id': const Uuid().v4(),
        'merchantCode': widget.shop['code'],
        'productId': widget.service.id,
        'staffId': ?_staff,
        'startsAt': _picked,
        if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
      });
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          icon: const Icon(Icons.event_available, size: 40),
          title: Text(tr(ctx, 'Booked', 'تم الحجز')),
          content: Text(tr(ctx, '${widget.service.name} at ${widget.shop['name']}, ${bookingTime(ctx, _picked!)}. You pay at the shop after your visit.',
              '${widget.service.name} في ${widget.shop['name']}، ${bookingTime(ctx, _picked!)}. الدفع في المحل بعد الزيارة.')),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'OK', 'حسناً')))],
        ),
      );
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        showError(context, e);
        _load();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ar = S.of(context).lang == 'ar';
    final dayNames = ar ? ['اثنين', 'ثلاثاء', 'أربعاء', 'خميس', 'جمعة', 'سبت', 'أحد'] : ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final staff = <String, String>{
      for (final s in _slots ?? <Map<String, dynamic>>[])
        for (final st in (s['staff'] as List).cast<Map<String, dynamic>>()) st['id'] as String: st['name'] as String,
    };
    final slots = (_slots ?? []).where((s) => _staff == null || (s['staff'] as List).any((st) => st['id'] == _staff)).toList();
    return Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.service.name),
          Text('${widget.shop['name']} · ${_egp(context, widget.service.price)} · ${tr(context, '${widget.service.durationMinutes} min', '${widget.service.durationMinutes} دقيقة')}',
              style: Theme.of(context).textTheme.bodySmall),
        ]),
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text(tr(context, 'Day', 'اليوم'), style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        SizedBox(
          height: 64,
          child: ListView(scrollDirection: Axis.horizontal, children: [
            for (final d in _days)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: ChoiceChip(
                  label: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(d == _days.first ? tr(context, 'Today', 'اليوم') : dayNames[d.weekday - 1]),
                    Text('${d.day}/${d.month}', style: Theme.of(context).textTheme.bodySmall),
                  ]),
                  selected: _iso(d) == _iso(_day),
                  onSelected: (_) {
                    _day = d;
                    _load();
                  },
                ),
              ),
          ]),
        ),
        if (staff.length > 1) ...[
          const SizedBox(height: 16),
          Text(tr(context, 'With', 'مع'), style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            ChoiceChip(label: Text(tr(context, 'Anyone', 'أي شخص')), selected: _staff == null, onSelected: (_) => setState(() { _staff = null; _picked = null; })),
            for (final e in staff.entries)
              ChoiceChip(label: Text(e.value), selected: _staff == e.key, onSelected: (_) => setState(() { _staff = e.key; _picked = null; })),
          ]),
        ],
        const SizedBox(height: 16),
        Text(tr(context, 'Time', 'الوقت'), style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        if (_slots == null)
          const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
        else if (slots.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(tr(context, 'No free times this day. Try another day.', 'لا توجد مواعيد متاحة هذا اليوم. جرّب يوماً آخر.'), textAlign: TextAlign.center),
          )
        else
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final s in slots)
              ChoiceChip(
                label: Text(_hm(DateTime.parse(s['startsAt'] as String).toLocal())),
                selected: _picked == s['startsAt'],
                onSelected: (_) => setState(() => _picked = s['startsAt'] as String),
              ),
          ]),
        const SizedBox(height: 16),
        TextField(controller: _note, decoration: InputDecoration(labelText: tr(context, 'Note for the shop (optional)', 'ملاحظة للمحل (اختياري)'))),
        const SizedBox(height: 8),
        Text(tr(context, 'No payment now. You pay at the shop after your visit, with SWNTQ or cash.', 'لا دفع الآن. تدفع في المحل بعد الزيارة بسونتك أو نقداً.'),
            style: Theme.of(context).textTheme.bodySmall),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: FilledButton(
            key: const Key('book'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _picked == null || _busy ? null : _book,
            child: Text(_picked == null
                ? tr(context, 'Choose a time', 'اختر وقتاً')
                : tr(context, 'Book ${bookingTime(context, _picked!)}', 'احجز ${bookingTime(context, _picked!)}')),
          ),
        ),
      ),
    );
  }
}
