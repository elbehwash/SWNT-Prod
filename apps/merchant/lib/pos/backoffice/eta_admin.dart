import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import 'backoffice.dart';

/// ETA e-receipts: the business's tax registration and the POS it registered on ETA's portal. Once switched on, every
/// paid sale and every refund is sent to the Egyptian Tax Authority in the background, and the receipt shows ETA's QR.
class EtaAdmin extends StatelessWidget {
  const EtaAdmin({super.key, required this.pos});
  final PosClient pos;

  @override
  Widget build(BuildContext context) => Loader<(Map<String, dynamic>, List<Map<String, dynamic>>)>(
        load: () async => (
          (await pos.api.get('/v1/merchant/eta') as Map).cast<String, dynamic>(),
          (await pos.api.get('/v1/merchant/eta/receipts?limit=30') as List).cast<Map<String, dynamic>>(),
        ),
        builder: (context, data, reload) {
          final profile = (data.$1['profile'] as Map?)?.cast<String, dynamic>();
          final counts = ((data.$1['counts'] as Map?) ?? {}).cast<String, dynamic>();
          return OfficePage(maxWidth: 820, children: [
            SectionTitle(tr(context, 'ETA e-receipts', 'الإيصال الإلكتروني'),
                trailing: FilledButton.icon(
                    icon: const Icon(Icons.edit_outlined),
                    label: Text(profile == null ? tr(context, 'Set up', 'إعداد') : tr(context, 'Edit', 'تعديل')),
                    onPressed: () async {
                      if (await _edit(context, profile) == true) reload();
                    })),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(tr(context,
                  "Register this POS on ETA's e-receipt portal first, then enter its details here. Each paid sale and refund is then sent to the Tax Authority automatically; the till never waits for ETA.",
                  'سجّل نقطة البيع على بوابة الإيصال الإلكتروني لمصلحة الضرائب أولًا ثم أدخل بياناتها هنا. بعدها يُرسل كل بيع مدفوع وكل مرتجع تلقائيًا ولا تنتظر الكاشير رد المصلحة.'),
                  style: Theme.of(context).textTheme.bodySmall),
            ),
            if (profile != null)
              ListTile(
                leading: Icon(profile['enabled'] == true ? Icons.verified_outlined : Icons.pause_circle_outline,
                    color: profile['enabled'] == true ? Colors.green.shade700 : Theme.of(context).disabledColor),
                title: Text('${profile['tradeName']} · RIN ${profile['rin']}'),
                subtitle: Text([
                  profile['enabled'] == true ? tr(context, 'Sending receipts', 'يتم الإرسال') : tr(context, 'Switched off', 'متوقف'),
                  'POS ${profile['deviceSerial']}',
                  tr(context, 'activity ${profile['activityCode']}', 'النشاط ${profile['activityCode']}'),
                ].join(' · ')),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Wrap(spacing: 8, runSpacing: 8, children: [
                for (final s in const ['SUBMITTED', 'QUEUED', 'BUILT', 'INVALID', 'SKIPPED'])
                  if ((counts[s] as int? ?? 0) > 0) Chip(label: Text('${etaStatusName(context, s)}: ${counts[s]}')),
              ]),
            ),
            for (final r in data.$2)
              ListTile(
                dense: true,
                leading: Icon(r['kind'] == 'RETURN' ? Icons.undo : Icons.receipt_long_outlined),
                title: Text('${r['kind'] == 'RETURN' ? tr(context, 'Return', 'مرتجع') : tr(context, 'Sale', 'بيع')} ${r['receiptNumber']}'
                    '${r['total'] == null ? '' : ' · EGP ${(r['total'] as num).toStringAsFixed(2)}'}'),
                subtitle: Text([
                  etaStatusName(context, r['status'] as String),
                  if (r['issuedAt'] != null) DateFormat('d MMM HH:mm').format(DateTime.parse(r['issuedAt'] as String).toLocal()),
                  if (r['error'] != null) '${r['error']}',
                ].join(' · '), maxLines: 2, overflow: TextOverflow.ellipsis),
              ),
          ]);
        },
      );

  Future<bool?> _edit(BuildContext context, Map<String, dynamic>? p) {
    TextEditingController c(String k, [String d = '']) => TextEditingController(text: p?[k]?.toString() ?? d);
    final f = {
      'rin': c('rin'), 'tradeName': c('tradeName', pos.merchant?['name'] as String? ?? ''), 'branchCode': c('branchCode', '0'),
      'governate': c('governate'), 'regionCity': c('regionCity'), 'street': c('street'), 'buildingNumber': c('buildingNumber'),
      'activityCode': c('activityCode'), 'deviceSerial': c('deviceSerial'), 'osVersion': c('osVersion', 'Android'),
      'defaultItemCode': c('defaultItemCode'), 'clientId': c('clientId'),
    };
    final secret = TextEditingController();
    final psk = TextEditingController();
    bool enabled = p?['enabled'] as bool? ?? false;
    String itemType = p?['itemType'] as String? ?? 'EGS';
    String? error;
    Widget field(BuildContext ctx, String k, String en, String ar, {TextInputType? kb}) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: TextField(controller: f[k], keyboardType: kb, decoration: InputDecoration(labelText: tr(ctx, en, ar))),
        );
    return showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr(ctx, 'ETA e-receipts', 'الإيصال الإلكتروني')),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: enabled,
                  onChanged: (v) => set(() => enabled = v),
                  title: Text(tr(ctx, 'Send every sale and refund to ETA', 'إرسال كل بيع ومرتجع للمصلحة')),
                ),
                field(ctx, 'rin', 'Tax registration number (9 digits)', 'رقم التسجيل الضريبي (9 أرقام)', kb: TextInputType.number),
                field(ctx, 'tradeName', 'Trade name', 'الاسم التجاري'),
                field(ctx, 'activityCode', 'Activity code (4 digits)', 'كود النشاط (4 أرقام)', kb: TextInputType.number),
                field(ctx, 'branchCode', 'Branch code', 'كود الفرع'),
                field(ctx, 'governate', 'Governorate', 'المحافظة'),
                field(ctx, 'regionCity', 'City or district', 'المدينة أو الحي'),
                field(ctx, 'street', 'Street', 'الشارع'),
                field(ctx, 'buildingNumber', 'Building number', 'رقم المبنى'),
                const Divider(),
                field(ctx, 'deviceSerial', 'POS serial (as registered on ETA)', 'السيريال المسجل لنقطة البيع'),
                field(ctx, 'osVersion', 'POS operating system', 'نظام تشغيل نقطة البيع'),
                field(ctx, 'clientId', 'Client ID', 'Client ID'),
                TextField(controller: secret, obscureText: true, decoration: InputDecoration(
                    labelText: 'Client secret', helperText: p?['hasClientSecret'] == true ? tr(ctx, 'Saved. Leave empty to keep it', 'محفوظ. اتركه فارغًا للإبقاء عليه') : null)),
                const SizedBox(height: 8),
                TextField(controller: psk, obscureText: true, decoration: InputDecoration(
                    labelText: tr(ctx, 'POS pre-shared key', 'المفتاح المشترك لنقطة البيع'),
                    helperText: p?['hasPreSharedKey'] == true ? tr(ctx, 'Saved. Leave empty to keep it', 'محفوظ. اتركه فارغًا للإبقاء عليه') : null)),
                const Divider(),
                DropdownButtonFormField<String>(
                  initialValue: itemType,
                  decoration: InputDecoration(labelText: tr(ctx, 'Item coding', 'نظام ترميز الأصناف')),
                  items: const [DropdownMenuItem(value: 'EGS', child: Text('EGS')), DropdownMenuItem(value: 'GS1', child: Text('GS1'))],
                  onChanged: (v) => set(() => itemType = v ?? 'EGS'),
                ),
                const SizedBox(height: 8),
                field(ctx, 'defaultItemCode', 'Item code for products without their own (e.g. EG-123456789-1001)', 'كود الصنف الافتراضي (مثال EG-123456789-1001)'),
                if (error != null) Text(error!, style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
            FilledButton(
              onPressed: () async {
                try {
                  await pos.api.put('/v1/merchant/eta', {
                    for (final e in f.entries) e.key: e.value.text.trim(),
                    'enabled': enabled,
                    'itemType': itemType,
                    if (secret.text.isNotEmpty) 'clientSecret': secret.text,
                    if (psk.text.isNotEmpty) 'preSharedKey': psk.text,
                  });
                  if (ctx.mounted) Navigator.pop(ctx, true);
                } on ApiException catch (e) {
                  set(() => error = e.message);
                }
              },
              child: Text(tr(ctx, 'Save', 'حفظ')),
            ),
          ],
        ),
      ),
    );
  }
}

String etaStatusName(BuildContext c, String s) => switch (s) {
      'QUEUED' || 'BUILT' => tr(c, 'Waiting to send', 'في انتظار الإرسال'),
      'SUBMITTED' => tr(c, 'Sent to ETA', 'أُرسل للمصلحة'),
      'VALID' => tr(c, 'Valid', 'صالح'),
      'INVALID' => tr(c, 'Rejected by ETA', 'رفضته المصلحة'),
      'SKIPPED' => tr(c, 'Not sent', 'لم يُرسل'),
      _ => s,
    };
