import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';
import 'package:swntq_merchant/pos/backoffice/eta_admin.dart';
import 'package:swntq_merchant/pos/backoffice/links_admin.dart';

/// The back-office pages for payment links and e-receipts render and send what the server expects.
void main() {
  final sent = <String, Object?>{};
  final links = <Map<String, Object?>>[];
  PosClient pos() {
    final api = ApiClient(
      role: AppRole.merchant,
      store: MemorySecretStore(),
      baseUrl: 'http://test',
      httpClient: MockClient((r) async {
        final key = '${r.method} ${r.url.path}';
        if (r.body.isNotEmpty) sent[key] = jsonDecode(r.body);
        final Object out = switch (key) {
          'GET /v1/merchant/payment-links' => links,
          'POST /v1/merchant/payment-links' => () {
              final l = {
                'id': 'i-1', 'url': 'https://pay.swntq.com/l/AbCdEfGhJkMnPqRs', 'amount': (sent[key] as Map)['amount'], 'note': 'Order 77',
                'status': 'CREATED', 'expiresAt': '2026-12-21T10:00:00Z', 'createdAt': '2026-12-18T10:00:00Z',
                'shareText': 'Cafe asks you to pay EGP 125.50', 'customerPhone': null, 'payerName': null, 'paidAt': null,
              };
              links.add(l);
              return l;
            }(),
          'GET /v1/merchant/eta' => {'profile': null, 'counts': {}},
          'GET /v1/merchant/eta/receipts' => <Object>[],
          'PUT /v1/merchant/eta' => {'enabled': false},
          _ => {'error': {'code': 'not_found', 'message': 'nope'}},
        };
        final missing = out is Map && out.containsKey('error');
        return http.Response(jsonEncode(out), missing ? 404 : 200, headers: {'content-type': 'application/json'});
      }),
    );
    return PosClient(api, MemorySecretStore());
  }

  Widget app(Widget child) => MaterialApp(theme: SwntqTheme.light(), localizationsDelegates: SwntqTheme.delegates, home: Scaffold(body: child));

  testWidgets('create a payment link and see its QR', (tester) async {
    await tester.pumpWidget(app(LinksAdmin(pos: pos())));
    await tester.pumpAndSettle();
    expect(find.text('No payment links yet'), findsOneWidget);
    await tester.tap(find.text('New link'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '125.50');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect((sent['POST /v1/merchant/payment-links'] as Map)['amount'], 12550);
    expect(find.text('https://pay.swntq.com/l/AbCdEfGhJkMnPqRs'), findsOneWidget);
    expect(find.text('Copy message'), findsOneWidget);
  });

  testWidgets('set up e-receipts', (tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(app(EtaAdmin(pos: pos())));
    await tester.pumpAndSettle();
    expect(find.text('ETA e-receipts'), findsOneWidget);
    await tester.tap(find.text('Set up'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Tax registration number (9 digits)'), '123456789');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect((sent['PUT /v1/merchant/eta'] as Map)['rin'], '123456789');
  });
}
