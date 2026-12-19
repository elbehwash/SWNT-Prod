import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import 'backoffice.dart';

/// Payment links: ask a customer to pay a set amount from far away (delivery, deposit, invoice). The merchant shares the
/// link by WhatsApp or SMS; the customer opens it in the SWNTQ app and pays from their Egypt Post account. Each link is
/// paid once and expires.
class LinksAdmin extends StatelessWidget {
  const LinksAdmin({super.key, required this.pos});
  final PosClient pos;

  @override
  Widget build(BuildContext context) => Loader<List<Map<String, dynamic>>>(
        load: () async => (await pos.api.get('/v1/merchant/payment-links') as List).cast<Map<String, dynamic>>(),
        builder: (context, links, reload) => OfficePage(maxWidth: 820, children: [
          SectionTitle(tr(context, 'Payment links', 'روابط الدفع'),
              trailing: FilledButton.icon(
                  icon: const Icon(Icons.add_link), label: Text(tr(context, 'New link', 'رابط جديد')), onPressed: () => _create(context, reload))),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(tr(context,
                'Send a link by WhatsApp or SMS for delivery orders, deposits or invoices. The customer pays in the SWNTQ app from their Egypt Post account. Each link is paid once.',
                'أرسل رابطًا عبر واتساب أو رسالة لطلبات التوصيل أو العربون أو الفواتير. يدفع العميل من تطبيق سونتك من حسابه في البريد المصري. كل رابط يُدفع مرة واحدة.'),
                style: Theme.of(context).textTheme.bodySmall),
          ),
          const SizedBox(height: 8),
          if (links.isEmpty)
            EmptyState(icon: Icons.link, text: tr(context, 'No payment links yet', 'لا توجد روابط دفع بعد'))
          else
            for (final l in links)
              ListTile(
                leading: Icon(_icon(l['status'] as String), color: _color(context, l['status'] as String)),
                title: Text('${Money.format(l['amount'] as int, locale: S.of(context).lang)}${l['note'] == null ? '' : ' · ${l['note']}'}'),
                subtitle: Text([
                  linkStatusName(context, l['status'] as String),
                  if (l['payerName'] != null) '${l['payerName']}',
                  if (l['customerPhone'] != null) '${l['customerPhone']}',
                  l['status'] == 'CREATED'
                      ? tr(context, 'expires ${_d(l['expiresAt'])}', 'ينتهي ${_d(l['expiresAt'])}')
                      : _d(l['paidAt'] ?? l['createdAt']),
                ].join(' · ')),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _open(context, l, reload),
              ),
        ]),
      );

  static String _d(Object? iso) {
    final t = DateTime.tryParse(iso as String? ?? '')?.toLocal();
    return t == null ? '' : DateFormat('d MMM HH:mm').format(t);
  }

  static IconData _icon(String s) => switch (s) {
        'PAID' => Icons.check_circle,
        'CREATED' => Icons.schedule_send_outlined,
        _ => Icons.link_off,
      };

  static Color _color(BuildContext c, String s) => switch (s) {
        'PAID' => Colors.green.shade700,
        'CREATED' => PosColors.brand,
        _ => Theme.of(c).disabledColor,
      };

  Future<void> _create(BuildContext context, VoidCallback reload) async {
    final amount = TextEditingController();
    final note = TextEditingController();
    final phone = TextEditingController();
    int hours = 72;
    String? error;
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr(ctx, 'New payment link', 'رابط دفع جديد')),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              AmountField(controller: amount, label: tr(ctx, 'Amount', 'المبلغ'), autofocus: true),
              const SizedBox(height: 12),
              TextField(controller: note, maxLength: 140, decoration: InputDecoration(labelText: tr(ctx, 'What it is for (optional)', 'الغرض (اختياري)'))),
              TextField(controller: phone, keyboardType: TextInputType.phone,
                  decoration: InputDecoration(labelText: tr(ctx, "Customer's mobile (optional)", 'موبايل العميل (اختياري)'))),
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                initialValue: hours,
                decoration: InputDecoration(labelText: tr(ctx, 'Valid for', 'صالح لمدة')),
                items: [
                  for (final h in const [1, 24, 72, 168, 720])
                    DropdownMenuItem(value: h, child: Text(h < 24 ? tr(ctx, '1 hour', 'ساعة') : tr(ctx, '${h ~/ 24} days', '${h ~/ 24} يوم'))),
                ],
                onChanged: (v) => set(() => hours = v ?? 72),
              ),
              if (error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(error!, style: TextStyle(color: Theme.of(ctx).colorScheme.error))),
            ])),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Cancel', 'إلغاء'))),
            FilledButton(
              onPressed: () async {
                final a = Money.parse(amount.text);
                if (a == null || a <= 0) return set(() => error = tr(ctx, 'Enter the amount', 'أدخل المبلغ'));
                try {
                  final r = await pos.api.post('/v1/merchant/payment-links', {
                    'amount': a,
                    if (note.text.trim().isNotEmpty) 'note': note.text.trim(),
                    if (phone.text.trim().isNotEmpty) 'customerPhone': phone.text.trim(),
                    'expiresInHours': hours,
                  });
                  if (ctx.mounted) Navigator.pop(ctx, (r as Map).cast<String, dynamic>());
                } on ApiException catch (e) {
                  set(() => error = e.message);
                }
              },
              child: Text(tr(ctx, 'Create', 'إنشاء')),
            ),
          ],
        ),
      ),
    );
    reload();
    if (created != null && context.mounted) await _open(context, created, reload);
  }

  Future<void> _open(BuildContext context, Map<String, dynamic> l, VoidCallback reload) => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(Money.format(l['amount'] as int, locale: S.of(ctx).lang)),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (l['note'] != null) Text('${l['note']}', textAlign: TextAlign.center),
              const SizedBox(height: 8),
              if (l['status'] == 'CREATED')
                Container(color: Colors.white, padding: const EdgeInsets.all(8), child: QrImageView(data: l['url'] as String, size: 200)),
              SelectableText(l['url'] as String, textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.bodySmall),
              const SizedBox(height: 8),
              Text(linkStatusName(ctx, l['status'] as String), style: TextStyle(color: _color(ctx, l['status'] as String), fontWeight: FontWeight.w600)),
              if (l['payerName'] != null) Text(tr(ctx, 'Paid by ${l['payerName']}', 'دفعه ${l['payerName']}')),
            ])),
          ),
          actions: [
            if (l['status'] == 'CREATED')
              TextButton(
                onPressed: () async {
                  await pos.api.delete('/v1/merchant/payment-links/${l['id']}');
                  if (ctx.mounted) Navigator.pop(ctx);
                  reload();
                },
                child: Text(tr(ctx, 'Cancel link', 'إلغاء الرابط')),
              ),
            if (l['status'] == 'CREATED')
              FilledButton.icon(
                icon: const Icon(Icons.copy),
                label: Text(tr(ctx, 'Copy message', 'نسخ الرسالة')),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: l['shareText'] as String));
                  if (ctx.mounted) {
                    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(tr(ctx, 'Copied. Paste it in WhatsApp or SMS', 'تم النسخ. الصقها في واتساب أو رسالة'))));
                  }
                },
              ),
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Close', 'إغلاق'))),
          ],
        ),
      );
}

String linkStatusName(BuildContext c, String s) => switch (s) {
      'CREATED' => tr(c, 'Waiting for payment', 'في انتظار الدفع'),
      'PAID' => tr(c, 'Paid', 'مدفوع'),
      'EXPIRED' => tr(c, 'Expired', 'منتهي'),
      'CANCELLED' => tr(c, 'Cancelled', 'ملغي'),
      _ => s,
    };
