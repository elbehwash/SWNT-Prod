import 'package:flutter_test/flutter_test.dart';
import 'package:swntq_core/swntq_core.dart';

Future<ApiClient> signUp(DemoBackend b, AppRole role, String phone, String name) async {
  final api = ApiClient(role: role, store: MemorySecretStore(), httpClient: b, baseUrl: 'http://demo');
  final code = await api.requestOtp(phone);
  await api.verifyOtp(phone, code!);
  await api.setName(name);
  await api.setPin('482915');
  return api;
}

void main() {
  test('demo backend runs the whole loop: top-up, QR pay, triggers, settlement', () async {
    final b = DemoBackend(MemoryDemoStorage())
      ..egyptPostTimeout = Duration.zero
      ..storedValue = true;
    final shop = await signUp(b, AppRole.merchant, '01012345678', 'Shop owner');
    expect(() => shop.get('/v1/merchant'), throwsA(isA<ApiException>().having((e) => e.status, 'status', 404)));
    await shop.post('/v1/merchant', {'name': 'Koshary Ali', 'category': 'RESTAURANT'});
    final events = <ServerEvent>[];
    final stream = EventStream(shop, '/v1/merchant/events')..start();
    stream.events.listen(events.add);

    final customer = await signUp(b, AppRole.customer, '01198765432', 'Mona');
    await customer.post('/v1/dev/post-office/cash', {'amount': 50000});
    expect((await customer.get('/v1/wallet'))['balance'], 50000);

    final intent = await shop.post('/v1/merchant/payment-intents', {'amount': 12000}) as Map<String, dynamic>;
    final payee = await customer.post('/v1/qr/resolve', {'qr': intent['qr']}) as Map<String, dynamic>;
    expect(payee['merchantName'], 'Koshary Ali');

    await expectLater(customer.signedPost('/v1/payments', {'pin': '000000', 'source': 'WALLET', 'intentId': payee['intentId']}),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'wrong_pin')));
    final receipt = await customer.signedPost('/v1/payments', {'pin': '482915', 'source': 'WALLET', 'intentId': payee['intentId']},
        idempotencyKey: 'k-1-aaaaaaa');
    expect(receipt['balanceAfter'], 38000);
    // retry with the same key does not charge twice
    await customer.signedPost('/v1/payments', {'pin': '482915', 'source': 'WALLET', 'intentId': payee['intentId']},
        idempotencyKey: 'k-1-aaaaaaa');
    expect((await customer.get('/v1/wallet'))['balance'], 38000);
    expect((await shop.get('/v1/merchant/payment-intents/${intent['id']}'))['status'], 'PAID');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(events.single.json['intentId'], intent['id']);

    final dash = await shop.get('/v1/merchant') as Map<String, dynamic>;
    expect(dash['todayGross'], 12000);
    expect(dash['todayFees'], 120); // 1%
    expect(dash['pendingBalance'], 11880);

    // Egypt Post account: link, then the decline and timeout triggers
    await customer.post('/v1/egypt-post/link', {'nationalId': '29001011234567', 'accountNumber': '1234567890'});
    final shopQr = dash['staticQr'] as String;
    final code = (await customer.post('/v1/qr/resolve', {'qr': shopQr}))['merchantCode'];
    Future<dynamic> payEp(int amount) =>
        customer.signedPost('/v1/payments', {'pin': '482915', 'source': 'EGYPT_POST_ACCOUNT', 'merchantCode': code, 'amount': amount});
    await expectLater(payEp(1313), throwsA(isA<ApiException>().having((e) => e.code, 'code', 'egypt_post_declined')));
    await expectLater(payEp(9999), throwsA(isA<ApiException>().having((e) => e.code, 'code', 'partner_unavailable')));
    final epReceipt = await payEp(2000);
    expect(epReceipt['balanceAfter'], isNull);

    // Settlement: no payout until the merchant links an account, then paid out
    var r = await shop.post('/v1/demo/settle', {});
    expect(r['settled'], 11880 + 2000 - 20);
    expect(r['linked'], false);
    await shop.post('/v1/egypt-post/link', {'nationalId': '28501011234567', 'accountNumber': '5555666677'});
    r = await shop.post('/v1/demo/settle', {});
    expect(r['payout']['amount'], 13860);
    final after = await shop.get('/v1/merchant');
    expect(after['availableBalance'], 0);
    expect(after['lastPayout']['destination'], '****6677');
    stream.close();
  });

  test('by default there is no SWNTQ balance: pay from the Egypt Post account', () async {
    final b = DemoBackend(MemoryDemoStorage())..egyptPostTimeout = Duration.zero;
    final shop = await signUp(b, AppRole.merchant, '01012345670', 'Shop owner');
    await shop.post('/v1/merchant', {'name': 'Cafe Tahrir', 'category': 'CAFE'});
    final customer = await signUp(b, AppRole.customer, '01198765430', 'Mona');
    expect((await customer.get('/v1/wallet'))['storedValue'], false);
    await expectLater(customer.post('/v1/dev/post-office/cash', {'amount': 50000}),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'stored_value_disabled')));
    await customer.post('/v1/egypt-post/link', {'nationalId': '29001011234567', 'accountNumber': '1234567890'});
    final code = (await customer.post('/v1/qr/resolve', {'qr': (await shop.get('/v1/merchant'))['staticQr']}))['merchantCode'];
    final receipt = await customer.signedPost('/v1/payments', {'pin': '482915', 'merchantCode': code, 'amount': 50000});
    expect(receipt['source'], 'EGYPT_POST_ACCOUNT');
    expect(receipt['fee'], 500);
    await expectLater(customer.signedPost('/v1/payments', {'pin': '482915', 'merchantCode': code, 'amount': 100, 'source': 'WALLET'}),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'stored_value_disabled')));
    final history = await customer.get('/v1/payments') as List;
    expect((history.single as Map)['merchantName'], 'Cafe Tahrir');
    expect((await shop.get('/v1/merchant'))['pendingBalance'], 49500);
  });
}
