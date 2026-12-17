import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import 'backoffice.dart';

/// Categories and products, with variants (size), modifiers (extras), kitchen station, sold out and stock.
class MenuAdmin extends StatefulWidget {
  const MenuAdmin({super.key, required this.pos});
  final PosClient pos;
  @override
  State<MenuAdmin> createState() => _MenuAdminState();
}

class _MenuAdminState extends State<MenuAdmin> {
  String? _category; // null = all
  String _query = '';

  Future<Map<String, dynamic>> _load() async => (await widget.pos.api.get('/v1/pos/menu?archived=true') as Map).cast<String, dynamic>();

  Future<void> _changed(VoidCallback reload) async {
    reload();
    try {
      await widget.pos.refreshMenu();
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) => Loader<Map<String, dynamic>>(
        load: _load,
        builder: (context, menu, reload) {
          final cats = (menu['categories'] as List).cast<Map<String, dynamic>>();
          final all = (menu['products'] as List).cast<Map<String, dynamic>>();
          final products = all.where((p) =>
              (_category == null || p['categoryId'] == _category) &&
              (_query.isEmpty || (p['name'] as String).toLowerCase().contains(_query.toLowerCase()))).toList();
          if (cats.isEmpty && all.isEmpty) {
            return EmptyState(
              icon: Icons.restaurant_menu,
              text: tr(context, 'You have no products yet. Add a category, or start from a sample catalog for your type of business that you can edit.',
                  'لا توجد منتجات بعد. أضف قسماً، أو ابدأ بكتالوج تجريبي لنوع نشاطك يمكنك تعديله.'),
              action: Wrap(spacing: 12, children: [
                FilledButton.icon(
                  icon: const Icon(Icons.auto_awesome),
                  label: Text(tr(context, 'Load sample catalog', 'تحميل كتالوج تجريبي')),
                  onPressed: () async {
                    try {
                      await widget.pos.api.post('/v1/pos/menu/sample', {});
                      await _changed(reload);
                    } catch (e) {
                      if (context.mounted) showError(context, e);
                    }
                  },
                ),
                OutlinedButton(onPressed: () => _editCategory(context, null, reload), child: Text(tr(context, 'Add category', 'إضافة قسم'))),
              ]),
            );
          }
          return OfficePage(children: [
            SectionTitle(tr(context, 'Categories', 'الأقسام'),
                trailing: TextButton.icon(icon: const Icon(Icons.add), label: Text(tr(context, 'Category', 'قسم')), onPressed: () => _editCategory(context, null, reload))),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(spacing: 8, runSpacing: 8, children: [
                ChoiceChip(label: Text(tr(context, 'All (${all.length})', 'الكل (${all.length})')), selected: _category == null, onSelected: (_) => setState(() => _category = null)),
                for (final c in cats)
                  InputChip(
                    label: Text('${c['name']} (${all.where((p) => p['categoryId'] == c['id']).length})'),
                    avatar: CircleAvatar(backgroundColor: _color(c['color'] as String?)),
                    selected: _category == c['id'],
                    onSelected: (_) => setState(() => _category = c['id'] as String),
                    onDeleted: () => _editCategory(context, c, reload),
                    deleteIcon: const Icon(Icons.edit, size: 16),
                  ),
              ]),
            ),
            SectionTitle(tr(context, 'Products', 'الأصناف'),
                trailing: FilledButton.icon(
                  icon: const Icon(Icons.add),
                  label: Text(tr(context, 'Product', 'صنف')),
                  onPressed: cats.isEmpty ? null : () => _editProduct(context, null, cats, reload),
                )),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: tr(context, 'Search products', 'ابحث عن صنف')),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            const SizedBox(height: 8),
            for (final p in products)
              ListTile(
                leading: CircleAvatar(
                  backgroundColor: _color(cats.where((c) => c['id'] == p['categoryId']).firstOrNull?['color'] as String?),
                  child: Text((p['name'] as String).characters.first, style: const TextStyle(color: Colors.white)),
                ),
                title: Text('${p['name']}', style: TextStyle(decoration: p['archived'] == true ? TextDecoration.lineThrough : null)),
                subtitle: Text([
                  egp(context, p['price'] as int),
                  if ((p['options'] as List).isNotEmpty) (p['options'] as List).length == 1 ? tr(context, '1 option group', 'مجموعة اختيارات') : tr(context, '${(p['options'] as List).length} option groups', '${(p['options'] as List).length} مجموعات اختيارات'),
                  if (widget.pos.useKitchen) _stationName(context, p['station'] as String),
                  if (p['kind'] == 'SERVICE') tr(context, '${p['durationMinutes']} min', '${p['durationMinutes']} دقيقة'),
                  if (p['unit'] == 'KG') tr(context, 'per kg', 'للكيلو'),
                  if (p['needsPrescription'] == true) tr(context, 'Rx', 'روشتة'),
                  if (p['barcode'] != null) '${p['barcode']}',
                  if (p['trackStock'] == true) tr(context, 'stock ${stockText(p['stockQty'] as int? ?? 0, p['unit'] as String? ?? 'EACH')}', 'المخزون ${stockText(p['stockQty'] as int? ?? 0, p['unit'] as String? ?? 'EACH')}'),
                  if (p['online'] != true) tr(context, 'not in app', 'غير ظاهر في التطبيق'),
                  if (p['archived'] == true) tr(context, 'archived', 'مؤرشف'),
                ].join(' · ')),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(p['available'] == true ? tr(context, 'On sale', 'متاح') : tr(context, 'Sold out', 'نفد'),
                      style: TextStyle(color: p['available'] == true ? PosColors.brand : PosColors.danger)),
                  Switch(
                    value: p['available'] == true,
                    onChanged: p['archived'] == true
                        ? null
                        : (v) async {
                            try {
                              await widget.pos.api.post('/v1/pos/products/${p['id']}/availability', {'available': v});
                              await _changed(reload);
                            } catch (e) {
                              if (context.mounted) showError(context, e);
                            }
                          },
                  ),
                ]),
                onTap: () => _editProduct(context, p, cats, reload),
              ),
            if (products.isEmpty) Padding(padding: const EdgeInsets.all(24), child: Text(tr(context, 'No products here yet.', 'لا توجد أصناف هنا بعد.'), textAlign: TextAlign.center)),
          ]);
        },
      );

  Future<void> _editCategory(BuildContext context, Map<String, dynamic>? c, VoidCallback reload) async {
    final name = TextEditingController(text: c?['name'] as String? ?? '');
    String color = c?['color'] as String? ?? _palette.first;
    bool active = c?['active'] as bool? ?? true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(c == null ? tr(ctx, 'New category', 'قسم جديد') : tr(ctx, 'Edit category', 'تعديل القسم')),
          content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              TextField(controller: name, autofocus: true, decoration: InputDecoration(labelText: tr(ctx, 'Name', 'الاسم'))),
              const SizedBox(height: 16),
              Wrap(spacing: 8, children: [
                for (final p in _palette)
                  InkWell(
                    onTap: () => set(() => color = p),
                    child: CircleAvatar(radius: 16, backgroundColor: _color(p), child: color == p ? const Icon(Icons.check, color: Colors.white, size: 18) : null),
                  ),
              ]),
              if (c != null) SwitchListTile(contentPadding: EdgeInsets.zero, value: active, onChanged: (v) => set(() => active = v), title: Text(tr(ctx, 'Shown on the register', 'ظاهر في الكاشير'))),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ctx, 'Save', 'حفظ'))),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final body = {'name': name.text.trim(), 'color': color, 'sort': c?['sort'] ?? 0, 'active': active};
    try {
      if (c == null) {
        await widget.pos.api.post('/v1/pos/categories', body);
      } else {
        await widget.pos.api.put('/v1/pos/categories/${c['id']}', body);
      }
      await _changed(reload);
    } catch (e) {
      if (context.mounted) showError(context, e);
    }
  }

  Future<void> _editProduct(BuildContext context, Map<String, dynamic>? p, List<Map<String, dynamic>> cats, VoidCallback reload) async {
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => ProductEditor(pos: widget.pos, product: p, categories: cats, defaultCategory: _category ?? cats.first['id'] as String)),
    );
    if (saved == true) await _changed(reload);
  }
}

String _qtyText(int qty, String unit) => unit == 'KG' ? (qty / 1000).toString().replaceFirst(RegExp(r'\.0$'), '') : '$qty';

const _palette = ['#0B6E4F', '#C2410C', '#1D4ED8', '#7C3AED', '#BE185D', '#A16207', '#0F766E', '#475569'];

Color _color(String? hex) {
  final h = (hex ?? '#475569').replaceFirst('#', '');
  return Color(int.tryParse('FF$h', radix: 16) ?? 0xFF475569);
}

String _stationName(BuildContext c, String s) => switch (s) {
      'KITCHEN' => tr(c, 'Kitchen', 'المطبخ'),
      'BAR' => tr(c, 'Bar', 'البار'),
      _ => tr(c, 'No preparation', 'بدون تحضير'),
    };

/// Add or edit one product with its option groups.
class ProductEditor extends StatefulWidget {
  const ProductEditor({super.key, required this.pos, required this.product, required this.categories, required this.defaultCategory});
  final PosClient pos;
  final Map<String, dynamic>? product;
  final List<Map<String, dynamic>> categories;
  final String defaultCategory;
  @override
  State<ProductEditor> createState() => _ProductEditorState();
}

class _ProductEditorState extends State<ProductEditor> {
  late final p = widget.product;
  late final _name = TextEditingController(text: p?['name'] as String? ?? '');
  late final _desc = TextEditingController(text: p?['description'] as String? ?? '');
  late final _price = TextEditingController(text: p == null ? '' : Money.plain(p!['price'] as int));
  late final _sku = TextEditingController(text: p?['sku'] as String? ?? '');
  late final _stock = TextEditingController(text: p?['stockQty'] == null ? '' : _qtyText(p!['stockQty'] as int, p!['unit'] as String? ?? 'EACH'));
  late String _cat = p?['categoryId'] as String? ?? widget.defaultCategory;
  late String _station = p?['station'] as String? ?? 'KITCHEN';
  late bool _available = p?['available'] as bool? ?? true;
  late bool _online = p?['online'] as bool? ?? true;
  late bool _track = p?['trackStock'] as bool? ?? false;
  late bool _archived = p?['archived'] as bool? ?? false;
  late final List<OptionGroup> _groups = [for (final g in (p?['options'] as List? ?? [])) OptionGroup.fromJson((g as Map).cast())];
  late final _barcode = TextEditingController(text: p?['barcode'] as String? ?? '');
  late String _kind = p?['kind'] as String? ?? (widget.pos.businessType == 'SERVICES' ? 'SERVICE' : 'GOOD');
  late String _unit = p?['unit'] as String? ?? 'EACH';
  late bool _rx = p?['needsPrescription'] as bool? ?? false;
  late bool _batches = p?['trackBatches'] as bool? ?? false;
  late final _reorder = TextEditingController(text: p?['reorderLevel'] == null ? '' : _qtyText(p!['reorderLevel'] as int, p!['unit'] as String? ?? 'EACH'));
  late final _duration = TextEditingController(text: '${p?['durationMinutes'] ?? 30}');
  /// Barcode and stock per variant combination, by variant key.
  late final Map<String, (TextEditingController, TextEditingController)> _variantRows = {
    for (final v in (p?['variants'] as List? ?? []))
      '${v['key']}': (TextEditingController(text: v['barcode'] as String? ?? ''), TextEditingController(text: '${v['stock'] ?? ''}')),
  };
  bool _saving = false;

  bool get _service => _kind == 'SERVICE';
  bool get _weighed => _unit == 'KG';
  List<OptionGroup> get _variantGroups => [for (final g in _groups) if (g.isVariant && g.options.isNotEmpty) g];

  /// Every combination of the variant groups' choices: (key, label).
  List<(String, String)> _combos() {
    var out = <(String, String)>[('', '')];
    for (final g in _variantGroups) {
      out = [
        for (final c in out)
          for (final o in g.options) (c.$1.isEmpty ? '${g.id}:${o.id}' : '${c.$1},${g.id}:${o.id}', c.$2.isEmpty ? o.name : '${c.$2} · ${o.name}'),
      ];
      if (out.length > 200) return out.take(200).toList();
    }
    return out.length == 1 && out.first.$1.isEmpty ? [] : out;
  }

  (TextEditingController, TextEditingController) _row(String key) =>
      _variantRows.putIfAbsent(key, () => (TextEditingController(), TextEditingController()));

  /// Stock and reorder level are typed in kg for weighed products and kept in grams.
  int? _qty(String text) {
    final v = double.tryParse(text.trim().replaceAll(',', '.'));
    if (v == null || v < 0) return null;
    return _weighed ? (v * 1000).round() : v.round();
  }

  Future<void> _save() async {
    final price = parseEgp(_price.text);
    if (_name.text.trim().isEmpty || price == null) {
      toast(context, tr(context, 'Enter a name and a price', 'أدخل الاسم والسعر'));
      return;
    }
    if (_service && (int.tryParse(_duration.text) ?? 0) < 5) {
      toast(context, tr(context, 'Enter how long the service takes, in minutes', 'أدخل مدة الخدمة بالدقائق'));
      return;
    }
    for (final g in _groups) {
      if (g.name.trim().isEmpty || g.options.isEmpty || g.options.any((o) => o.name.trim().isEmpty)) {
        toast(context, tr(context, 'Each option group needs a name and at least one named choice', 'كل مجموعة اختيارات تحتاج اسماً واختياراً واحداً على الأقل'));
        return;
      }
    }
    final combos = _service ? <(String, String)>[] : _combos();
    final perVariant = combos.isNotEmpty;
    final variants = [
      for (final c in combos)
        if (_variantRows[c.$1] case final r?)
          if (_track || r.$1.text.trim().isNotEmpty)
            {
              'key': c.$1,
              if (r.$1.text.trim().isNotEmpty) 'barcode': r.$1.text.trim(),
              if (_track) 'stock': int.tryParse(r.$2.text.trim()) ?? 0,
            },
    ];
    final body = {
      'categoryId': _cat,
      'name': _name.text.trim(),
      'description': _desc.text.trim().isEmpty ? null : _desc.text.trim(),
      'price': price,
      'sku': _sku.text.trim().isEmpty ? null : _sku.text.trim(),
      'options': [for (final g in _groups) g.toJson()],
      'station': _station,
      'available': _available,
      'online': _online,
      'barcode': _barcode.text.trim().isEmpty ? null : _barcode.text.trim(),
      'kind': _kind,
      'unit': _service ? 'EACH' : _unit,
      'needsPrescription': _rx,
      'durationMinutes': _service ? int.tryParse(_duration.text) : null,
      'trackStock': !_service && _track,
      'trackBatches': !_service && _track && _batches && combos.isEmpty,
      'stockQty': !_service && _track
          ? (perVariant ? variants.fold<int>(0, (a, v) => a + ((v['stock'] as int?) ?? 0)) : _qty(_stock.text) ?? 0)
          : null,
      'reorderLevel': !_service && _track ? _qty(_reorder.text) : null,
      'variants': variants,
      'sort': p?['sort'] ?? 0,
      'archived': _archived,
    };
    setState(() => _saving = true);
    try {
      if (p == null) {
        await widget.pos.api.post('/v1/pos/products', body);
      } else {
        await widget.pos.api.put('/v1/pos/products/${p!['id']}', body);
      }
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => compactButtons(context, _page(context));

  Widget _page(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Text(p == null ? tr(context, 'New product', 'صنف جديد') : '${p!['name']}'),
          actions: [
            Padding(
              padding: const EdgeInsets.all(8),
              child: FilledButton(onPressed: _saving ? null : _save, child: Text(tr(context, 'Save', 'حفظ'))),
            ),
          ],
        ),
        body: OfficePage(maxWidth: 760, children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              TextField(controller: _name, decoration: InputDecoration(labelText: tr(context, 'Name', 'الاسم'))),
              const SizedBox(height: 12),
              TextField(controller: _desc, maxLines: 2, decoration: InputDecoration(labelText: tr(context, 'Description (shown in the app)', 'الوصف (يظهر في التطبيق)'))),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _price,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(labelText: _weighed && !_service ? tr(context, 'Price per kg', 'السعر للكيلو') : tr(context, 'Price', 'السعر'), prefixText: 'EGP '),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(child: TextField(controller: _sku, decoration: InputDecoration(labelText: tr(context, 'Code (optional)', 'الكود (اختياري)')))),
              ]),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _kind,
                    decoration: InputDecoration(labelText: tr(context, 'Type', 'النوع')),
                    items: [
                      DropdownMenuItem(value: 'GOOD', child: Text(tr(context, 'Product', 'منتج'))),
                      DropdownMenuItem(value: 'SERVICE', child: Text(tr(context, 'Service', 'خدمة'))),
                    ],
                    onChanged: (v) => setState(() => _kind = v!),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _service
                      ? TextField(controller: _duration, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr(context, 'Takes', 'المدة'), suffixText: tr(context, 'min', 'دقيقة')))
                      : DropdownButtonFormField<String>(
                          initialValue: _unit,
                          decoration: InputDecoration(labelText: tr(context, 'Sold by', 'يباع بـ')),
                          items: [
                            DropdownMenuItem(value: 'EACH', child: Text(tr(context, 'Piece', 'القطعة'))),
                            DropdownMenuItem(value: 'KG', child: Text(tr(context, 'Weight (kg)', 'الوزن (كجم)'))),
                          ],
                          onChanged: (v) => setState(() => _unit = v!),
                        ),
                ),
              ]),
              const SizedBox(height: 12),
              TextField(
                controller: _barcode,
                decoration: InputDecoration(
                  labelText: tr(context, 'Barcode', 'الباركود'),
                  prefixIcon: const Icon(Icons.qr_code_scanner),
                  helperText: _weighed && !_service
                      ? tr(context, 'For scale labels use the first 7 digits, e.g. 2000101.', 'لملصقات الميزان استخدم أول ٧ أرقام، مثل 2000101.')
                      : null,
                ),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _cat,
                    decoration: InputDecoration(labelText: tr(context, 'Category', 'القسم')),
                    items: [for (final c in widget.categories) DropdownMenuItem(value: c['id'] as String, child: Text('${c['name']}'))],
                    onChanged: (v) => setState(() => _cat = v!),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _station,
                    decoration: InputDecoration(labelText: tr(context, 'Prepared at', 'يُحضَّر في')),
                    items: [for (final s in ['KITCHEN', 'BAR', 'NONE']) DropdownMenuItem(value: s, child: Text(_stationName(context, s)))],
                    onChanged: (v) => setState(() => _station = v!),
                  ),
                ),
              ]),
            ]),
          ),
          SwitchListTile(value: _available, onChanged: (v) => setState(() => _available = v), title: Text(tr(context, 'On sale (turn off when sold out)', 'متاح للبيع (أوقفه عند النفاد)'))),
          SwitchListTile(value: _online, onChanged: (v) => setState(() => _online = v), title: Text(tr(context, 'Customers can order it in the SWNTQ app', 'يمكن طلبه من تطبيق سونتك'))),
          if (widget.pos.businessType == 'PHARMACY' || _rx)
            SwitchListTile(
              value: _rx,
              onChanged: (v) => setState(() => _rx = v),
              title: Text(tr(context, 'Needs a prescription', 'يحتاج روشتة')),
              subtitle: Text(tr(context, 'The cashier records the prescription number. Never sold in the app.', 'يسجل الكاشير رقم الروشتة. لا يباع من التطبيق.')),
            ),
          if (!_service) ...[
            SwitchListTile(value: _track, onChanged: (v) => setState(() => _track = v), title: Text(tr(context, 'Count stock', 'متابعة المخزون')),
                subtitle: Text(tr(context, 'Sold out automatically at zero', 'يصبح غير متاح تلقائياً عند الصفر'))),
            if (_track && _combos().isEmpty)
              SwitchListTile(
                value: _batches,
                onChanged: (v) => setState(() => _batches = v),
                title: Text(tr(context, 'Track batches and expiry dates', 'متابعة التشغيلات وتواريخ الصلاحية')),
                subtitle: Text(tr(context, 'Stock comes in through Stock > Receive. The oldest expiry sells first.', 'يدخل المخزون من المخزون > استلام. الأقرب انتهاءً يباع أولاً.')),
              ),
            if (_track)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(children: [
                  if (!_batches && _combos().isEmpty) ...[
                    Expanded(
                      child: TextField(
                        controller: _stock,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: InputDecoration(labelText: tr(context, 'In stock now', 'المتوفر الآن'), suffixText: _weighed ? 'kg' : null),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: TextField(
                      controller: _reorder,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(labelText: tr(context, 'Warn when below', 'نبّه عند أقل من'), suffixText: _weighed ? 'kg' : null),
                    ),
                  ),
                ]),
              ),
          ],
          SectionTitle(tr(context, 'Options', 'الاختيارات'),
              trailing: PopupMenuButton<String>(
                icon: const Icon(Icons.add),
                onSelected: (k) => setState(() => _groups.add(OptionGroup(newId().substring(0, 8), '', k == 'variant' ? 1 : 0, k == 'variant' ? 1 : 3, [OptionChoice(newId().substring(0, 8), '', 0)]))),
                itemBuilder: (c) => [
                  PopupMenuItem(value: 'variant', child: Text(tr(c, 'Variant: pick one (size, type)', 'نوع: اختيار واحد (الحجم، النوع)'))),
                  PopupMenuItem(value: 'modifier', child: Text(tr(c, 'Extras: pick any (add-ons)', 'إضافات: اختيار متعدد'))),
                ],
              )),
          if (_groups.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(tr(context, 'No options. Add a variant group such as Size (Small, Large) or extras such as Extra cheese.',
                  'لا توجد اختيارات. أضف مجموعة مثل الحجم (صغير، كبير) أو إضافات مثل جبنة زيادة.')),
            ),
          for (final g in _groups)
            _GroupEditor(group: g, showUnits: _track && !_service, onChanged: () => setState(() {}), onRemove: () => setState(() => _groups.remove(g))),
          if (!_service && _combos().isNotEmpty) ...[
            SectionTitle(_track ? tr(context, 'Barcode and stock per variant', 'الباركود والمخزون لكل نوع') : tr(context, 'Barcode per variant', 'الباركود لكل نوع')),
            for (final c in _combos())
              Padding(
                key: ValueKey('v-${c.$1}'),
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Row(children: [
                  Expanded(flex: 3, child: Text(c.$2)),
                  const SizedBox(width: 12),
                  Expanded(flex: 3, child: TextField(controller: _row(c.$1).$1, decoration: InputDecoration(isDense: true, labelText: tr(context, 'Barcode', 'الباركود')))),
                  if (_track) ...[
                    const SizedBox(width: 12),
                    Expanded(flex: 2, child: TextField(controller: _row(c.$1).$2, keyboardType: TextInputType.number, decoration: InputDecoration(isDense: true, labelText: tr(context, 'Stock', 'المخزون')))),
                  ],
                ]),
              ),
          ],
          if (p != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: OutlinedButton.icon(
                icon: Icon(_archived ? Icons.unarchive_outlined : Icons.archive_outlined),
                label: Text(_archived ? tr(context, 'Restore to the menu', 'إعادة إلى المنيو') : tr(context, 'Archive (remove from the menu)', 'أرشفة (إزالة من المنيو)')),
                onPressed: () {
                  setState(() => _archived = !_archived);
                  _save();
                },
              ),
            ),
        ]),
      );
}

class _GroupEditor extends StatelessWidget {
  const _GroupEditor({required this.group, required this.showUnits, required this.onChanged, required this.onRemove});
  final OptionGroup group;
  final bool showUnits;
  final VoidCallback onChanged;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Expanded(
                child: TextFormField(
                  initialValue: group.name,
                  decoration: InputDecoration(labelText: group.isVariant ? tr(context, 'Variant group (e.g. Size)', 'مجموعة النوع (مثلاً الحجم)') : tr(context, 'Extras group (e.g. Add-ons)', 'مجموعة الإضافات')),
                  onChanged: (v) => group.name = v,
                ),
              ),
              if (!group.isVariant) ...[
                const SizedBox(width: 12),
                SizedBox(
                  width: 110,
                  child: TextFormField(
                    initialValue: '${group.max}',
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(labelText: tr(context, 'Up to', 'حتى')),
                    onChanged: (v) => group.max = (int.tryParse(v) ?? 1).clamp(1, 20),
                  ),
                ),
              ],
              IconButton(tooltip: tr(context, 'Remove group', 'حذف المجموعة'), icon: const Icon(Icons.delete_outline), onPressed: onRemove),
            ]),
            for (var i = 0; i < group.options.length; i++)
              Row(key: ValueKey(group.options[i].id), children: [
                const SizedBox(width: 16),
                Expanded(
                  child: TextFormField(
                    initialValue: group.options[i].name,
                    decoration: InputDecoration(labelText: tr(context, 'Choice', 'الاختيار')),
                    onChanged: (v) {
                      group.options[i].name = v;
                      onChanged();
                    },
                  ),
                ),
                const SizedBox(width: 12),
                SizedBox(
                  width: 140,
                  child: TextFormField(
                    initialValue: group.options[i].price == 0 ? '' : Money.plain(group.options[i].price),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(labelText: tr(context, 'Adds', 'يضيف'), prefixText: '+ '),
                    onChanged: (v) => group.options[i].price = parseEgp(v) ?? 0,
                  ),
                ),
                if (showUnits && group.isVariant) ...[
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 100,
                    child: TextFormField(
                      initialValue: '${group.options[i].units}',
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(labelText: tr(context, 'Stock units', 'وحدات المخزون'), helperText: '×'),
                      onChanged: (v) => group.options[i].units = (int.tryParse(v) ?? 1).clamp(1, 1000),
                    ),
                  ),
                ],
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: group.options.length == 1 ? null : () {
                    group.options.removeAt(i);
                    onChanged();
                  },
                ),
              ]),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                icon: const Icon(Icons.add),
                label: Text(tr(context, 'Add choice', 'إضافة اختيار')),
                onPressed: () {
                  group.options.add(OptionChoice(newId().substring(0, 8), '', 0));
                  onChanged();
                },
              ),
            ),
          ]),
        ),
      );
}
