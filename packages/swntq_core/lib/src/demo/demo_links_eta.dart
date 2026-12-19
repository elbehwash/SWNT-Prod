part of 'demo_backend.dart';

/// Payment links and ETA e-receipts in the in-app demo. Links behave like the server's (paid once, expire); ETA is
/// simulated: a receipt is "sent" at once with a made-up UUID, so the receipt screens show what the merchant will see.
extension _LinksEta on DemoBackend {
  static final _code = RegExp(r'(?:^|/l/)([A-Za-z0-9]{16})/?$');

  Object? _linksEtaRoute(String method, String path, Map<String, String> query, Map<String, dynamic>? b, Map<String, dynamic> s, Map<String, dynamic> m) {
    final key = '$method $path';
    switch (key) {
      case 'GET /v1/merchant/verification/governorates':
        return const ['Cairo', 'Giza', 'Alexandria', 'Qalyubia', 'Monufia', 'Gharbia', 'Dakahlia', 'Sharqia', 'Asyut', 'Luxor', 'Aswan'];
      case 'GET /v1/merchant/verification':
        return _verification(s, m);
      case 'PUT /v1/merchant/verification':
        final tax = (b!['taxRegNo'] as String? ?? '').replaceAll('-', '').trim();
        if (!RegExp(r'^\d{9}$').hasMatch(tax)) throw _Err(400, 'invalid_tax_reg', 'The tax registration number is 9 digits');
        final nid = (b['ownerNationalId'] as String? ?? '').trim();
        if (!RegExp(r'^[23]\d{13}$').hasMatch(nid)) throw _Err(400, 'invalid_national_id', 'Enter the 14-digit national ID number');
        if ((b['governorate'] as String? ?? '').isEmpty) throw _Err(400, 'invalid_governorate', 'Choose a governorate');
        m['verification'] = {
          'status': 'SUBMITTED', 'legalName': b['legalName'], 'commercialRegNo': b['commercialRegNo'], 'taxRegNo': tax,
          'ownerName': b['ownerName'], 'ownerNationalIdLast4': nid.substring(10), 'governorate': b['governorate'], 'address': b['address'],
          'submittedAt': _nowIso(),
        };
        _save(s);
        return _verification(s, m);
      case 'POST /v1/merchant/payment-links':
        final amount = b!['amount'] as int? ?? 0;
        if (amount <= 0) throw _Err(400, 'invalid_amount', 'Amount must be positive');
        final hours = b['expiresInHours'] as int? ?? 72;
        if (hours < 1 || hours > 720) throw _Err(400, 'invalid_expiry', 'A link lasts from 1 hour to 30 days');
        final id = _id(s, 'i');
        final r = rng ?? Random();
        const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
        final code = List.generate(16, (_) => alphabet[r.nextInt(alphabet.length)]).join();
        (s['intents'] as Map)[id] = {
          'id': id, 'merchantId': m['id'], 'amount': amount, 'note': (b['note'] as String?)?.trim(), 'status': 'OPEN', 'kind': 'LINK',
          'linkCode': code, 'customerPhone': b['customerPhone'], 'qr': 'swntq://pay/i/$id', 'createdAt': _nowIso(),
          'expiresAt': DateTime.now().toUtc().add(Duration(hours: hours)).toIso8601String(),
        };
        _save(s);
        return _linkView(s, m, (s['intents'] as Map)[id] as Map<String, dynamic>);
      case 'GET /v1/merchant/payment-links':
        return (s['intents'] as Map).values.cast<Map<String, dynamic>>()
            .where((i) => i['kind'] == 'LINK' && i['merchantId'] == m['id']).toList().reversed.map((i) => _linkView(s, m, i)).toList();
      case 'GET /v1/merchant/eta':
        final p = (s['eta'] as Map? ?? {})[m['id']] as Map?;
        final counts = <String, int>{};
        for (final r in _etaReceipts(s).where((r) => r['merchantId'] == m['id'])) {
          counts[r['status'] as String] = (counts[r['status']] ?? 0) + 1;
        }
        return {'profile': p == null ? null : _etaProfileView(p), 'counts': counts};
      case 'PUT /v1/merchant/eta':
        final errors = <String>[
          if (!RegExp(r'^\d{9}$').hasMatch('${b!['rin']}'.trim())) 'The tax registration number (RIN) is 9 digits',
          if (!RegExp(r'^\d{4}$').hasMatch('${b['activityCode']}'.trim())) 'The activity code is 4 digits',
          if ('${b['deviceSerial'] ?? ''}'.trim().isEmpty) 'Enter the POS serial registered with ETA',
          if ('${b['defaultItemCode'] ?? ''}'.trim().isEmpty) 'Enter the item code to use for products without their own',
        ];
        if (errors.isNotEmpty) throw _Err(400, 'invalid_eta_profile', errors.join('. '));
        final all = (s['eta'] ??= <String, dynamic>{}) as Map;
        final old = all[m['id']] as Map?;
        final p = <String, dynamic>{
          ...b,
          'hasClientSecret': (b['clientSecret'] as String?)?.isNotEmpty == true || old?['hasClientSecret'] == true,
          'hasPreSharedKey': (b['preSharedKey'] as String?)?.isNotEmpty == true || old?['hasPreSharedKey'] == true,
        }..remove('clientSecret')..remove('preSharedKey');
        if (p['enabled'] == true && (p['hasClientSecret'] != true || p['hasPreSharedKey'] != true || '${p['clientId'] ?? ''}'.isEmpty)) {
          throw _Err(400, 'invalid_eta_profile', 'Enter the client ID, client secret and pre-shared key before switching e-receipts on');
        }
        all[m['id']] = p;
        _save(s);
        return _etaProfileView(p);
      case 'GET /v1/merchant/eta/receipts':
        return _etaReceipts(s).where((r) => r['merchantId'] == m['id']).toList().reversed.take(int.tryParse(query['limit'] ?? '') ?? 50).toList();
    }
    final one = RegExp(r'^/v1/merchant/payment-links/([^/]+)$').firstMatch(path);
    if (one != null) {
      final i = (s['intents'] as Map)[one.group(1)] as Map<String, dynamic>?;
      if (i == null || i['merchantId'] != m['id'] || i['kind'] != 'LINK') throw _Err(404, 'not_found', 'Payment link not found');
      if (method == 'DELETE' && i['status'] == 'OPEN') {
        i['status'] = 'CANCELLED';
        _save(s);
      }
      return _linkView(s, m, i);
    }
    return _notFound;
  }

  /// A scanned or pasted payment link, as the payment request it stands for; null when [qr] is not a link.
  String? _linkIntentQr(Map<String, dynamic> s, String qr) {
    final c = _code.firstMatch(qr.trim())?.group(1);
    if (c == null) return null;
    final i = (s['intents'] as Map).values.cast<Map<String, dynamic>>().where((i) => i['linkCode'] == c).firstOrNull;
    if (i == null) throw _Err(404, 'not_found', 'Payment link not found');
    return 'swntq://pay/i/${i['id']}';
  }

  Map<String, dynamic> _linkView(Map<String, dynamic> s, Map<String, dynamic> m, Map<String, dynamic> i) {
    final v = _intentView(i);
    final status = v['status'] == 'OPEN' ? 'CREATED' : v['status'];
    final pay = (s['payments'] as List).cast<Map>().where((p) => p['intentId'] == i['id']).firstOrNull;
    final url = 'https://pay.swntq.com/l/${i['linkCode']}';
    final amount = i['amount'] as int;
    return {
      'id': i['id'], 'code': i['linkCode'], 'url': url, 'amount': amount, 'note': i['note'], 'customerPhone': i['customerPhone'],
      'status': status, 'expiresAt': i['expiresAt'], 'createdAt': i['createdAt'], 'paidAt': pay?['at'], 'payerName': pay?['payerName'],
      'shareText': '${m['name']} asks you to pay EGP ${(amount / 100).toStringAsFixed(2)}${i['note'] == null ? '' : ' for ${i['note']}'} with SWNTQ: $url',
    };
  }

  Map<String, dynamic> _etaProfileView(Map p) => {
        for (final k in const ['enabled', 'rin', 'tradeName', 'branchCode', 'governate', 'regionCity', 'street', 'buildingNumber',
          'activityCode', 'deviceSerial', 'osVersion', 'itemType', 'defaultItemCode', 'clientId', 'hasClientSecret', 'hasPreSharedKey'])
          k: p[k],
      };

  List<Map<String, dynamic>> _etaReceipts(Map<String, dynamic> s) => ((s['etaReceipts'] ??= <dynamic>[]) as List).cast<Map<String, dynamic>>();

  /// Called when a POS order is paid or refunded: with e-receipts on, the receipt is "sent" at once (simulated).
  void _etaIssue(Map<String, dynamic> s, Map<String, dynamic> o, String kind, String number, int amount) {
    final p = (s['eta'] as Map? ?? {})[o['merchantId']] as Map?;
    if (p == null || p['enabled'] != true) return;
    final r = rng ?? Random();
    final uuid = List.generate(64, (_) => '0123456789abcdef'[r.nextInt(16)]).join();
    final at = DateTime.now().toUtc().toIso8601String().split('.').first;
    final total = (amount / 100).toStringAsFixed(2);
    final shareUrl = 'https://preprod.invoicing.eta.gov.eg/receipts/search/$uuid/share/${at}Z#Total:$total,IssuerRIN:${p['rin']}';
    _etaReceipts(s).add({
      'id': _id(s, 'e'), 'merchantId': o['merchantId'], 'orderId': o['id'], 'kind': kind, 'receiptNumber': number, 'status': 'SUBMITTED',
      'uuid': uuid, 'total': amount / 100, 'error': null, 'attempts': 1, 'issuedAt': '${at}Z', 'createdAt': '${at}Z', 'shareUrl': shareUrl,
    });
    if (kind == 'SALE') o['eReceipt'] = {'status': 'SUBMITTED', 'receiptNumber': number, 'uuid': uuid, 'shareUrl': shareUrl, 'error': null};
  }

  String _nowIso() => DateTime.now().toUtc().toIso8601String();

  Map<String, dynamic> _verification(Map<String, dynamic> s, Map<String, dynamic> m) {
    final v = ((m['verification'] as Map?) ?? {'status': 'UNVERIFIED'}).cast<String, dynamic>();
    final volume = (s['payments'] as List).cast<Map>().where((p) => p['merchantId'] == m['id']).fold<int>(0, (a, p) => a + (p['amount'] as int? ?? 0));
    return {...v, 'merchantId': m['id'], 'merchantName': m['name'], 'monthVolume': volume, 'monthlyCap': v['status'] == 'APPROVED' ? null : 2000000};
  }
}
