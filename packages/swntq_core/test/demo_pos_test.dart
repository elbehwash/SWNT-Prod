import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:swntq_core/swntq_core.dart';

import 'demo_backend_test.dart' show signUp;

Matcher code(String c) => throwsA(isA<ApiException>().having((e) => e.code, 'code', c));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('pricing matches the backend', () {
    final t = PosPricing.totals([11400, 5700], 1000, true, const PosTaxRules(serviceBps: 1200));
    expect([t.subtotal, t.discount, t.serviceCharge, t.total, t.tax], [17100, 1710, 1847, 17237, 2117]);
    expect(PosPricing.splitEvenly(10000, 3), [3334, 3333, 3333]);
  });

  test('demo POS: sample menu, staff, order with options, kitchen, void, split, cash + QR, refund, Z report, online order', () async {
    final b = DemoBackend(MemoryDemoStorage())
      ..egyptPostTimeout = Duration.zero
      ..storedValue = true; // this walk-through tops up a SWNTQ balance
    final shop = await signUp(b, AppRole.merchant, '01012345678', 'Tarek');
    await shop.post('/v1/merchant', {'name': 'Abou Tarek Grill', 'category': 'RESTAURANT'});
    final pos = PosClient(shop, MemorySecretStore());
    await pos.start();
    expect(pos.role, 'OWNER');
    await shop.put('/v1/pos/staff/${pos.staff!['id']}', {'pin': '2580'});
    await shop.post('/v1/pos/menu/sample', {});
    final menu = await pos.refreshMenu();
    final byName = {for (final p in menu.products) p.name: p};
    final floors = (await shop.get('/v1/pos/floors') as List).cast<Map<String, dynamic>>();
    final table3 = (floors.first['tables'] as List).cast<Map<String, dynamic>>().firstWhere((t) => t['name'] == '3');

    final cashierStaff = await shop.post('/v1/pos/staff', {'name': 'Salma', 'role': 'CASHIER', 'pin': '4826'});
    await pos.unlock(cashierStaff['id'] as String, '4826');
    expect(pos.role, 'CASHIER');
    await shop.post('/v1/pos/sessions', {'openingCash': 50000});

    final d = OrderDraft(id: 'o-1', tableId: table3['id'] as String);
    final tawook = byName['Chicken shish tawook']!;
    final big = priceWithOptions(tawook, const [Chosen('size', 'l')]);
    d.lines.add(DraftLine(id: 'l-1', productId: tawook.id, name: big.label, unitPrice: big.unitPrice, options: const [Chosen('size', 'l')]));
    final kosh = byName['Koshari']!;
    d.lines.add(DraftLine(id: 'l-2', productId: kosh.id, name: 'Koshari', unitPrice: 6500, qty: 2, options: const [Chosen('size', 'r')]));
    final tea = byName['Mint tea']!;
    d.lines.add(DraftLine(id: 'l-3', productId: tea.id, name: 'Mint tea', unitPrice: 2500, options: const [Chosen('sugar', 'med')]));
    expect(d.totals(pos.taxRules).total, 38000);
    var o = (await pos.saveOrder(d))!;
    expect(o['total'], 38000);
    o = (await pos.sendToKitchen('o-1'))!;
    expect(o['status'], 'OPEN');
    expect((await shop.get('/v1/pos/kitchen') as List).length, 2);

    // Void the tea: needs the owner's PIN.
    d.lines.removeAt(2);
    await expectLater(pos.saveOrder(d), code('approval_required'));
    o = (await pos.saveOrder(d, approval: {'staffId': (await shop.get('/v1/pos/staff') as List).first['id'], 'pin': '2580'}))!;
    expect(o['total'], 35500);

    // Split one koshari, pay it cash; pay the rest half cash, half QR.
    final split = await shop.post('/v1/pos/orders/o-1/split', {'newOrderId': 'o-2', 'lines': [{'lineId': 'l-2', 'qty': 1}]});
    expect(split['total'], 6500);
    final paidSplit = (await pos.payCash('o-2', 'pay-1', 6500, 10000))!;
    expect(paidSplit['receiptNo'], 1);
    final parts = PosPricing.splitEvenly(29000, 2);
    await pos.payCash('o-1', 'pay-2', parts[0], parts[0]);
    final qr = await shop.post('/v1/pos/orders/o-1/qr', {}) as Map<String, dynamic>;
    final customer = await signUp(b, AppRole.customer, '01198765432', 'Mona');
    await customer.post('/v1/dev/post-office/cash', {'amount': 100000});
    await customer.signedPost('/v1/payments', {'pin': '482915', 'source': 'WALLET', 'intentId': qr['intentId']});
    o = await shop.get('/v1/pos/orders/o-1') as Map<String, dynamic>;
    expect(o['status'], 'PAID');
    expect(o['receiptNo'], 2);

    // Refund 50 to the wallet with the owner's approval.
    final ownerId = (await shop.get('/v1/pos/staff') as List).firstWhere((s) => s['role'] == 'OWNER')['id'];
    await expectLater(shop.post('/v1/pos/orders/o-1/refunds', {'id': 'r-1', 'amount': 5000, 'method': 'SWNTQ', 'reason': 'Late'}), code('approval_required'));
    await shop.post('/v1/pos/orders/o-1/refunds',
        {'id': 'r-1', 'amount': 5000, 'method': 'SWNTQ', 'reason': 'Late', 'approval': {'staffId': ownerId, 'pin': '2580'}});
    expect((await customer.get('/v1/wallet'))['balance'], 100000 - parts[1] + 5000);

    final session = pos.session ?? (await shop.get('/v1/pos/sessions/current'))['session'];
    final x = await shop.get('/v1/pos/sessions/${session['id']}/report');
    expect(x['expectedCash'], 50000 + 6500 + parts[0]);
    final z = await shop.post('/v1/pos/sessions/${session['id']}/close', {'countedCash': x['expectedCash']});
    expect(z['kind'], 'Z');

    // Online order: place, pay, accept.
    await pos.lock();
    await shop.put('/v1/pos/settings', {'onlineOrdering': true, 'openingHours': {for (var i = 1; i <= 7; i++) '$i': ['00:00', '00:00']}});
    final code0 = (await shop.get('/v1/merchant'))['merchant']['staticQrCode'];
    expect((await customer.get('/v1/shops') as List).single['open'], true);
    final placed = await customer.post('/v1/orders', {
      'id': 'web-1', 'merchantCode': code0,
      'lines': [{'productId': byName['Basbousa']!.id, 'qty': 2, 'options': []}],
    });
    expect(placed['status'], 'PLACED');
    await customer.signedPost('/v1/payments', {'pin': '482915', 'source': 'WALLET', 'intentId': placed['intentId']});
    expect((await customer.get('/v1/orders/web-1'))['status'], 'SUBMITTED');
    final accepted = await shop.post('/v1/pos/orders/web-1/accept', {});
    expect(accepted['status'], 'PAID');
    expect(accepted['receiptNo'], 3);
    await expectLater(customer.post('/v1/orders/web-1/cancel', {}), code('order_in_progress'));
  });

  test('offline: POS calls queue up and replay in order when the connection is back', () async {
    final b = DemoBackend(MemoryDemoStorage());
    final shop = await signUp(b, AppRole.merchant, '01012345679', 'Owner');
    await shop.post('/v1/merchant', {'name': 'Cafe', 'category': 'CAFE'});
    final flaky = _Flaky(b);
    final api = ApiClient(role: AppRole.merchant, store: MemorySecretStore(), httpClient: flaky, baseUrl: 'http://demo');
    await api.verifyOtp('01012345679', '123456');
    final pos = PosClient(api, MemorySecretStore());
    await pos.start();
    await api.post('/v1/pos/menu/sample', {});
    final menu = await pos.refreshMenu();
    final water = menu.products.firstWhere((p) => p.name == 'Iced tea');
    await api.post('/v1/pos/sessions', {'openingCash': 0});

    flaky.down = true;
    final d = OrderDraft(id: 'off-1', service: 'TAKEAWAY')
      ..lines.add(DraftLine(id: 'x1', productId: water.id, name: water.name, unitPrice: water.price, qty: 2));
    expect(await pos.saveOrder(d), isNull);
    expect(await pos.payCash('off-1', 'cash-1', 10000, 10000), isNull);
    expect(pos.queue.length, 2);
    expect(pos.online, false);
    expect(pos.pendingOrderIds, ['off-1']);

    flaky.down = false;
    await pos.sync();
    expect(pos.queue, isEmpty);
    final o = await api.get('/v1/pos/orders/off-1');
    expect(o['status'], 'PAID');
    expect(o['paid'], 10000);
    await pos.sync(); // nothing left, nothing doubled
    expect((await api.get('/v1/pos/orders/off-1'))['payments'].length, 1);
  });
}

class _Flaky extends DemoBackend {
  _Flaky(DemoBackend real) : super(real.storage);
  bool down = false;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (down) throw Exception('offline');
    return super.send(request);
  }
}
