import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:swntq_core/swntq_core.dart';

import 'demo_backend_test.dart' show signUp;

Matcher code(String c) => throwsA(isA<ApiException>().having((e) => e.code, 'code', c));

/// The demo's POS for each business type, and its sample catalogs (the same files as the backend's).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the sample catalogs are the same files as the backend', () {
    for (final t in businessTypes) {
      final name = '${t.toLowerCase()}.json';
      expect(File('assets/samples/$name').readAsStringSync(), File('../../backend/src/main/resources/pos-samples/$name').readAsStringSync(), reason: name);
    }
  });

  test('scale labels and variant barcodes', () {
    final menu = PosMenu([], [
      PosProduct({'id': 'tom', 'name': 'Tomatoes', 'price': 1800, 'unit': 'KG', 'barcode': '2000101'}),
      PosProduct({'id': 'tee', 'name': 'Tee', 'price': 25000, 'barcode': null, 'variants': [{'key': 'size:m', 'barcode': '6220000000017', 'stock': 3}]}),
    ]);
    final w = lookupBarcode(menu, '2000101012504')!;
    expect([w.product.id, w.grams], ['tom', 1250]);
    expect(lookupBarcode(menu, '6220000000017')!.variantKey, 'size:m');
    expect(PosPricing.lineTotal(1800, 1250, 0, 'KG'), 2250);
    expect(qtyLabel(1250, 'KG'), '1.250 kg');
    expect(qtyLabel(2000, 'KG'), '2 kg');
  });

  Future<(DemoBackend, ApiClient, PosClient)> shopOf(String type, String phone) async {
    final b = DemoBackend(MemoryDemoStorage())..egyptPostTimeout = Duration.zero;
    final shop = await signUp(b, AppRole.merchant, phone, 'Owner');
    await shop.post('/v1/merchant', {'name': '$type shop', 'category': type});
    final pos = PosClient(shop, MemorySecretStore());
    await pos.start();
    await shop.post('/v1/pos/menu/sample', {});
    await pos.refreshMenu();
    await shop.post('/v1/pos/sessions', {'openingCash': 100000});
    return (b, shop, pos);
  }

  Future<Map<String, dynamic>> sell(ApiClient shop, String id, List<Map<String, dynamic>> lines) async {
    final o = await shop.put('/v1/pos/orders/$id', {'service': 'TAKEAWAY', 'lines': lines}) as Map<String, dynamic>;
    return await shop.post('/v1/pos/orders/$id/payments', {'id': 'pay-$id', 'amount': o['total'], 'tendered': o['total']}) as Map<String, dynamic>;
  }

  test('demo grocery and pharmacy: weight, batches oldest expiry first, prescriptions', () async {
    final (_, g, gp) = await shopOf('GROCERY', '01011111111');
    expect(gp.settings['useTables'], false);
    final tom = gp.menu!.products.firstWhere((p) => p.name == 'Tomatoes');
    final o = await sell(g, 'g1', [{'id': 'l1', 'productId': tom.id, 'qty': 1250}]);
    expect(o['total'], 2250);
    final items = (await g.get('/v1/pos/stock') as List).cast<Map<String, dynamic>>();
    expect(items.firstWhere((i) => i['name'] == 'Tomatoes')['qty'], 40000 - 1250);
    expect(((await g.get('/v1/pos/stock/alerts'))['low'] as List).map((i) => i['name']), contains('Bananas'));

    final (_, ph, pp) = await shopOf('PHARMACY', '01022222222');
    final para = pp.menu!.products.firstWhere((p) => p.name == 'Paracetamol 500 mg');
    await sell(ph, 'p1', [{'id': 'l1', 'productId': para.id, 'qty': 2, 'options': [{'group': 'pack', 'option': 'box'}]}]);
    final batches = ((await ph.get('/v1/pos/stock') as List).firstWhere((i) => i['name'] == 'Paracetamol 500 mg')['batches'] as List);
    expect([for (final b in batches) '${b['batchNo']}:${b['qty']}'], ['PC2503:30']);
    final amox = pp.menu!.products.firstWhere((p) => p.name == 'Amoxicillin 500 mg');
    await expectLater(ph.put('/v1/pos/orders/p2', {'service': 'TAKEAWAY', 'lines': [{'id': 'l1', 'productId': amox.id, 'qty': 1, 'options': [{'group': 'pack', 'option': 'strip'}]}]}),
        code('prescription_required'));
    final rx = await sell(ph, 'p3', [{'id': 'l1', 'productId': amox.id, 'qty': 1, 'options': [{'group': 'pack', 'option': 'strip'}], 'rx': 'Dr. Hassan'}]);
    expect((rx['lines'] as List).first['rxRef'], 'Dr. Hassan');
    expect(((await ph.get('/v1/pos/stock/alerts'))['expired'] as List).map((i) => i['name']), contains('Cold and flu tablets'));
  });

  test('demo retail exchange and services booking', () async {
    final (_, r, rp) = await shopOf('RETAIL', '01033333333');
    final tee = rp.menu!.products.firstWhere((p) => p.name == 'Cotton T-shirt');
    final mb = tee.variants.firstWhere((v) => v['key'] == 'size:m,colour:black');
    expect((await r.get('/v1/pos/barcode/${mb['barcode']}'))['variantKey'], 'size:m,colour:black');
    final sale = await sell(r, 'r1', [{'id': 'l1', 'productId': tee.id, 'qty': 2, 'options': [{'group': 'size', 'option': 'm'}, {'group': 'colour', 'option': 'black'}]}]);
    final back = await r.post('/v1/pos/orders/r1/refunds', {'id': 'rf1', 'lines': [{'lineId': (sale['lines'] as List).first['id'], 'qty': 1}], 'method': 'CREDIT', 'reason': 'Size'});
    final codeStr = ((back as Map)['refunds'] as List).first['creditCode'] as String;
    await r.put('/v1/pos/orders/r2', {'service': 'TAKEAWAY', 'lines': [{'id': 'l1', 'productId': tee.id, 'qty': 1, 'options': [{'group': 'size', 'option': 'l'}, {'group': 'colour', 'option': 'black'}]}]});
    final paid = await r.post('/v1/pos/orders/r2/credit', {'id': 'c1', 'code': codeStr});
    expect(paid['status'], 'PAID');

    final (b, sv, sp) = await shopOf('SERVICES', '01044444444');
    final settings = Map<String, dynamic>.from(sp.settings)
      ..['onlineOrdering'] = true
      ..['openingHours'] = {for (var d = 1; d <= 7; d++) '$d': ['10:00', '22:00']};
    await sv.put('/v1/pos/settings', settings);
    final haircut = sp.menu!.products.firstWhere((p) => p.name == 'Haircut');
    final customer = await signUp(b, AppRole.customer, '01155555555', 'Omar');
    final shops = (await customer.get('/v1/shops') as List).cast<Map<String, dynamic>>();
    final code0 = shops.single['code'];
    expect(shops.single['booking'], true);
    final day = DateTime.now().add(const Duration(days: 1)).toIso8601String().substring(0, 10);
    final slots = (await customer.get('/v1/shops/$code0/slots?productId=${haircut.id}&date=$day') as List).cast<Map<String, dynamic>>();
    expect(slots.length, 24);
    final booked = await customer.post('/v1/bookings', {'id': 'bk1', 'merchantCode': code0, 'productId': haircut.id, 'startsAt': slots.first['startsAt']});
    expect(booked['status'], 'BOOKED');
    final list = (await sv.get('/v1/pos/appointments?date=$day') as List);
    expect(list.single['serviceName'], 'Haircut');
    final bill = await sv.post('/v1/pos/appointments/bk1/checkout', {});
    expect(bill['total'], 15000);
  });
}
