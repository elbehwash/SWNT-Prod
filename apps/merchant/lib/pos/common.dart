import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';
import 'package:uuid/uuid.dart';

/// SWNTQ point-of-sale look, from the logo: charcoal and steel with the orange "W" as the accent.
class PosColors {
  /// Buttons and positive figures: the logo's orange, deepened so white text on it stays readable.
  static const brand = SwntqBrand.orangeDeep;
  /// The side rail and lock screen: the logo's charcoal.
  static const brandDark = SwntqBrand.charcoal;
  /// Highlights (selected section, unsent items, new app orders): the logo's orange, with charcoal text.
  static const amber = SwntqBrand.orange;
  static const free = SwntqBrand.silver;
  static const busy = Color(0xFFFFE3CF);
  static const ready = Color(0xFFD7F0FF);
  static const danger = Color(0xFFB3261E);
}

String newId() => const Uuid().v4();

String egp(BuildContext context, int piastres) => Money.format(piastres, locale: S.of(context).lang);

bool isWide(BuildContext context) => MediaQuery.sizeOf(context).width >= 900;

void toast(BuildContext context, String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

/// Runs [action]; when the server answers that a manager must approve, asks a manager for their PIN and runs it
/// again with the approval. Returns the result, or null if cancelled or failed (the error is shown).
Future<T?> withApproval<T>(BuildContext context, PosClient pos, Future<T> Function(Map<String, dynamic>? approval) action) async {
  try {
    return await action(null);
  } on ApiException catch (e) {
    if (e.code != 'approval_required' && e.code != 'role_required') {
      if (context.mounted) showError(context, e);
      return null;
    }
    if (!context.mounted) return null;
    final approval = await askApproval(context, pos, e.message);
    if (approval == null) return null;
    try {
      return await action(approval);
    } catch (e2) {
      if (context.mounted) showError(context, e2);
      return null;
    }
  } catch (e) {
    if (context.mounted) showError(context, e);
    return null;
  }
}

/// A manager picks their name and types their PIN on this device.
Future<Map<String, dynamic>?> askApproval(BuildContext context, PosClient pos, String reason) async {
  final staff = (await pos.api.get('/v1/pos/staff') as List).cast<Map<String, dynamic>>()
      .where((s) => (s['role'] == 'MANAGER' || s['role'] == 'OWNER') && s['active'] == true && s['hasPin'] == true)
      .toList();
  if (!context.mounted) return null;
  if (staff.isEmpty) {
    toast(context, tr(context, 'No manager has a POS PIN yet. Set one in Back office > Staff.', 'لا يوجد مدير له رقم سري. أضفه من الإدارة > الموظفون.'));
    return null;
  }
  Map<String, dynamic> chosen = staff.first;
  final pin = TextEditingController();
  return showDialog<Map<String, dynamic>>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => AlertDialog(
        icon: const Icon(Icons.verified_user_outlined),
        title: Text(tr(ctx, 'Manager approval', 'موافقة المدير')),
        content: SizedBox(
          width: 360,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(reason),
            const SizedBox(height: 16),
            DropdownButtonFormField<Map<String, dynamic>>(
              initialValue: chosen,
              items: [for (final s in staff) DropdownMenuItem(value: s, child: Text('${s['name']} · ${roleName(ctx, s['role'] as String)}'))],
              onChanged: (v) => set(() => chosen = v!),
              decoration: InputDecoration(labelText: tr(ctx, 'Manager', 'المدير')),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: pin,
              autofocus: true,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              decoration: InputDecoration(labelText: tr(ctx, 'Manager PIN', 'الرقم السري للمدير')),
              onSubmitted: (_) => Navigator.pop(ctx, {'staffId': chosen['id'], 'pin': pin.text}),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
            onPressed: () => Navigator.pop(ctx, {'staffId': chosen['id'], 'pin': pin.text}),
            child: Text(tr(ctx, 'Approve', 'موافقة')),
          ),
        ],
      ),
    ),
  );
}

String roleName(BuildContext c, String role) => switch (role) {
      'OWNER' => tr(c, 'Owner', 'المالك'),
      'MANAGER' => tr(c, 'Manager', 'مدير'),
      'CASHIER' => tr(c, 'Cashier', 'كاشير'),
      'WAITER' => tr(c, 'Waiter', 'ويتر'),
      'KITCHEN' => tr(c, 'Kitchen', 'المطبخ'),
      _ => role,
    };

String statusName(BuildContext c, String s) => switch (s) {
      'DRAFT' => tr(c, 'Taking order', 'جاري الطلب'),
      'PLACED' => tr(c, 'Awaiting payment', 'في انتظار الدفع'),
      'SUBMITTED' => tr(c, 'New, accept it', 'جديد، اقبله'),
      'OPEN' => tr(c, 'In progress', 'قيد التنفيذ'),
      'PAID' => tr(c, 'Paid', 'مدفوع'),
      'REJECTED' => tr(c, 'Rejected', 'مرفوض'),
      'EXPIRED' => tr(c, 'Expired', 'انتهت المهلة'),
      'CANCELLED' => tr(c, 'Cancelled', 'ملغي'),
      'NEW' => tr(c, 'New', 'جديد'),
      'PREPARING' => tr(c, 'Preparing', 'يُحضَّر'),
      'READY' => tr(c, 'Ready', 'جاهز'),
      'DONE' => tr(c, 'Served', 'تم التقديم'),
      _ => s,
    };

/// Amount entry for cash: big digits, quick notes (EGP 50, 100, 200...).
class AmountField extends StatelessWidget {
  const AmountField({super.key, required this.controller, required this.label, this.onChanged, this.autofocus = false});
  final TextEditingController controller;
  final String label;
  final ValueChanged<String>? onChanged;
  final bool autofocus;
  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        autofocus: autofocus,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        style: Theme.of(context).textTheme.headlineSmall,
        decoration: InputDecoration(labelText: label, prefixText: 'EGP '),
        onChanged: onChanged,
      );
}

/// A section title with an optional trailing action.
class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key, this.trailing});
  final String text;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Row(children: [
          Expanded(child: Text(text, style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600))),
          if (trailing != null) compactButtons(context, trailing!),
        ]),
      );
}

class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.text, this.action});
  final IconData icon;
  final String text;
  final Widget? action;
  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 56, color: Theme.of(context).colorScheme.outline),
            const SizedBox(height: 12),
            Text(text, textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodyLarge),
            if (action != null) ...[const SizedBox(height: 16), action!],
          ]),
        ),
      );
}

int? parseEgp(String s) => Money.parse(s);

/// The app theme makes filled buttons full width (good on phone forms). Inside a row they must size to their label.
Widget compactButtons(BuildContext context, Widget child) => Theme(
      data: Theme.of(context).copyWith(
        filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(minimumSize: const Size(64, 44))),
      ),
      child: child,
    );

/// "Counter" for shops without tables, "Takeaway" for restaurants.
String serviceName(BuildContext c, PosClient pos, String service) => service == 'DINE_IN'
    ? tr(c, 'Dine in', 'صالة')
    : pos.useTables ? tr(c, 'Takeaway', 'تيك أواي') : tr(c, 'Counter', 'كاونتر');

/// The prep screen: a bar for cafés, a kitchen otherwise.
String prepName(BuildContext c, PosClient pos) => pos.businessType == 'CAFE' ? tr(c, 'Bar', 'البار') : tr(c, 'Kitchen', 'المطبخ');

String businessTypeName(BuildContext c, String t) => switch (t) {
      'RESTAURANT' => tr(c, 'Restaurant', 'مطعم'),
      'CAFE' => tr(c, 'Café', 'كافيه'),
      'GROCERY' => tr(c, 'Grocery', 'بقالة / سوبر ماركت'),
      'PHARMACY' => tr(c, 'Pharmacy', 'صيدلية'),
      'RETAIL' => tr(c, 'Retail shop', 'محل تجزئة'),
      'SERVICES' => tr(c, 'Services (salon, clinic…)', 'خدمات (صالون، عيادة…)'),
      _ => tr(c, 'Other', 'أخرى'),
    };

IconData businessTypeIcon(String t) => switch (t) {
      'RESTAURANT' => Icons.restaurant,
      'CAFE' => Icons.local_cafe_outlined,
      'GROCERY' => Icons.local_grocery_store_outlined,
      'PHARMACY' => Icons.local_pharmacy_outlined,
      'RETAIL' => Icons.checkroom_outlined,
      'SERVICES' => Icons.content_cut,
      _ => Icons.storefront_outlined,
    };

String appointmentStatusName(BuildContext c, String s) => switch (s) {
      'BOOKED' => tr(c, 'Booked', 'محجوز'),
      'ARRIVED' => tr(c, 'Arrived', 'وصل'),
      'DONE' => tr(c, 'Done', 'تم'),
      'CANCELLED' => tr(c, 'Cancelled', 'ملغي'),
      'NO_SHOW' => tr(c, 'No-show', 'لم يحضر'),
      _ => s,
    };

/// Stock in its unit: "1.250 kg" or "12".
String stockText(int qty, String unit) => qtyLabel(qty, unit);
