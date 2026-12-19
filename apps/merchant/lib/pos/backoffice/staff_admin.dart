import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import 'backoffice.dart';

/// Staff with roles and POS PINs. Each person signs in on the register with their PIN, so every sale, void and
/// refund is recorded under their name.
class StaffAdmin extends StatelessWidget {
  const StaffAdmin({super.key, required this.pos});
  final PosClient pos;

  @override
  Widget build(BuildContext context) => Loader<List<Map<String, dynamic>>>(
        load: () async => (await pos.api.get('/v1/pos/staff') as List).cast<Map<String, dynamic>>(),
        builder: (context, staff, reload) => OfficePage(maxWidth: 820, children: [
          SectionTitle(tr(context, 'Staff', 'الموظفون'),
              trailing: FilledButton.icon(icon: const Icon(Icons.person_add_alt), label: Text(tr(context, 'Add', 'إضافة')), onPressed: () => _edit(context, null, reload))),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(tr(context,
                'Cashier: takes orders and payments. Waiter: takes orders. Kitchen: preparation screen only. Manager: approves voids, refunds, large discounts and cash out, and opens the back office.',
                'الكاشير: يأخذ الطلبات والمدفوعات. الويتر: يأخذ الطلبات. المطبخ: شاشة المطبخ فقط. المدير: يوافق على الإلغاء والمرتجع والخصم الكبير وسحب النقدية ويفتح الإدارة.'),
                style: Theme.of(context).textTheme.bodySmall),
          ),
          const SizedBox(height: 8),
          for (final s in staff)
            ListTile(
              leading: CircleAvatar(child: Text((s['name'] as String).characters.first)),
              title: Text('${s['name']}', style: TextStyle(color: s['active'] == true ? null : Theme.of(context).disabledColor)),
              subtitle: Text([
                roleName(context, s['role'] as String),
                if (s['bookable'] == true) tr(context, 'takes appointments', 'يستقبل مواعيد'),
                if (s['hasPin'] != true) tr(context, 'no PIN yet', 'بدون رقم سري'),
                if (s['active'] != true) tr(context, 'inactive', 'موقوف'),
              ].join(' · ')),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _edit(context, s, reload),
            ),
        ]),
      );

  Future<void> _edit(BuildContext context, Map<String, dynamic>? s, VoidCallback reload) async {
    final name = TextEditingController(text: s?['name'] as String? ?? '');
    final pin = TextEditingController();
    String role = s?['role'] as String? ?? 'CASHIER';
    bool active = s?['active'] as bool? ?? true;
    bool bookable = s?['bookable'] as bool? ?? false;
    final owner = role == 'OWNER';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(s == null ? tr(ctx, 'Add staff', 'إضافة موظف') : '${s['name']}'),
          content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              TextField(controller: name, decoration: InputDecoration(labelText: tr(ctx, 'Name', 'الاسم'))),
              const SizedBox(height: 12),
              if (!owner)
                DropdownButtonFormField<String>(
                  initialValue: role,
                  decoration: InputDecoration(labelText: tr(ctx, 'Role', 'الدور')),
                  items: [for (final r in ['CASHIER', 'WAITER', 'KITCHEN', 'MANAGER']) DropdownMenuItem(value: r, child: Text(roleName(ctx, r)))],
                  onChanged: (v) => set(() => role = v!),
                ),
              const SizedBox(height: 12),
              TextField(
                controller: pin,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 6,
                decoration: InputDecoration(
                  labelText: s == null ? tr(ctx, 'PIN (4 to 6 digits)', 'الرقم السري (٤ إلى ٦ أرقام)') : tr(ctx, 'New PIN (leave empty to keep)', 'رقم سري جديد (اتركه فارغاً للإبقاء)'),
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: bookable,
                onChanged: (v) => set(() => bookable = v),
                title: Text(tr(ctx, 'Takes appointments', 'يستقبل مواعيد')),
                subtitle: Text(tr(ctx, 'Shown in the calendar and in app booking. A PIN is optional then.', 'يظهر في التقويم والحجز من التطبيق. الرقم السري اختياري حينها.')),
              ),
              if (s != null && !owner)
                SwitchListTile(contentPadding: EdgeInsets.zero, value: active, onChanged: (v) => set(() => active = v), title: Text(tr(ctx, 'Active', 'نشط'))),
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
    final body = {
      'name': name.text.trim(),
      if (!owner) 'role': role,
      if (pin.text.isNotEmpty) 'pin': pin.text,
      if (s != null) 'active': active,
      'bookable': bookable,
    };
    await withApproval(context, pos, (_) async {
      if (s == null) {
        await pos.api.post('/v1/pos/staff', body);
      } else {
        await pos.api.put('/v1/pos/staff/${s['id']}', body);
      }
      reload();
      return true;
    });
  }
}
