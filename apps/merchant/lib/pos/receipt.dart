import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';

/// A till receipt: receipt number (gapless per shop), date, table, items, discount, service, VAT, payments, change and
/// any refunds with their credit note numbers. Printing to a receipt printer comes in a later phase.
class Receipt extends StatelessWidget {
  const Receipt({super.key, required this.order, required this.merchantName, required this.settings});
  final Map<String, dynamic> order;
  final String merchantName;
  final Map<String, dynamic> settings;

  @override
  Widget build(BuildContext context) {
    const mono = TextStyle(fontFamily: 'monospace', fontSize: 13, color: Colors.black87, height: 1.35);
    final bold = mono.copyWith(fontWeight: FontWeight.w700);
    final lines = (order['lines'] as List? ?? []).cast<Map>().where((l) => l['voided'] != true);
    final payments = (order['payments'] as List? ?? []).cast<Map>();
    final refunds = (order['refunds'] as List? ?? []).cast<Map>();
    final at = DateTime.tryParse(order['paidAt'] as String? ?? order['createdAt'] as String? ?? '')?.toLocal();
    Widget row(String a, String b, [TextStyle? s]) => Row(children: [Expanded(child: Text(a, style: s ?? mono)), Text(b, style: s ?? mono)]);
    String m(int v) => (v / 100).toStringAsFixed(2);
    return Container(
      width: 320,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, border: Border.all(color: Colors.black12), borderRadius: BorderRadius.circular(6),
          boxShadow: const [BoxShadow(color: Colors.black12, blurRadius: 8)]),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(merchantName, textAlign: TextAlign.center, style: bold.copyWith(fontSize: 16)),
        if (settings['receiptHeader'] != null) Text(settings['receiptHeader'] as String, textAlign: TextAlign.center, style: mono),
        if (settings['taxRegistrationNo'] != null) Text('Tax reg. ${settings['taxRegistrationNo']}', textAlign: TextAlign.center, style: mono),
        const SizedBox(height: 6),
        row('Receipt', order['receiptNo'] == null ? 'pending' : '#${order['receiptNo'].toString().padLeft(6, '0')}', bold),
        row('Order', '#${order['number']}'),
        if (order['tableName'] != null) row('Table', '${order['tableName']}'),
        if (at != null) row('Date', DateFormat('yyyy-MM-dd HH:mm').format(at)),
        if (order['staffName'] != null) row('Served by', '${order['staffName']}'),
        const Divider(color: Colors.black26),
        for (final l in lines) ...[
          if (l['unit'] == 'KG') ...[
            row('${l['name']}', m(l['total'] as int)),
            Text('   ${qtyLabel(l['qty'] as int, 'KG')} @ ${m(l['unitPrice'] as int)}/kg', style: mono.copyWith(color: Colors.black54)),
          ] else
            row('${l['qty']} x ${l['name']}', m(l['total'] as int)),
          if (l['rxRef'] != null) Text('   Rx: ${l['rxRef']}', style: mono.copyWith(color: Colors.black54)),
          for (final o in (l['options'] as List? ?? []).cast<Map>())
            if (o['variant'] != true) Text('   + ${o['name']}', style: mono.copyWith(color: Colors.black54)),
        ],
        const Divider(color: Colors.black26),
        row('Subtotal', m(order['subtotal'] as int? ?? 0)),
        if ((order['discount'] as int? ?? 0) > 0) row('Discount', '-${m(order['discount'] as int)}'),
        if ((order['serviceCharge'] as int? ?? 0) > 0) row('Service', m(order['serviceCharge'] as int)),
        row(settings['pricesIncludeTax'] == false ? 'VAT ${(settings['taxBps'] as int? ?? 1400) / 100}%' : 'Incl. VAT ${(settings['taxBps'] as int? ?? 1400) / 100}%',
            m(order['tax'] as int? ?? 0)),
        row('TOTAL EGP', m(order['total'] as int? ?? 0), bold.copyWith(fontSize: 15)),
        const SizedBox(height: 4),
        for (final p in payments) ...[
          row(switch (p['method']) { 'CASH' => 'Cash', 'CREDIT' => 'Store credit', _ => 'SWNTQ' }, m(p['tendered'] as int? ?? p['amount'] as int)),
          if ((p['change'] as int? ?? 0) > 0) row('Change', m(p['change'] as int)),
        ],
        for (final r in refunds) ...[
          row('Refund CN#${r['creditNoteNo']} (${switch (r['method']) { 'CASH' => 'cash', 'CREDIT' => 'store credit', _ => 'SWNTQ' }})', '-${m(r['amount'] as int)}'),
          if (r['creditCode'] != null) row('  Store credit code', '${r['creditCode']}', bold),
        ],
        if (order['eReceipt'] is Map) ...[
          const Divider(color: Colors.black26),
          ..._eReceipt((order['eReceipt'] as Map).cast<String, dynamic>(), mono, bold),
        ],
        const SizedBox(height: 8),
        Text(settings['receiptFooter'] as String? ?? 'Thank you · شكرًا لزيارتكم', textAlign: TextAlign.center, style: mono),
        Text('Paid with SWNTQ · سونتك', textAlign: TextAlign.center, style: mono.copyWith(color: PosColors.brand)),
      ]),
    );
  }
}

/// ETA's part of the slip: the receipt's UUID and the QR anyone can scan to check it on the Tax Authority's portal.
List<Widget> _eReceipt(Map<String, dynamic> e, TextStyle mono, TextStyle bold) {
  final uuid = e['uuid'] as String?;
  final url = e['shareUrl'] as String?;
  return [
    Text('ETA e-receipt · إيصال إلكتروني', textAlign: TextAlign.center, style: bold),
    if (uuid == null)
      Text(switch (e['status']) { 'SKIPPED' => 'Not sent to ETA', 'INVALID' => 'Rejected by ETA', _ => 'Sending to ETA…' },
          textAlign: TextAlign.center, style: mono)
    else ...[
      Text(uuid, textAlign: TextAlign.center, style: mono.copyWith(fontSize: 9)),
      if (url != null) Center(child: Padding(padding: const EdgeInsets.only(top: 6), child: QrImageView(data: url, size: 120))),
    ],
  ];
}

/// Opens a receipt in a dialog.
Future<void> showReceipt(BuildContext context, PosClient pos, Map<String, dynamic> order) => showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Receipt(order: order, merchantName: pos.merchant?['name'] as String? ?? '', settings: pos.settings),
            const SizedBox(height: 12),
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Close', 'إغلاق'))),
          ]),
        ),
      ),
    );

String egpOf(BuildContext c, int v) => Money.format(v, locale: S.of(c).lang);
