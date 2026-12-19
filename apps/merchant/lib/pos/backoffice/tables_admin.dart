import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import '../floor.dart';
import 'backoffice.dart';

/// Floors and tables: drag tables to where they stand, rename, seats, shape, and each table's QR code for ordering.
class TablesAdmin extends StatefulWidget {
  const TablesAdmin({super.key, required this.pos});
  final PosClient pos;
  @override
  State<TablesAdmin> createState() => _TablesAdminState();
}

class _TablesAdminState extends State<TablesAdmin> {
  String? _floor;
  /// Positions being dragged, before they are saved.
  final Map<String, Offset> _moved = {};

  Future<List<Map<String, dynamic>>> _load() async => (await widget.pos.api.get('/v1/pos/floors') as List).cast<Map<String, dynamic>>();

  @override
  Widget build(BuildContext context) => Loader<List<Map<String, dynamic>>>(
        load: _load,
        builder: (context, floors, reload) {
          if (floors.isEmpty) {
            return EmptyState(
              icon: Icons.table_restaurant_outlined,
              text: tr(context, 'Add your dining room, then its tables. Takeaway works without tables.', 'أضف صالة الطعام ثم طاولاتها. التيك أواي يعمل بدون طاولات.'),
              action: FilledButton(onPressed: () => _editFloor(context, null, reload), child: Text(tr(context, 'Add a floor', 'إضافة صالة'))),
            );
          }
          final floor = floors.firstWhere((f) => f['id'] == _floor, orElse: () => floors.first);
          final tables = (floor['tables'] as List).cast<Map<String, dynamic>>();
          return Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(children: [
                Expanded(
                  child: Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final f in floors)
                      InputChip(
                        label: Text('${f['name']}'),
                        selected: f['id'] == floor['id'],
                        onSelected: (_) => setState(() { _floor = f['id'] as String; _moved.clear(); }),
                        onDeleted: () => _editFloor(context, f, reload),
                        deleteIcon: const Icon(Icons.edit, size: 16),
                      ),
                    ActionChip(avatar: const Icon(Icons.add, size: 18), label: Text(tr(context, 'Floor', 'صالة')), onPressed: () => _editFloor(context, null, reload)),
                  ]),
                ),
                if (_moved.isNotEmpty) ...[
                  TextButton(onPressed: () => setState(_moved.clear), child: Text(tr(context, 'Undo', 'تراجع'))),
                  const SizedBox(width: 8),
                  FilledButton.icon(style: FilledButton.styleFrom(minimumSize: const Size(64, 44)), icon: const Icon(Icons.save_outlined), label: Text(tr(context, 'Save layout', 'حفظ الترتيب')), onPressed: () => _saveLayout(context, tables, reload)),
                ] else
                  FilledButton.icon(style: FilledButton.styleFrom(minimumSize: const Size(64, 44)), icon: const Icon(Icons.add), label: Text(tr(context, 'Table', 'طاولة')), onPressed: () => _editTable(context, null, floor, tables, reload)),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(tr(context, 'Drag tables to arrange them. Tap a table to edit it or print its QR code.', 'اسحب الطاولات لترتيبها. اضغط على طاولة لتعديلها أو طباعة الكود.'),
                  style: Theme.of(context).textTheme.bodySmall),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: LayoutBuilder(builder: (context, box) {
                  final scale = (box.maxWidth / 1000).clamp(0.2, 1.0).toDouble();
                  final h = 600 * scale + 60;
                  return SingleChildScrollView(
                    child: Container(
                      height: h,
                      width: 1000 * scale + 60,
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surfaceContainerLowest,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
                      ),
                      child: Stack(children: [
                        for (final t in tables.where((t) => t['active'] == true))
                          Builder(builder: (context) {
                            final id = t['id'] as String;
                            final pos = _moved[id] ?? Offset((t['x'] as int).toDouble(), (t['y'] as int).toDouble());
                            final size = TableTile.sizeOf(t['shape'] as String? ?? 'SQUARE');
                            return Positioned(
                              left: pos.dx * scale + 10,
                              top: pos.dy * scale + 10,
                              child: GestureDetector(
                                onPanUpdate: (d) => setState(() {
                                  final next = pos + d.delta / scale;
                                  _moved[id] = Offset(next.dx.clamp(0, 1000 - size.width / 2), next.dy.clamp(0, 600 - size.height / 2));
                                }),
                                child: TableTile(table: t, scale: scale, editing: true, onTap: () => _editTable(context, t, floor, tables, reload)),
                              ),
                            );
                          }),
                      ]),
                    ),
                  );
                }),
              ),
            ),
            if (tables.any((t) => t['active'] != true))
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Wrap(spacing: 8, children: [
                  Text(tr(context, 'Removed:', 'محذوفة:')),
                  for (final t in tables.where((t) => t['active'] != true))
                    ActionChip(label: Text('${t['name']}'), onPressed: () => _editTable(context, t, floor, tables, reload)),
                ]),
              ),
          ]);
        },
      );

  Map<String, dynamic> _tableBody(Map<String, dynamic> t) =>
      {'floorId': t['floorId'], 'name': t['name'], 'seats': t['seats'], 'shape': t['shape'], 'x': t['x'], 'y': t['y'], 'active': t['active']};

  Future<void> _saveLayout(BuildContext context, List<Map<String, dynamic>> tables, VoidCallback reload) async {
    try {
      for (final e in _moved.entries) {
        final t = tables.firstWhere((t) => t['id'] == e.key);
        await widget.pos.api.put('/v1/pos/tables/${e.key}', {..._tableBody(t), 'x': e.value.dx.round(), 'y': e.value.dy.round()});
      }
      setState(_moved.clear);
      reload();
      if (context.mounted) toast(context, tr(context, 'Layout saved', 'تم حفظ الترتيب'));
    } catch (e) {
      if (context.mounted) showError(context, e);
    }
  }

  Future<void> _editFloor(BuildContext context, Map<String, dynamic>? f, VoidCallback reload) async {
    final name = TextEditingController(text: f?['name'] as String? ?? '');
    final r = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(f == null ? tr(ctx, 'New floor', 'صالة جديدة') : tr(ctx, 'Edit floor', 'تعديل الصالة')),
        content: TextField(controller: name, autofocus: true, decoration: InputDecoration(labelText: tr(ctx, 'Name, e.g. Main hall, Terrace', 'الاسم، مثلاً الصالة الرئيسية، التراس'))),
        actions: [
          if (f != null) TextButton(onPressed: () => Navigator.pop(ctx, 'remove'), child: Text(tr(ctx, 'Remove', 'حذف'), style: const TextStyle(color: PosColors.danger))),
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'save'), child: Text(tr(ctx, 'Save', 'حفظ'))),
        ],
      ),
    );
    if (r == null) return;
    try {
      final body = {'name': name.text.trim(), 'sort': f?['sort'] ?? 0};
      if (f == null) {
        final created = (await widget.pos.api.post('/v1/pos/floors', body) as Map).cast<String, dynamic>();
        _floor = created['id'] as String?;
      } else {
        await widget.pos.api.put('/v1/pos/floors/${f['id']}?active=${r != 'remove'}', body);
        if (r == 'remove') _floor = null;
      }
      reload();
    } catch (e) {
      if (context.mounted) showError(context, e);
    }
  }

  Future<void> _editTable(BuildContext context, Map<String, dynamic>? t, Map<String, dynamic> floor, List<Map<String, dynamic>> tables, VoidCallback reload) async {
    final name = TextEditingController(text: t?['name'] as String? ?? '${tables.length + 1}');
    final seats = TextEditingController(text: '${t?['seats'] ?? 4}');
    String shape = t?['shape'] as String? ?? 'SQUARE';
    final r = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(t == null ? tr(ctx, 'New table', 'طاولة جديدة') : tr(ctx, 'Table ${t['name']}', 'طاولة ${t['name']}')),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  Expanded(child: TextField(controller: name, decoration: InputDecoration(labelText: tr(ctx, 'Name or number', 'الاسم أو الرقم')))),
                  const SizedBox(width: 12),
                  SizedBox(width: 100, child: TextField(controller: seats, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr(ctx, 'Seats', 'الكراسي')))),
                ]),
                const SizedBox(height: 16),
                SegmentedButton<String>(
                  segments: [
                    ButtonSegment(value: 'SQUARE', icon: const Icon(Icons.crop_square), label: Text(tr(ctx, 'Square', 'مربعة'))),
                    ButtonSegment(value: 'ROUND', icon: const Icon(Icons.circle_outlined), label: Text(tr(ctx, 'Round', 'دائرية'))),
                    ButtonSegment(value: 'WIDE', icon: const Icon(Icons.crop_16_9), label: Text(tr(ctx, 'Long', 'طويلة'))),
                  ],
                  selected: {shape},
                  onSelectionChanged: (v) => set(() => shape = v.first),
                ),
                if (t != null) ...[
                  const SizedBox(height: 20),
                  Center(child: Container(color: Colors.white, padding: const EdgeInsets.all(8), child: QrImageView(data: t['qr'] as String, size: 180))),
                  const SizedBox(height: 8),
                  Text(tr(ctx, 'Print this and put it on the table. Guests scan it with the SWNTQ app to see the menu, order and pay.',
                      'اطبعه وضعه على الطاولة. يمسحه الضيف بتطبيق سونتك ليرى المنيو ويطلب ويدفع.'), textAlign: TextAlign.center),
                  SelectableText(t['qr'] as String, textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.bodySmall),
                ],
              ]),
            ),
          ),
          actions: [
            if (t != null)
              TextButton(
                onPressed: () => Navigator.pop(ctx, t['active'] == true ? 'remove' : 'restore'),
                child: Text(t['active'] == true ? tr(ctx, 'Remove', 'حذف') : tr(ctx, 'Restore', 'استعادة'), style: TextStyle(color: t['active'] == true ? PosColors.danger : null)),
              ),
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, 'save'), child: Text(tr(ctx, 'Save', 'حفظ'))),
          ],
        ),
      ),
    );
    if (r == null) return;
    final body = {
      'floorId': floor['id'],
      'name': name.text.trim(),
      'seats': int.tryParse(seats.text) ?? 4,
      'shape': shape,
      'x': t?['x'] ?? (40 + (tables.length % 5) * 190),
      'y': t?['y'] ?? (40 + (tables.length ~/ 5 % 3) * 180),
      'active': r == 'remove' ? false : r == 'restore' ? true : (t?['active'] ?? true),
    };
    try {
      if (t == null) {
        await widget.pos.api.post('/v1/pos/tables', body);
      } else {
        await widget.pos.api.put('/v1/pos/tables/${t['id']}', body);
      }
      reload();
    } catch (e) {
      if (context.mounted) showError(context, e);
    }
  }
}
