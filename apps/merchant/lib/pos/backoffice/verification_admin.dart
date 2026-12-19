import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import 'backoffice.dart';

/// Business verification: the legal details SWNTQ checks before a shop can take more than the monthly cap.
class VerificationAdmin extends StatelessWidget {
  const VerificationAdmin({super.key, required this.pos});
  final PosClient pos;

  @override
  Widget build(BuildContext context) => Loader<Map<String, dynamic>>(
        load: () async => (await pos.api.get('/v1/merchant/verification') as Map).cast<String, dynamic>(),
        builder: (context, v, reload) {
          final status = v['status'] as String? ?? 'UNVERIFIED';
          final cap = v['monthlyCap'] as num?;
          final volume = (v['monthVolume'] as num? ?? 0);
          final scheme = Theme.of(context).colorScheme;
          final (icon, color, title) = switch (status) {
            'APPROVED' => (Icons.verified, Colors.green.shade700, tr(context, 'Verified', 'تم التحقق')),
            'SUBMITTED' => (Icons.hourglass_top, Colors.orange.shade800, tr(context, 'Waiting for SWNTQ to check', 'في انتظار مراجعة سونتك')),
            'REJECTED' => (Icons.error_outline, scheme.error, tr(context, 'Needs changes', 'مطلوب تعديل')),
            _ => (Icons.shield_outlined, scheme.primary, tr(context, 'Not verified yet', 'لم يتم التحقق بعد')),
          };
          return OfficePage(maxWidth: 720, children: [
            SectionTitle(tr(context, 'Business verification', 'توثيق النشاط'),
                trailing: status == 'APPROVED'
                    ? null
                    : FilledButton.icon(
                        icon: const Icon(Icons.edit_outlined),
                        label: Text(status == 'UNVERIFIED' ? tr(context, 'Start', 'ابدأ') : tr(context, 'Edit', 'تعديل')),
                        onPressed: () async {
                          if (await _edit(context, v) == true) reload();
                        })),
            ListTile(
              leading: Icon(icon, color: color, size: 32),
              title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(status == 'REJECTED' && v['reviewNote'] != null
                  ? '${v['reviewNote']}'
                  : cap == null
                      ? tr(context, 'No monthly limit on payments.', 'لا يوجد حد شهري للمدفوعات.')
                      : tr(context, 'Until verified, the shop can take up to EGP ${(cap / 100).toStringAsFixed(0)} a month. This month: EGP ${(volume / 100).toStringAsFixed(2)}.',
                          'حتى يتم التوثيق يمكن للمحل استلام حتى ${(cap / 100).toStringAsFixed(0)} جنيه شهريًا. هذا الشهر: ${(volume / 100).toStringAsFixed(2)} جنيه.')),
            ),
            if (cap != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: LinearProgressIndicator(value: (volume / cap).clamp(0, 1).toDouble(), minHeight: 6),
              ),
            if (v['legalName'] != null) ...[
              const Divider(height: 32),
              _row(context, tr(context, 'Legal name', 'الاسم القانوني'), v['legalName']),
              _row(context, tr(context, 'Commercial register', 'السجل التجاري'), v['commercialRegNo']),
              _row(context, tr(context, 'Tax registration', 'التسجيل الضريبي'), v['taxRegNo']),
              _row(context, tr(context, 'Owner', 'المالك'), '${v['ownerName']} · ID ****${v['ownerNationalIdLast4']}'),
              _row(context, tr(context, 'Address', 'العنوان'), '${v['address']}, ${v['governorate']}'),
            ],
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(tr(context,
                  'Have the commercial register extract, the tax card and the owner\'s national ID ready: SWNTQ may ask for copies.',
                  'جهّز مستخرج السجل التجاري والبطاقة الضريبية وبطاقة الرقم القومي للمالك: قد تطلب سونتك صورًا منها.'),
                  style: Theme.of(context).textTheme.bodySmall),
            ),
          ]);
        },
      );

  Widget _row(BuildContext context, String label, Object? value) => ListTile(
        dense: true,
        title: Text(label, style: Theme.of(context).textTheme.bodySmall),
        subtitle: Text('${value ?? ''}', style: Theme.of(context).textTheme.bodyLarge),
      );

  Future<bool?> _edit(BuildContext context, Map<String, dynamic> v) async {
    final governorates = (await pos.api.get('/v1/merchant/verification/governorates') as List).cast<String>();
    if (!context.mounted) return null;
    TextEditingController c(String k, [String d = '']) => TextEditingController(text: v[k]?.toString() ?? d);
    final f = {
      'legalName': c('legalName', pos.merchant?['name'] as String? ?? ''), 'commercialRegNo': c('commercialRegNo'),
      'taxRegNo': c('taxRegNo'), 'ownerName': c('ownerName'), 'address': c('address'),
    };
    final nid = TextEditingController();
    String? governorate = v['governorate'] as String?;
    String? error;
    Widget field(BuildContext ctx, String k, String en, String ar, {TextInputType? kb}) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: TextField(controller: f[k], keyboardType: kb, decoration: InputDecoration(labelText: tr(ctx, en, ar))),
        );
    return showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr(ctx, 'Business verification', 'توثيق النشاط')),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                field(ctx, 'legalName', 'Legal name (as on the commercial register)', 'الاسم القانوني (كما في السجل التجاري)'),
                field(ctx, 'commercialRegNo', 'Commercial register number', 'رقم السجل التجاري', kb: TextInputType.number),
                field(ctx, 'taxRegNo', 'Tax registration number (9 digits)', 'رقم التسجيل الضريبي (9 أرقام)', kb: TextInputType.number),
                field(ctx, 'ownerName', "Owner's full name", 'اسم المالك بالكامل'),
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextField(controller: nid, keyboardType: TextInputType.number, maxLength: 14,
                      decoration: InputDecoration(labelText: tr(ctx, "Owner's national ID (14 digits)", 'الرقم القومي للمالك (14 رقم)'))),
                ),
                DropdownButtonFormField<String>(
                  initialValue: governorate,
                  decoration: InputDecoration(labelText: tr(ctx, 'Governorate', 'المحافظة')),
                  items: [for (final g in governorates) DropdownMenuItem(value: g, child: Text(g))],
                  onChanged: (g) => set(() => governorate = g),
                ),
                const SizedBox(height: 8),
                field(ctx, 'address', 'Business address', 'عنوان النشاط'),
                if (error != null) Text(error!, style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
            FilledButton(
              onPressed: () async {
                try {
                  await pos.api.put('/v1/merchant/verification', {
                    for (final e in f.entries) e.key: e.value.text.trim(),
                    'ownerNationalId': nid.text.trim(),
                    'governorate': governorate ?? '',
                  });
                  if (ctx.mounted) Navigator.pop(ctx, true);
                } on ApiException catch (e) {
                  set(() => error = e.message);
                }
              },
              child: Text(tr(ctx, 'Send for review', 'إرسال للمراجعة')),
            ),
          ],
        ),
      ),
    );
  }
}
