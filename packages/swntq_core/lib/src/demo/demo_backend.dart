import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;

import '../pos/models.dart';
import '../pos/pricing.dart';
import 'demo_storage.dart';

part 'demo_links_eta.dart';
part 'demo_pos.dart';

/// A stand-in for the SWNTQ backend that runs inside the app, for the browser demo only.
///
/// It answers the same API the real backend serves, with the same rules where a tester can see them:
/// 1% merchant fee shared 70/30 with Egypt Post, payments straight from the customer's Egypt Post account
/// (no SWNTQ balance unless [storedValue] is on), PIN checks with
/// lockout, Egypt Post account linking with the mock's test accounts, settlement and payout.
/// It does not check device signatures or tokens: it is a demo, never a server.
///
/// Egypt Post test triggers (same as the backend's mock):
///  - account number ending 0000: debit authorization pending; ending 1111: rejected; ending 9999: only EGP 10
///  - an Egypt Post debit or payout of EGP 13.13 is declined; EGP 99.99 times out
class DemoBackend extends http.BaseClient {
  DemoBackend(this.storage, {this.rng}) {
    final events = _load()['events'] as List;
    _lastEventSeq = events.isEmpty ? 0 : (events.last as Map)['seq'] as int;
    storage.changes.listen((_) => _emitNewEvents());
  }

  final DemoStorage storage;
  final Random? rng;
  static const otp = '123456';
  static const merchantFeeBps = 100;
  /// Egypt Post's share of SWNTQ's fee (30%), as the backend's EGYPT_POST_FEE_SHARE rule.
  static const egyptPostShareBps = 3000;
  /// Same switch as the backend's swntq.features.stored-value: off, there is no SWNTQ balance or cash top-up.
  bool storedValue = false;
  static const declineAmount = 1313;
  static const timeoutAmount = 9999;
  Duration egyptPostTimeout = const Duration(seconds: 3);

  final _events = StreamController<({String merchantId, String name, Map<String, dynamic> data})>.broadcast();
  int _lastEventSeq = 0;

  // ------------------------------------------------------------------ state

  Map<String, dynamic> _load() {
    final raw = storage.read();
    if (raw == null || raw.isEmpty) return _initial();
    return jsonDecode(raw) as Map<String, dynamic>;
  }

  Map<String, dynamic> _initial() => {
        'seq': 0,
        'users': <String, dynamic>{},
        'merchants': <String, dynamic>{},
        'intents': <String, dynamic>{},
        'payments': <dynamic>[],
        'lines': <String, dynamic>{},
        'links': <String, dynamic>{},
        'epAccounts': <String, dynamic>{},
        'events': <dynamic>[],
        'payouts': <dynamic>[],
        'idem': <String, dynamic>{},
        'egyptPost': {'cashCollected': 0, 'cashFees': 0, 'swntqAccount': 100000000},
        'pos': <String, dynamic>{},
      };

  void _save(Map<String, dynamic> s) {
    final events = s['events'] as List;
    if (events.length > 200) events.removeRange(0, events.length - 200);
    storage.write(jsonEncode(s));
    _emitNewEvents();
  }

  String _id(Map<String, dynamic> s, String prefix) {
    s['seq'] = (s['seq'] as int) + 1;
    final r = (rng ?? Random()).nextInt(1 << 30).toRadixString(36);
    return '$prefix${s['seq']}$r';
  }

  /// Live merchant events: payments reach the merchant app even when the customer app is another frame.
  Stream<Map<String, dynamic>> merchantEvents(String accessToken) {
    final userId = _userFromToken(accessToken);
    return _events.stream.where((e) {
      final m = _merchantOf(_load(), userId);
      return m != null && m['id'] == e.merchantId;
    }).map((e) => {'event': e.name, ...e.data});
  }

  /// What the customer could scan right now: open payment requests (newest first), then shop codes.
  /// The browser demo cannot point a camera at the merchant screen next to it, so it offers these instead.
  List<({String qr, String merchantName, int? amount, String? table})> scannableCodes() {
    final s = _load();
    final merchants = (s['merchants'] as Map).cast<String, dynamic>();
    final open = (s['intents'] as Map)
        .values
        .cast<Map<String, dynamic>>()
        .map(_intentView)
        .where((i) => i['status'] == 'OPEN')
        .toList()
        .reversed
        .map((i) => (qr: i['qr'] as String, merchantName: merchants[i['merchantId']]['name'] as String, amount: i['amount'] as int?, table: null as String?));
    final shops = merchants.values
        .cast<Map<String, dynamic>>()
        .map((m) => (qr: 'swntq://pay/m/${m['staticQrCode']}', merchantName: m['name'] as String, amount: null as int?, table: null as String?));
    final tables = [
      for (final m in merchants.values.cast<Map<String, dynamic>>())
        for (final t in _list(_pos(s, m['id'] as String), 'tables').where((t) => t['active'] == true))
          (qr: t['qr'] as String, merchantName: m['name'] as String, amount: null as int?, table: t['name'] as String?),
    ];
    return [...open, ...shops, ...tables];
  }

  void _emitNewEvents() {
    final events = (_load()['events'] as List).cast<Map<String, dynamic>>();
    for (final e in events) {
      if ((e['seq'] as int) > _lastEventSeq) {
        _lastEventSeq = e['seq'] as int;
        _events.add((merchantId: e['merchantId'] as String, name: e['name'] as String, data: (e['data'] as Map).cast()));
      }
    }
  }

  // ------------------------------------------------------------------ http

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request && request.body.isNotEmpty ? jsonDecode(request.body) : null;
    final token = request.headers['Authorization']?.replaceFirst('Bearer ', '');
    final path = request.url.path;
    await Future<void>.delayed(const Duration(milliseconds: 150)); // feel like a network
    int status = 200;
    Object? out;
    try {
      out = await _route(request.method, path, request.url.queryParameters, body as Map<String, dynamic>?, token,
          request.headers['Idempotency-Key'], request.headers['X-Staff-Token']);
      if (out == null) status = 204;
    } on _Err catch (e) {
      status = e.status;
      out = {'error': {'code': e.code, 'message': e.message}};
    }
    final bytes = out == null ? <int>[] : utf8.encode(jsonEncode(out));
    return http.StreamedResponse(Stream.value(bytes), status,
        headers: {'content-type': 'application/json'}, request: request);
  }

  Future<Object?> _route(String method, String path, Map<String, String> query, Map<String, dynamic>? b,
      String? token, String? idem, [String? staffToken]) async {
    final key = '$method $path';
    // No sign-in needed
    switch (key) {
      case 'POST /v1/auth/otp/request':
        _phone(b!['phone'] as String);
        return {'devCode': otp};
      case 'POST /v1/auth/otp/verify':
        return _verify(b!);
      case 'POST /v1/auth/refresh':
        final s = _load();
        final uid = _userFromToken(b!['refreshToken'] as String?);
        final u = (s['users'] as Map)[uid];
        if (u == null) throw _Err(401, 'invalid_refresh', 'Sign in again');
        return _session(u as Map<String, dynamic>);
    }
    _expireOnline(_load());
    final s = _load();
    s['pos'] ??= <String, dynamic>{};
    final uid = _userFromToken(token);
    final user = (s['users'] as Map)[uid] as Map<String, dynamic>?;
    if (user == null) throw _Err(401, 'unauthorized', 'Sign in again');

    switch (key) {
      case 'GET /v1/me/devices':
        return [
          {'id': 'demo-device', 'name': 'This phone', 'createdAt': DateTime.now().toUtc().subtract(const Duration(days: 30)).toIso8601String(), 'lastSeenAt': null, 'current': true, 'restrictedUntil': null},
        ];
      case 'GET /v1/me':
        return _me(user);
      case 'PUT /v1/me':
        user['fullName'] = (b!['fullName'] as String).trim();
        _save(s);
        return null;
      case 'PUT /v1/auth/pin':
        final pin = b!['pin'] as String;
        if (!RegExp(r'^\d{6}$').hasMatch(pin) || RegExp(r'^(\d)\1{5}$').hasMatch(pin) || '0123456789'.contains(pin) ||
            '9876543210'.contains(pin)) {
          throw _Err(400, 'weak_pin', 'Choose a PIN that is not repeated or sequential');
        }
        user['pin'] = pin;
        _save(s);
        return null;
      case 'POST /v1/auth/sign-out':
        return null;
      case 'GET /v1/egypt-post/link':
        return {'link': (s['links'] as Map)[uid]};
      case 'POST /v1/egypt-post/link':
        return _link(s, user, b!);
      case 'POST /v1/egypt-post/link/refresh':
        final link = (s['links'] as Map)[uid] as Map<String, dynamic>?;
        if (link == null) throw _Err(404, 'not_found', 'Egypt Post account not found');
        link['mandateStatus'] = ((s['epAccounts'] as Map)[link['accountRef']] as Map)['mandate'];
        _save(s);
        return link;
      case 'POST /v1/demo/reset':
        storage.write(jsonEncode(_initial()));
        return null;
    }
    if (user['role'] == 'CUSTOMER') {
      switch (key) {
        case 'GET /v1/wallet':
          return {'balance': user['balance'], 'egyptPost': (s['links'] as Map)[uid], 'storedValue': storedValue};
        case 'GET /v1/payments':
          final refunds = (s['refunds'] as List? ?? const []).cast<Map>();
          return (s['payments'] as List)
              .cast<Map<String, dynamic>>()
              .where((p) => p['payerId'] == uid)
              .toList()
              .reversed
              .take(int.tryParse(query['limit'] ?? '') ?? 30)
              .map((p) => {
                    'id': p['id'], 'merchantName': ((s['merchants'] as Map)[p['merchantId']] as Map?)?['name'],
                    'amount': p['amount'], 'status': 'COMPLETED', 'source': p['source'], 'at': p['at'],
                    'egyptPostRef': p['egyptPostRef'],
                    'refunded': refunds.where((r) => r['paymentId'] == p['id']).fold<int>(0, (a, r) => a + (r['amount'] as int)),
                  })
              .toList();
        case 'GET /v1/wallet/transactions':
          final lines = ((s['lines'] as Map)[uid] as List? ?? []).reversed.take(int.tryParse(query['limit'] ?? '') ?? 30);
          return lines.toList();
        case 'POST /v1/dev/post-office/cash':
          if (!storedValue) throw _Err(422, 'stored_value_disabled', 'SWNTQ does not take cash top-ups; pay from your Egypt Post account');
          return _cash(s, user, b!['amount'] as int);
        case 'POST /v1/qr/resolve':
          return _resolve(s, b!['qr'] as String);
        case 'POST /v1/payments':
          return _pay(s, user, b!, idem);
      }
      if (path.startsWith('/v1/shops') || path.startsWith('/v1/orders') || path.startsWith('/v1/bookings')) {
        final r = await _shopRoute(method, path, query, b, s, user);
        if (!identical(r, _notFound)) return r;
      }
    }
    if (user['role'] == 'MERCHANT') {
      final m = _merchantOf(s, uid!);
      if (key == 'POST /v1/merchant') {
        if (m != null) throw _Err(409, 'merchant_exists', 'You already registered a business');
        final id = _id(s, 'm');
        final code = 'S${(s['seq'] as int).toString().padLeft(5, '0')}';
        (s['merchants'] as Map)[id] = {
          'id': id, 'ownerId': uid, 'name': (b!['name'] as String).trim(), 'category': b['category'],
          'staticQrCode': code, 'pending': 0, 'available': 0,
        };
        _save(s);
        return _dashboard(s, (s['merchants'] as Map)[id] as Map<String, dynamic>);
      }
      if (m == null) throw _Err(404, 'not_found', 'Business not found');
      if (path.startsWith('/v1/pos/')) return _posRoute(method, path, query, b, s, m, staffToken);
      if (path.startsWith('/v1/merchant/payment-links') || path.startsWith('/v1/merchant/eta') || path.startsWith('/v1/merchant/verification')) {
        final r = _linksEtaRoute(method, path, query, b, s, m);
        if (!identical(r, _notFound)) return r;
      }
      switch (key) {
        case 'GET /v1/merchant':
          return _dashboard(s, m);
        case 'GET /v1/merchant/payments':
          return (s['payments'] as List)
              .cast<Map<String, dynamic>>()
              .where((p) => p['merchantId'] == m['id'])
              .toList()
              .reversed
              .take(int.tryParse(query['limit'] ?? '') ?? 50)
              .toList();
        case 'POST /v1/merchant/payment-intents':
          final amount = b!['amount'] as int;
          if (amount <= 0) throw _Err(400, 'invalid_amount', 'Amount must be positive');
          final id = _id(s, 'i');
          final intent = {
            'id': id, 'merchantId': m['id'], 'amount': amount, 'note': b['note'], 'status': 'OPEN',
            'qr': 'swntq://pay/i/$id', 'expiresAt': DateTime.now().toUtc().add(const Duration(minutes: 5)).toIso8601String(),
          };
          (s['intents'] as Map)[id] = intent;
          _save(s);
          return intent;
        case 'POST /v1/demo/settle':
          return _settle(s, m);
      }
      final intentPath = RegExp(r'^/v1/merchant/payment-intents/([^/]+)$').firstMatch(path);
      if (intentPath != null) {
        final i = (s['intents'] as Map)[intentPath.group(1)] as Map<String, dynamic>?;
        if (i == null || i['merchantId'] != m['id']) throw _Err(404, 'not_found', 'Payment request not found');
        if (method == 'GET') return _intentView(i);
        if (method == 'DELETE') {
          if (i['status'] == 'OPEN') i['status'] = 'CANCELLED';
          _save(s);
          return null;
        }
      }
    }
    throw _Err(404, 'not_found', 'Not found: $key');
  }

  // ------------------------------------------------------------------ auth

  String _phone(String raw) {
    var p = raw.replaceAll(RegExp(r'[\s-]'), '');
    if (p.startsWith('+20')) p = '0${p.substring(3)}';
    if (p.startsWith('0020')) p = '0${p.substring(4)}';
    if (!RegExp(r'^01[0125]\d{8}$').hasMatch(p)) throw _Err(400, 'invalid_phone', 'Enter an Egyptian mobile number');
    return p;
  }

  Map<String, dynamic> _verify(Map<String, dynamic> b) {
    final phone = _phone(b['phone'] as String);
    if (b['code'] != otp) throw _Err(401, 'invalid_otp', 'The code is wrong or expired');
    final role = b['role'] as String;
    final s = _load();
    final users = s['users'] as Map;
    var u = users.values.cast<Map<String, dynamic>>().where((u) => u['phone'] == phone && u['role'] == role).firstOrNull;
    if (u == null) {
      final id = _id(s, 'u');
      u = {'id': id, 'phone': phone, 'role': role, 'fullName': null, 'pin': null, 'balance': 0, 'wrongPins': 0};
      users[id] = u;
      _save(s);
    }
    return _session(u);
  }

  Map<String, dynamic> _session(Map<String, dynamic> u) =>
      {'accessToken': 'demo.${u['id']}', 'refreshToken': 'demo.${u['id']}', 'hasPin': u['pin'] != null};

  String? _userFromToken(String? token) => token != null && token.startsWith('demo.') ? token.substring(5) : null;

  Map<String, dynamic> _me(Map<String, dynamic> u) => {
        'userId': u['id'], 'phone': u['phone'], 'fullName': u['fullName'], 'role': u['role'],
        'kycTier': (u['kycTier'] as int?) ?? 1, 'hasPin': u['pin'] != null,
      };

  void _checkPin(Map<String, dynamic> s, Map<String, dynamic> u, String pin) {
    final lockedUntil = u['pinLockedUntil'] as String?;
    if (lockedUntil != null && DateTime.parse(lockedUntil).isAfter(DateTime.now())) {
      throw _Err(403, 'pin_locked', 'Too many wrong PINs. Try again later');
    }
    if (u['pin'] == pin) {
      u['wrongPins'] = 0;
      return;
    }
    u['wrongPins'] = ((u['wrongPins'] as int?) ?? 0) + 1;
    if ((u['wrongPins'] as int) >= 5) {
      u['wrongPins'] = 0;
      u['pinLockedUntil'] = DateTime.now().add(const Duration(minutes: 30)).toIso8601String();
    }
    _save(s);
    throw _Err(403, 'wrong_pin', 'Wrong PIN');
  }

  // ------------------------------------------------------------------ Egypt Post

  Map<String, dynamic> _link(Map<String, dynamic> s, Map<String, dynamic> u, Map<String, dynamic> b) {
    final nid = (b['nationalId'] as String).trim();
    final acc = (b['accountNumber'] as String).trim();
    if (!RegExp(r'^[23]\d{13}$').hasMatch(nid)) throw _Err(400, 'invalid_national_id', 'Enter the 14-digit national ID');
    final others = (s['links'] as Map).entries.where((e) => e.key != u['id'] && (e.value as Map)['nid'] == nid);
    final sameRole = others.where((e) => ((s['users'] as Map)[e.key] as Map)['role'] == u['role']);
    if (sameRole.isNotEmpty) throw _Err(400, 'national_id_in_use', 'This national ID is already linked to another account');
    if (!RegExp(r'^\d{10,16}$').hasMatch(acc)) throw _Err(422, 'invalid_account', 'Egypt Post account number must be 10 to 16 digits');
    final accounts = s['epAccounts'] as Map;
    final ref = 'EPA-$acc';
    accounts[ref] ??= {
      'number': acc,
      'mandate': acc.endsWith('0000') ? 'PENDING' : acc.endsWith('1111') ? 'REJECTED' : 'ACTIVE',
      'balance': acc.endsWith('9999') ? 1000 : 500000,
    };
    final link = {
      'accountRef': ref, 'accountMasked': '****${acc.substring(acc.length - 4)}',
      'mandateStatus': (accounts[ref] as Map)['mandate'], 'nid': nid,
    };
    (s['links'] as Map)[u['id']] = link;
    if (u['role'] == 'CUSTOMER' && link['mandateStatus'] == 'ACTIVE') u['kycTier'] = 2;
    _save(s);
    return link;
  }

  /// One call to Egypt Post that moves money: applies the mock's decline and timeout triggers.
  Future<void> _egyptPostCall(int amount) async {
    if (amount == declineAmount) throw _Err(422, 'egypt_post_declined', 'Egypt Post rejected the request (test amount EGP 13.13)');
    if (amount == timeoutAmount) {
      await Future<void>.delayed(egyptPostTimeout);
      throw _Err(503, 'partner_unavailable', 'Egypt Post did not answer (test amount EGP 99.99)');
    }
  }

  static int cashCollectionFee(int amount) => max(600, (amount * 7 + 5000) ~/ 10000 + 100);
  static int merchantFee(int amount) => (amount * merchantFeeBps + 5000) ~/ 10000;
  static int egyptPostShare(int fee) => (fee * egyptPostShareBps + 5000) ~/ 10000;

  Future<Map<String, dynamic>> _cash(Map<String, dynamic> s, Map<String, dynamic> u, int amount) async {
    if (amount <= 0) throw _Err(400, 'invalid_amount', 'Amount must be positive');
    final at = DateTime.now().toUtc().toIso8601String();
    u['balance'] = (u['balance'] as int) + amount;
    final ep = s['egyptPost'] as Map;
    ep['cashCollected'] = (ep['cashCollected'] as int) + amount;
    ep['cashFees'] = (ep['cashFees'] as int) + cashCollectionFee(amount);
    _line(s, u['id'] as String, {'type': 'CASH_TOPUP', 'side': 'CREDIT', 'amount': amount, 'at': at, 'description': null});
    _save(s);
    return {'status': 'CONFIRMED', 'amount': amount, 'balance': u['balance']};
  }

  // ------------------------------------------------------------------ payments

  Map<String, dynamic> _resolve(Map<String, dynamic> s, String qr) {
    final link = _linkIntentQr(s, qr);
    if (link != null) return _resolve(s, link);
    const prefix = 'swntq://pay/';
    if (!qr.startsWith(prefix)) throw _Err(400, 'invalid_qr', 'This is not an SWNTQ code');
    final rest = qr.substring(prefix.length);
    if (rest.startsWith('i/')) {
      final i = (s['intents'] as Map)[rest.substring(2)] as Map<String, dynamic>?;
      if (i == null) throw _Err(404, 'not_found', 'Payment request not found');
      if (_intentView(i)['status'] != 'OPEN') throw _Err(409, 'intent_not_payable', 'This payment request is no longer valid');
      final m = (s['merchants'] as Map)[i['merchantId']] as Map;
      return {
        'intentId': i['id'], 'merchantCode': m['staticQrCode'], 'merchantName': m['name'],
        'merchantCategory': m['category'], 'amount': i['amount'], 'note': i['note'],
      };
    }
    if (rest.startsWith('m/')) {
      final m = _merchantByCode(s, rest.substring(2));
      if (m == null) throw _Err(404, 'not_found', 'Merchant not found');
      return {'merchantCode': m['staticQrCode'], 'merchantName': m['name'], 'merchantCategory': m['category']};
    }
    throw _Err(400, 'invalid_qr', 'This is not an SWNTQ code');
  }

  Future<Map<String, dynamic>> _pay(Map<String, dynamic> s, Map<String, dynamic> u, Map<String, dynamic> b, String? idem) async {
    final idemKey = '${u['id']}:$idem';
    final done = (s['idem'] as Map)[idemKey];
    if (done != null) return (done as Map).cast();
    _checkPin(s, u, b['pin'] as String? ?? '');

    Map<String, dynamic> merchant;
    Map<String, dynamic>? intent;
    int amount;
    if (b['intentId'] != null) {
      intent = (s['intents'] as Map)[b['intentId']] as Map<String, dynamic>?;
      if (intent == null) throw _Err(404, 'not_found', 'Payment request not found');
      if (_intentView(intent)['status'] != 'OPEN') throw _Err(409, 'intent_not_payable', 'This payment request is no longer valid');
      merchant = ((s['merchants'] as Map)[intent['merchantId']] as Map).cast();
      amount = intent['amount'] as int;
    } else {
      final m = _merchantByCode(s, b['merchantCode'] as String? ?? '');
      if (m == null) throw _Err(404, 'not_found', 'Merchant not found');
      merchant = m;
      amount = (b['amount'] as int?) ?? 0;
    }
    if (amount <= 0) throw _Err(400, 'invalid_amount', 'Amount must be positive');
    final tier = (u['kycTier'] as int?) ?? 1;
    final perPayment = tier >= 2 ? 3000000 : 500000;
    if (amount > perPayment) throw _Err(422, 'limit_per_payment', 'Above your per-payment limit');

    final source = b['source'] as String? ?? (storedValue ? 'WALLET' : 'EGYPT_POST_ACCOUNT');
    if (source == 'WALLET' && !storedValue) throw _Err(422, 'stored_value_disabled', 'Pay from your Egypt Post account');
    int? balanceAfter;
    String? epRef;
    if (source == 'EGYPT_POST_ACCOUNT') {
      final link = (s['links'] as Map)[u['id']] as Map?;
      if (link == null) throw _Err(422, 'egypt_post_not_linked', 'Link your Egypt Post account first');
      if (link['mandateStatus'] != 'ACTIVE') throw _Err(422, 'mandate_not_active', 'Your debit authorization is not active yet');
      await _egyptPostCall(amount);
      final acc = (s['epAccounts'] as Map)[link['accountRef']] as Map;
      if ((acc['balance'] as int) < amount) throw _Err(422, 'insufficient_funds', 'Not enough balance in the Egypt Post account');
      acc['balance'] = (acc['balance'] as int) - amount;
      final ep = s['egyptPost'] as Map;
      ep['swntqAccount'] = (ep['swntqAccount'] as int) + amount;
      epRef = 'EPD-${s['seq']}${DateTime.now().millisecondsSinceEpoch % 100000}';
    } else {
      if ((u['balance'] as int) < amount) throw _Err(422, 'insufficient_funds', 'Not enough balance');
      u['balance'] = (u['balance'] as int) - amount;
      balanceAfter = u['balance'] as int;
    }

    final fee = merchantFee(amount);
    final share = egyptPostShare(fee);
    final paymentId = _id(s, 'p');
    if (intent != null) _onIntentPaid(s, intent, u, paymentId);
    merchant = ((s['merchants'] as Map)[merchant['id']] as Map).cast();
    merchant['pending'] = (merchant['pending'] as int) + amount - fee;
    intent?['status'] = 'PAID';
    final at = DateTime.now().toUtc().toIso8601String();
    final payerName = u['fullName'] as String? ?? u['phone'] as String;
    (s['payments'] as List).add({
      'id': paymentId, 'merchantId': merchant['id'], 'intentId': intent?['id'], 'amount': amount, 'fee': fee,
      'egyptPostShare': share, 'payerName': payerName, 'payerId': u['id'], 'source': source, 'at': at, 'egyptPostRef': epRef,
    });
    _line(s, u['id'] as String, {
      'type': 'PAYMENT', 'side': 'DEBIT', 'amount': amount, 'at': at, 'description': merchant['name'],
      'source': source,
    });
    (s['events'] as List).add({
      'seq': s['seq'], 'merchantId': merchant['id'], 'name': 'payment',
      'data': {'paymentId': paymentId, 'intentId': intent?['id'], 'amount': amount, 'payerName': payerName},
    });
    final receipt = {
      'paymentId': paymentId, 'amount': amount, 'fee': fee, 'merchantName': merchant['name'], 'source': source,
      'balanceAfter': balanceAfter, 'at': at, 'egyptPostRef': epRef,
    };
    (s['idem'] as Map)[idemKey] = receipt;
    _save(s);
    return receipt;
  }

  // ------------------------------------------------------------------ merchant

  Map<String, dynamic>? _merchantOf(Map<String, dynamic> s, String? uid) => (s['merchants'] as Map)
      .values
      .cast<Map<String, dynamic>>()
      .where((m) => m['ownerId'] == uid)
      .firstOrNull;

  Map<String, dynamic>? _merchantByCode(Map<String, dynamic> s, String code) =>
      (s['merchants'] as Map).values.cast<Map<String, dynamic>>().where((m) => m['staticQrCode'] == code).firstOrNull;

  Map<String, dynamic> _intentView(Map<String, dynamic> i) {
    final expired = i['status'] == 'OPEN' && DateTime.parse(i['expiresAt'] as String).isBefore(DateTime.now());
    return {...i, 'status': expired ? 'EXPIRED' : i['status']};
  }

  Map<String, dynamic> _dashboard(Map<String, dynamic> s, Map<String, dynamic> m) {
    final now = DateTime.now();
    final today = (s['payments'] as List).cast<Map<String, dynamic>>().where((p) {
      final at = DateTime.parse(p['at'] as String).toLocal();
      return p['merchantId'] == m['id'] && at.year == now.year && at.month == now.month && at.day == now.day;
    }).toList();
    final payouts = (s['payouts'] as List).cast<Map<String, dynamic>>().where((p) => p['merchantId'] == m['id']).toList();
    return {
      'merchant': {
        'id': m['id'], 'name': m['name'], 'category': m['category'], 'staticQrCode': m['staticQrCode'],
      },
      'staticQr': 'swntq://pay/m/${m['staticQrCode']}',
      'todayCount': today.length,
      'todayGross': today.fold<int>(0, (a, p) => a + (p['amount'] as int)),
      'todayFees': today.fold<int>(0, (a, p) => a + (p['fee'] as int)),
      'pendingBalance': m['pending'],
      'availableBalance': m['available'],
      'lastPayout': payouts.isEmpty ? null : payouts.last,
    };
  }

  /// Runs the next-working-day settlement now (the real job runs at 07:00 Cairo time on working days):
  /// pending becomes available, then it is paid out to the merchant's linked Egypt Post account.
  Future<Map<String, dynamic>> _settle(Map<String, dynamic> s, Map<String, dynamic> m) async {
    final settled = m['pending'] as int;
    m['available'] = (m['available'] as int) + settled;
    m['pending'] = 0;
    final link = (s['links'] as Map)[m['ownerId']] as Map?;
    Map<String, dynamic>? payout;
    String? payoutError;
    final amount = m['available'] as int;
    if (link != null && amount > 0) {
      try {
        await _egyptPostCall(amount);
        final acc = (s['epAccounts'] as Map)[link['accountRef']] as Map;
        acc['balance'] = (acc['balance'] as int) + amount;
        final ep = s['egyptPost'] as Map;
        ep['swntqAccount'] = (ep['swntqAccount'] as int) - amount;
        m['available'] = 0;
        payout = {
          'merchantId': m['id'], 'amount': amount, 'destination': link['accountMasked'],
          'at': DateTime.now().toUtc().toIso8601String(),
        };
        (s['payouts'] as List).add(payout);
      } on _Err catch (e) {
        payoutError = e.code;
      }
    }
    _save(s);
    return {'settled': settled, 'payout': payout, 'payoutError': payoutError, 'linked': link != null};
  }

  void _line(Map<String, dynamic> s, String uid, Map<String, dynamic> line) {
    final lines = s['lines'] as Map;
    (lines[uid] ??= <dynamic>[]) as List;
    (lines[uid] as List).add(line);
  }
}

class _Err implements Exception {
  _Err(this.status, this.code, this.message);
  final int status;
  final String code;
  final String message;
}
