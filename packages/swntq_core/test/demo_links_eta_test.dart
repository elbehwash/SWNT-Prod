import 'package:flutter_test/flutter_test.dart';
import 'package:swntq_core/swntq_core.dart';

import 'demo_backend_test.dart' show signUp;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('demo payment link: created, opened from the link, paid once from the Egypt Post account', () async {
    final b = DemoBackend(MemoryDemoStorage())..egyptPostTimeout = Duration.zero;
    final shop = await signUp(b, AppRole.merchant, '01012345678', 'Nour');
    await shop.post('/v1/merchant', {'name': 'Pharmacy Nour', 'category': 'PHARMACY'});
    final link = await shop.post('/v1/merchant/payment-links', {'amount': 12550, 'note': 'Order 77'}) as Map<String, dynamic>;
    expect(link['status'], 'CREATED');
    expect(link['url'], startsWith('https://pay.swntq.com/l/'));
    expect(link['shareText'], contains('EGP 125.50'));

    final customer = await signUp(b, AppRole.customer, '01198765432', 'Mona');
    await customer.post('/v1/egypt-post/link', {'nationalId': '29001011234567', 'accountNumber': '1234567890'});
    final payee = await customer.post('/v1/qr/resolve', {'qr': link['url']}) as Map<String, dynamic>;
    expect(payee['amount'], 12550);
    await customer.signedPost('/v1/payments', {'pin': '482915', 'intentId': payee['intentId']});
    final after = await shop.get('/v1/merchant/payment-links/${link['id']}') as Map<String, dynamic>;
    expect(after['status'], 'PAID');
    expect(after['payerName'], 'Mona');
    await expectLater(customer.post('/v1/qr/resolve', {'qr': link['url']}),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'intent_not_payable')));
  });

  test('demo e-receipts: a paid POS order and its refund get ETA receipts once switched on', () async {
    final b = DemoBackend(MemoryDemoStorage())..egyptPostTimeout = Duration.zero;
    final shop = await signUp(b, AppRole.merchant, '01012345678', 'Tarek');
    await shop.post('/v1/merchant', {'name': 'Cafe Riche', 'category': 'CAFE'});
    final pos = PosClient(shop, MemorySecretStore());
    await pos.start();
    await shop.put('/v1/pos/staff/${pos.staff!['id']}', {'pin': '2580'});
    await shop.post('/v1/pos/menu/sample', {});
    final menu = await pos.refreshMenu();
    final product = menu.products.firstWhere((p) => p.options.isEmpty);

    final profile = {
      'enabled': true, 'rin': '123456789', 'tradeName': 'Cafe Riche', 'governate': 'Cairo', 'regionCity': 'Downtown',
      'street': 'Talaat Harb', 'buildingNumber': '29', 'activityCode': '5610', 'deviceSerial': 'POS-001',
      'defaultItemCode': 'EG-123456789-1001', 'clientId': 'client-1',
    };
    await expectLater(shop.put('/v1/merchant/eta', profile), throwsA(isA<ApiException>().having((e) => e.code, 'code', 'invalid_eta_profile')));
    final saved = await shop.put('/v1/merchant/eta', {...profile, 'clientSecret': 'secret-123', 'preSharedKey': 'psk-1234'}) as Map;
    expect(saved['hasClientSecret'], true);
    expect(saved.containsKey('clientSecret'), false);

    await shop.post('/v1/pos/sessions', {'openingCash': 50000});
    final d = OrderDraft(id: 'o-1', service: 'TAKEAWAY');
    d.lines.add(DraftLine(id: 'l-1', productId: product.id, name: product.name, unitPrice: product.price, qty: 2));
    final o = (await pos.saveOrder(d))!;
    final paid = (await pos.payCash('o-1', 'pay-1', o['total'] as int, o['total'] as int))!;
    final e = (paid['eReceipt'] as Map).cast<String, dynamic>();
    expect(e['status'], 'SUBMITTED');
    expect(e['shareUrl'], contains('IssuerRIN:123456789'));

    await shop.post('/v1/pos/orders/o-1/refunds', {'id': 'r-1', 'amount': 500, 'method': 'CASH', 'reason': 'Spilled',
      'approval': {'staffId': pos.staff!['id'], 'pin': '2580'}});
    final receipts = (await shop.get('/v1/merchant/eta/receipts') as List).cast<Map>();
    expect(receipts.map((r) => r['kind']), ['RETURN', 'SALE']);
    expect(((await shop.get('/v1/merchant/eta')) as Map)['counts'], {'SUBMITTED': 2});
  });
}
