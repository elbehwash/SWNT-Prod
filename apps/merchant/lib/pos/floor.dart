import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';
import 'order.dart';

/// Floor plan: tables placed as the restaurant set them up, coloured by state (free, ordering, food ready).
/// Tap a table to open its order; "Takeaway" starts a counter order. Shops without tables go straight to the register.
class FloorScreen extends StatefulWidget {
  const FloorScreen({super.key, required this.pos, required this.events});
  final PosClient pos;
  final EventStream events;
  @override
  State<FloorScreen> createState() => _FloorScreenState();
}

class _FloorScreenState extends State<FloorScreen> {
  List<Map<String, dynamic>>? _floors;
  int _floor = 0;
  StreamSubscription<ServerEvent>? _sub;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    _sub = widget.events.events.where((e) => e.name == 'tables' || e.name == 'kitchen' || e.name == 'payment').listen((_) => _load());
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _load());
  }

  @override
  void dispose() {
    _sub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final f = (await widget.pos.api.get('/v1/pos/floors') as List).cast<Map<String, dynamic>>();
      if (mounted) setState(() => _floors = f);
    } on ApiException catch (e) {
      if (e.status == 0) {
        if (mounted) setState(() => _floors ??= []);
      } else if (mounted) {
        showError(context, e);
      }
    }
  }

  Future<void> _open({Map<String, dynamic>? table, String? orderId}) async {
    Map<String, dynamic>? server;
    if (orderId != null) {
      try {
        server = (await widget.pos.api.get('/v1/pos/orders/$orderId') as Map).cast();
      } catch (e) {
        if (mounted) showError(context, e);
        return;
      }
    }
    if (!mounted) return;
    final draft = server != null
        ? OrderDraft.fromJson(server)
        : OrderDraft(id: newId(), service: table == null ? 'TAKEAWAY' : 'DINE_IN', tableId: table?['id'] as String?, tableName: table?['name'] as String?);
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => OrderScreen(pos: widget.pos, draft: draft, events: widget.events)));
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final floors = _floors;
    if (floors == null) return const Center(child: CircularProgressIndicator());
    if (!(widget.pos.menu?.products.isNotEmpty ?? false)) return SamplePrompt(pos: widget.pos, onLoaded: _load);
    final current = floors.isEmpty ? null : floors[_floor.clamp(0, floors.length - 1)];
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
        child: Row(children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                for (var i = 0; i < floors.length; i++)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 8),
                    child: ChoiceChip(
                      label: Text(floors[i]['name'] as String),
                      selected: i == _floor,
                      onSelected: (_) => setState(() => _floor = i),
                    ),
                  ),
              ]),
            ),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(140, 48), backgroundColor: PosColors.amber, foregroundColor: PosColors.brandDark),
            icon: const Icon(Icons.shopping_bag_outlined),
            label: Text(tr(context, 'Takeaway', 'تيك أواي')),
            onPressed: () => _open(),
          ),
        ]),
      ),
      if (widget.pos.pendingOrderIds.isNotEmpty)
        MaterialBanner(
          content: Text(tr(context, '${widget.pos.pendingOrderIds.length} order(s) taken offline will sync when the connection is back.',
              '${widget.pos.pendingOrderIds.length} طلب مسجّل بدون إنترنت سيتزامن عند عودة الاتصال.')),
          leading: const Icon(Icons.cloud_upload_outlined),
          actions: [TextButton(onPressed: widget.pos.sync, child: Text(tr(context, 'Sync now', 'زامن الآن')))],
        ),
      Expanded(
        child: current == null
            ? EmptyState(icon: Icons.storefront, text: tr(context, 'No tables. Use Takeaway, or add a floor plan in Back office.', 'لا توجد طاولات. استخدم تيك أواي أو أضف الصالة من الإدارة.'))
            : Padding(
                padding: const EdgeInsets.all(12),
                child: _FloorPlan(tables: (current['tables'] as List).cast<Map<String, dynamic>>(), onTap: (t) => _open(table: t, orderId: t['openOrderId'] as String?)),
              ),
      ),
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Wrap(spacing: 16, children: [
          _legend(context, PosColors.free, tr(context, 'Free', 'فاضية')),
          _legend(context, PosColors.busy, tr(context, 'Ordering', 'عليها طلب')),
          _legend(context, PosColors.ready, tr(context, 'Food ready', 'الأكل جاهز')),
        ]),
      ),
    ]);
  }

  Widget _legend(BuildContext c, Color color, String label) => Row(mainAxisSize: MainAxisSize.min, children: [
        Container(width: 14, height: 14, decoration: BoxDecoration(color: color, border: Border.all(color: Colors.black26), borderRadius: BorderRadius.circular(4))),
        const SizedBox(width: 6),
        Text(label),
      ]);
}

/// Tables drawn at their saved positions on a 1000 x 600 plan, scaled to the screen.
class _FloorPlan extends StatelessWidget {
  const _FloorPlan({required this.tables, required this.onTap});
  final List<Map<String, dynamic>> tables;
  final void Function(Map<String, dynamic>) onTap;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, c) {
        final scale = (c.maxWidth / 1000).clamp(0.3, 2.0).toDouble();
        final height = 600 * scale;
        final plan = Container(
          width: 1000 * scale,
          height: height,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
          ),
          child: Stack(children: [
            for (final t in tables) Positioned(left: (t['x'] as int) * scale, top: (t['y'] as int) * scale, child: TableTile(table: t, scale: scale, onTap: () => onTap(t))),
          ]),
        );
        return SingleChildScrollView(child: Center(child: plan));
      });
}

class TableTile extends StatelessWidget {
  const TableTile({super.key, required this.table, required this.scale, this.onTap, this.editing = false});
  final Map<String, dynamic> table;
  final double scale;
  final VoidCallback? onTap;
  final bool editing;

  static Size sizeOf(String shape) => switch (shape) { 'WIDE' => const Size(230, 120), 'ROUND' => const Size(140, 140), _ => const Size(140, 140) };

  @override
  Widget build(BuildContext context) {
    final busy = table['openOrderId'] != null;
    final ready = table['kitchenStatus'] == 'READY';
    final color = ready ? PosColors.ready : busy ? PosColors.busy : PosColors.free;
    final size = sizeOf(table['shape'] as String? ?? 'SQUARE') * scale;
    final round = table['shape'] == 'ROUND';
    final since = table['since'] == null ? null : DateTime.now().difference(DateTime.parse(table['since'] as String)).inMinutes;
    return Material(
      color: color,
      elevation: busy ? 3 : 1,
      shape: round ? const CircleBorder(side: BorderSide(color: Colors.black26)) : RoundedRectangleBorder(borderRadius: BorderRadius.circular(14 * scale + 4), side: const BorderSide(color: Colors.black26)),
      child: InkWell(
        customBorder: round ? const CircleBorder() : RoundedRectangleBorder(borderRadius: BorderRadius.circular(14 * scale + 4)),
        onTap: onTap,
        child: SizedBox(
          width: size.width,
          height: size.height,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text('${table['name']}', style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: Colors.black87)),
                if (busy) ...[
                  Text(Money.format(table['openTotal'] as int? ?? 0, locale: S.of(context).lang), style: const TextStyle(fontWeight: FontWeight.w600, color: Colors.black87)),
                  if (since != null) Text('$since min', style: const TextStyle(fontSize: 12, color: Colors.black54)),
                ] else
                  Text('${table['seats']} ${tr(context, 'seats', 'كراسي')}', style: const TextStyle(fontSize: 12, color: Colors.black54)),
                if (editing) const Icon(Icons.open_with, size: 16, color: Colors.black45),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// An empty catalog: offers the sample for the shop's business type (menu and tables, groceries, medicines, clothes or services).
class SamplePrompt extends StatelessWidget {
  const SamplePrompt({super.key, required this.pos, required this.onLoaded});
  final PosClient pos;
  final VoidCallback onLoaded;
  @override
  Widget build(BuildContext context) {
    final type = pos.businessType;
    final what = switch (type) {
      'RESTAURANT' => tr(context, 'a sample restaurant menu and tables', 'منيو وطاولات مطعم تجريبية'),
      'CAFE' => tr(context, 'a sample café menu', 'منيو كافيه تجريبي'),
      'GROCERY' => tr(context, 'sample groceries with barcodes and items sold by weight', 'بقالة تجريبية بباركود وأصناف بالوزن'),
      'PHARMACY' => tr(context, 'sample medicines with batches and expiry dates', 'أدوية تجريبية بتشغيلات وتواريخ صلاحية'),
      'RETAIL' => tr(context, 'sample clothes in sizes and colours', 'ملابس تجريبية بمقاسات وألوان'),
      'SERVICES' => tr(context, 'sample services and staff who take bookings', 'خدمات تجريبية وموظفين للحجز'),
      _ => tr(context, 'a few sample products', 'منتجات تجريبية'),
    };
    return EmptyState(
      icon: businessTypeIcon(type),
      text: tr(context, 'Your catalog is empty. Add products in Back office, or start from $what.', 'لا توجد منتجات بعد. أضفها من الإدارة، أو ابدأ بـ$what.'),
      action: pos.atLeast('MANAGER')
          ? FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(220, 48)),
              icon: const Icon(Icons.auto_awesome),
              label: Text(tr(context, 'Load the sample', 'حمّل البيانات التجريبية')),
              onPressed: () async {
                try {
                  await pos.api.post('/v1/pos/menu/sample', {});
                  await pos.refreshMenu();
                  onLoaded();
                } catch (e) {
                  if (context.mounted) showError(context, e);
                }
              },
            )
          : null,
    );
  }
}

/// The register for shops without tables (café, grocery, pharmacy, retail, services): the sale is always on screen.
/// Paying, holding or cancelling starts the next sale; held sales wait in the strip at the top.
class CounterScreen extends StatefulWidget {
  const CounterScreen({super.key, required this.pos, required this.events});
  final PosClient pos;
  final EventStream events;
  @override
  State<CounterScreen> createState() => _CounterScreenState();
}

class _CounterScreenState extends State<CounterScreen> {
  OrderDraft _draft = OrderDraft(id: newId(), service: 'TAKEAWAY');
  List<Map<String, dynamic>> _held = [];
  StreamSubscription<ServerEvent>? _sub;

  @override
  void initState() {
    super.initState();
    _loadHeld();
    _sub = widget.events.events.where((e) => e.name == 'tables' || e.name == 'kitchen').listen((_) => _loadHeld());
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _loadHeld() async {
    try {
      final list = (await widget.pos.api.get('/v1/pos/orders?status=DRAFT,OPEN&limit=50') as List).cast<Map<String, dynamic>>();
      if (mounted) setState(() => _held = list.where((o) => o['channel'] == 'POS' && o['tableId'] == null && (o['lines'] as List).isNotEmpty).toList());
    } catch (_) {}
  }

  void _next() {
    setState(() => _draft = OrderDraft(id: newId(), service: 'TAKEAWAY'));
    _loadHeld();
  }

  @override
  Widget build(BuildContext context) {
    if (!(widget.pos.menu?.products.isNotEmpty ?? false)) return SamplePrompt(pos: widget.pos, onLoaded: () => setState(() {}));
    final others = _held.where((o) => o['id'] != _draft.id).toList();
    return Column(children: [
      if (others.isNotEmpty)
        Material(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: SizedBox(
            height: 48,
            child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), children: [
              Center(child: Text(tr(context, 'On hold:', 'في الانتظار:'))),
              const SizedBox(width: 8),
              for (final o in others)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 8),
                  child: ActionChip(
                    avatar: const Icon(Icons.pause_circle_outline, size: 18),
                    label: Text('#${o['number']}${o['customerName'] != null ? ' ${o['customerName']}' : ''} · ${egp(context, o['total'] as int)}'),
                    onPressed: () => setState(() => _draft = OrderDraft.fromJson(o)),
                  ),
                ),
            ]),
          ),
        ),
      Expanded(child: OrderScreen(key: ValueKey(_draft.id), pos: widget.pos, draft: _draft, events: widget.events, onFinished: _next)),
    ]);
  }
}
