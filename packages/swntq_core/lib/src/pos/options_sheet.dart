import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../money.dart';
import '../strings.dart';
import 'models.dart';

/// Pick variants and extras, a note and the quantity (or weight) for one product. Used by the register and the customer app.
/// Pops with a [DraftLine].
///
/// [grams]: a weight read from a scale label, for items sold by weight. [variantKey]: a variant already chosen by its barcode.
class OptionsSheet extends StatefulWidget {
  const OptionsSheet({super.key, required this.product, this.forCustomer = false, this.grams, this.variantKey});
  final PosProduct product;
  final bool forCustomer;
  final int? grams;
  final String? variantKey;
  @override
  State<OptionsSheet> createState() => _OptionsSheetState();
}

class _OptionsSheetState extends State<OptionsSheet> {
  final Map<String, Set<String>> _picked = {};
  int _qty = 1;
  final _note = TextEditingController();
  final _kg = TextEditingController();
  final _rx = TextEditingController();

  PosProduct get _p => widget.product;

  @override
  void initState() {
    super.initState();
    final preset = {for (final part in (widget.variantKey ?? '').split(',').where((e) => e.contains(':'))) part.split(':')[0]: part.split(':')[1]};
    for (final g in _p.options) {
      if (!g.isVariant) {
        _picked[g.id] = {};
        continue;
      }
      // Start on the preset choice, else the first one in stock.
      final first = preset[g.id] ?? g.options.map((o) => o.id).firstWhere((id) => _inStock(g.id, id), orElse: () => g.options.first.id);
      _picked[g.id] = {first};
    }
    if (_p.isWeighed) {
      final grams = widget.grams ?? (widget.forCustomer ? 500 : null);
      if (grams != null) _kg.text = (grams / 1000).toStringAsFixed(3);
    }
  }

  List<Chosen> get _chosen => [for (final e in _picked.entries) for (final o in e.value) Chosen(e.key, o)];

  /// Whether choosing [optionId] in [groupId] (with the other current choices) leaves a variant in stock.
  bool _inStock(String groupId, String optionId) {
    if (!_p.stockByVariant) return true;
    final chosen = [for (final c in _chosen) if (c.group != groupId) c, Chosen(groupId, optionId)];
    final groups = _p.options.where((g) => g.isVariant).toList();
    // Only judge when every variant group has a choice.
    if (groups.any((g) => chosen.every((c) => c.group != g.id))) return true;
    return (_p.stockFor(variantKey(groups, chosen)) ?? 1) > 0;
  }

  int? get _grams {
    final v = double.tryParse(_kg.text.trim().replaceAll(',', '.'));
    if (v == null || v <= 0) return null;
    return (v * 1000).round();
  }

  int get _amount => _p.isWeighed ? (_grams ?? 0) : _qty;

  int? get _left {
    final key = _p.stockByVariant ? variantKey(_p.options, _chosen) : '';
    final have = _p.stockFor(key);
    if (have == null) return null;
    return have ~/ priceWithOptions(_p, _chosen).units;
  }

  bool get _valid =>
      _p.options.every((g) => (_picked[g.id]!.length >= g.min) && (_picked[g.id]!.length <= g.max)) &&
      _amount > 0 &&
      (_left == null || _amount <= (_p.isWeighed ? _p.stockFor('')! : _left!)) &&
      (!_p.needsPrescription || widget.forCustomer || _rx.text.trim().isNotEmpty);

  @override
  Widget build(BuildContext context) {
    final p = _p;
    final lang = S.of(context).lang;
    final priced = priceWithOptions(p, _chosen);
    final lineTotal = p.isWeighed ? ((priced.unitPrice * (_grams ?? 0) + 500) / 1000).floor() : priced.unitPrice * _qty;
    final left = _left;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.85),
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 20), children: [
          Text(p.name, style: Theme.of(context).textTheme.headlineSmall),
          if (p.description != null) Text(p.description!),
          if (p.isWeighed) Text(tr(context, '${Money.format(p.price, locale: lang)} per kg', '${Money.format(p.price, locale: lang)} للكيلو')),
          if (p.isService && p.durationMinutes != null) Text(tr(context, '${p.durationMinutes} minutes', '${p.durationMinutes} دقيقة')),
          if (p.needsPrescription)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(children: [
                Icon(Icons.medical_information_outlined, size: 18, color: Theme.of(context).colorScheme.error),
                const SizedBox(width: 6),
                Expanded(child: Text(tr(context, 'Prescription item', 'صنف بروشتة'), style: TextStyle(color: Theme.of(context).colorScheme.error))),
              ]),
            ),
          for (final g in p.options) ...[
            const SizedBox(height: 16),
            Text(g.isVariant ? g.name : '${g.name} · ${tr(context, 'up to ${g.max}', 'حتى ${g.max}')}', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final o in g.options)
                FilterChip(
                  showCheckmark: !g.isVariant,
                  selected: _picked[g.id]!.contains(o.id),
                  label: Text(o.price > 0 && p.price > 0
                      ? '${o.name}  +${Money.format(o.price, locale: lang)}'
                      : o.price > 0 ? '${o.name}  ${Money.format(o.price, locale: lang)}' : o.name),
                  onSelected: g.isVariant && !_inStock(g.id, o.id) && !_picked[g.id]!.contains(o.id)
                      ? null
                      : (on) => setState(() {
                            final set = _picked[g.id]!;
                            if (g.isVariant) {
                              set..clear()..add(o.id);
                            } else if (on && set.length < g.max) {
                              set.add(o.id);
                            } else if (!on) {
                              set.remove(o.id);
                            }
                          }),
                ),
            ]),
          ],
          if (left != null && !widget.forCustomer) ...[
            const SizedBox(height: 8),
            Text(
              p.isWeighed
                  ? tr(context, 'In stock: ${qtyLabel(p.stockFor('')!, 'KG')}', 'في المخزن: ${qtyLabel(p.stockFor('')!, 'KG')}')
                  : left == 0 ? tr(context, 'Out of stock', 'نفد من المخزن') : tr(context, 'In stock: $left', 'في المخزن: $left'),
              style: TextStyle(color: left == 0 ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ],
          if (p.needsPrescription && !widget.forCustomer) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _rx, maxLength: 120, onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: tr(context, 'Prescription number or doctor', 'رقم الروشتة أو اسم الطبيب'), isDense: true,
                prefixIcon: const Icon(Icons.description_outlined),
              ),
            ),
          ],
          const SizedBox(height: 8),
          if (!p.isService)
            TextField(
              controller: _note, maxLength: 200,
              decoration: InputDecoration(
                labelText: widget.forCustomer
                    ? tr(context, 'Special request', 'طلب خاص')
                    : p.station == 'NONE' ? tr(context, 'Note', 'ملاحظة') : tr(context, 'Note for the kitchen', 'ملاحظة للمطبخ'),
                isDense: true,
              ),
            ),
          Row(children: [
            if (p.isWeighed)
              SizedBox(
                width: 150,
                child: TextField(
                  controller: _kg, autofocus: widget.grams == null && !widget.forCustomer,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true), onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(labelText: tr(context, 'Weight', 'الوزن'), suffixText: tr(context, 'kg', 'كجم'), isDense: true),
                ),
              )
            else ...[
              IconButton.outlined(onPressed: _qty > 1 ? () => setState(() => _qty--) : null, icon: const Icon(Icons.remove), tooltip: tr(context, 'Less', 'أقل')),
              Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Text('$_qty', style: Theme.of(context).textTheme.headlineSmall)),
              IconButton.outlined(onPressed: () => setState(() => _qty++), icon: const Icon(Icons.add), tooltip: tr(context, 'More', 'أكثر')),
            ],
            const SizedBox(width: 16),
            Expanded(
              child: FilledButton(
                onPressed: _valid
                    ? () => Navigator.pop(context, DraftLine(
                          id: const Uuid().v4(), productId: p.id, name: priced.label, unitPrice: priced.unitPrice, qty: _amount, options: _chosen,
                          optionLabels: [for (final s in priced.snapshot) if (s['variant'] != true) s['name'] as String],
                          note: _note.text.trim().isEmpty ? null : _note.text.trim(), station: p.station, unit: p.unit,
                          rx: _rx.text.trim().isEmpty ? null : _rx.text.trim(),
                        ))
                    : null,
                child: Text('${tr(context, 'Add', 'أضف')}  ${Money.format(lineTotal, locale: lang)}'),
              ),
            ),
          ]),
        ]),
      ),
    );
  }
}
