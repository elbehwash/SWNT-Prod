// End-to-end check of the Dart client against a running backend (dev profile, mock Egypt Post).
// Run: LIVE_API=http://localhost:8080 flutter test test/live_api_test.dart
@Tags(['live'])
library;

import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:swntq_core/swntq_core.dart';

void main() {
  final base = Platform.environment['LIVE_API'];

  Future<ApiClient> signUp(AppRole role, String name) async {
    final api = ApiClient(role: role, store: MemorySecretStore(), baseUrl: base);
    final phone = '010${Random().nextInt(90000000) + 10000000}';
    final code = await api.requestOtp(phone);
    await api.verifyOtp(phone, code!);
    await api.setName(name);
    await api.setPin('482913');
    return api;
  }

  test('customer pays merchant by QR and the merchant hears it live', () async {
    final customer = await signUp(AppRole.customer, 'Mona');
    // Cash at the post office (the backend's dev post office plays the clerk).
    final top = await customer.post('/v1/dev/post-office/cash', {'amount': 50000});
    expect(top['status'], 'ACCEPTED');

    final merchant = await signUp(AppRole.merchant, 'Ahmed');
    await merchant.post('/v1/merchant', {'name': 'Fool & Falafel', 'category': 'RESTAURANT'});
    final stream = EventStream(merchant, '/v1/merchant/events')..start();
    final heard = stream.events.firstWhere((e) => e.name == 'payment');
    await Future<void>.delayed(const Duration(seconds: 1));

    final intent = await merchant.post('/v1/merchant/payment-intents', {'amount': 4550});
    final payee = await customer.post('/v1/qr/resolve', {'qr': intent['qr']});
    expect(payee['merchantName'], 'Fool & Falafel');

    final receipt = await customer.signedPost('/v1/payments', {'intentId': payee['intentId'], 'pin': '482913'});
    expect(receipt['balanceAfter'], 45450);

    final event = await heard.timeout(const Duration(seconds: 5));
    expect(event.json['intentId'], intent['id']);
    expect(event.json['payerName'], 'Mona');
    stream.close();

    // Link an Egypt Post account and pay from it directly.
    final link = await customer.post('/v1/egypt-post/link', {'nationalId': '2900101${Random().nextInt(8999999) + 1000000}', 'accountNumber': '4455667788'});
    expect(link['mandateStatus'], 'ACTIVE');
    final fromEp = await merchant.post('/v1/merchant/payment-intents', {'amount': 2000});
    final r2 = await customer.signedPost('/v1/payments', {'intentId': fromEp['id'], 'pin': '482913', 'source': 'EGYPT_POST_ACCOUNT'});
    expect(r2['source'], 'EGYPT_POST_ACCOUNT');
    expect(r2['balanceAfter'], isNull);

    // Wrong PIN is rejected with a code the app translates.
    final again = await merchant.post('/v1/merchant/payment-intents', {'amount': 100});
    await expectLater(
      customer.signedPost('/v1/payments', {'intentId': again['id'], 'pin': '000001'}),
      throwsA(isA<ApiException>().having((e) => e.code, 'code', 'wrong_pin')),
    );
  }, skip: base == null ? 'set LIVE_API to run against a backend' : false);
}
