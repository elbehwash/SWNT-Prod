import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:swntq_core/swntq_core.dart';
import 'package:swntq_merchant/main.dart';

void main() {
  testWidgets('merchant app starts at sign-in', (tester) async {
    final api = ApiClient(
      role: AppRole.merchant,
      store: MemorySecretStore(),
      baseUrl: 'http://test',
      httpClient: MockClient((_) async => http.Response('{}', 404)),
    );
    await tester.pumpWidget(MerchantApp(api: api));
    await tester.pumpAndSettle();
    expect(find.text('SWNTQ Business'), findsOneWidget);
  });
}
