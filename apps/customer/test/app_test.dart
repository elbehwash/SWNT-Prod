import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';
import 'package:swntq_customer/main.dart';

void main() {
  testWidgets('new user sees phone sign-in, then the code step', (tester) async {
    final api = ApiClient(
      role: AppRole.customer,
      store: MemorySecretStore(),
      baseUrl: 'http://test',
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/auth/otp/request') {
          return http.Response(jsonEncode({'expiresInSeconds': 300, 'devCode': '123456'}), 200);
        }
        return http.Response('{}', 404);
      }),
    );
    await tester.pumpWidget(CustomerApp(api: api));
    await tester.pumpAndSettle();
    expect(find.text('Enter your mobile number'), findsOneWidget); // test device language is English

    await tester.enterText(find.byType(TextField), '01012345678');
    await tester.tap(find.text('Send code'));
    await tester.pumpAndSettle();
    expect(find.textContaining('123456'), findsOneWidget);
  });

  testWidgets('Arabic phones get the Arabic, right-to-left interface', (tester) async {
    tester.platformDispatcher.localesTestValue = const [Locale('ar', 'EG')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    final api = ApiClient(
      role: AppRole.customer,
      store: MemorySecretStore(),
      baseUrl: 'http://test',
      httpClient: MockClient((_) async => http.Response('{}', 404)),
    );
    await tester.pumpWidget(CustomerApp(api: api));
    await tester.pumpAndSettle();
    expect(find.text('أدخل رقم موبايلك'), findsOneWidget);
    expect(Directionality.of(tester.element(find.text('أدخل رقم موبايلك'))), TextDirection.rtl);
  });
}
