import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'config.dart';
import 'demo/demo.dart';
import 'device_keys.dart';

/// An error the backend returned. [code] is stable (e.g. "insufficient_funds") and is what the UI translates.
class ApiException implements Exception {
  ApiException(this.status, this.code, this.message);
  final int status;
  final String code;
  final String message;
  @override
  String toString() => '$code: $message';
}

enum AppRole { customer, merchant }

/// Talks to the SWNTQ backend: sessions, token refresh, signed money requests.
class ApiClient extends ChangeNotifier {
  ApiClient({required this.role, SecretStore? store, http.Client? httpClient, String? baseUrl})
      : _store = store ?? (AppConfig.demo ? Demo.secrets(role.name) : SecureSecretStore()),
        _http = httpClient ?? (AppConfig.demo ? Demo.backend : http.Client()),
        baseUrl = baseUrl ?? AppConfig.apiBaseUrl {
    keys = DeviceKeys(_store);
  }

  final AppRole role;
  final SecretStore _store;
  final http.Client _http;
  final String baseUrl;
  late final DeviceKeys keys;
  String? _access;
  String? _refresh;
  bool hasPin = false;

  static const _refreshKey = 'swntq.session.refresh';
  String get _roleName => role == AppRole.customer ? 'CUSTOMER' : 'MERCHANT';
  bool get signedIn => _refresh != null;

  /// The built-in test backend, when this is the browser demo.
  DemoBackend? get demoBackend => _http is DemoBackend ? _http : null;
  String? get accessToken => _access;

  /// Restores a saved session at app start. Returns true if the user is signed in.
  Future<bool> restore() async {
    await keys.ensure();
    _refresh = await _store.read(_refreshKey);
    if (_refresh == null) return false;
    try {
      await _doRefresh();
      return true;
    } on ApiException {
      await signOutLocal();
      return false;
    }
  }

  // ------------------------------------------------------------------ sign-in

  /// Returns the dev code in development builds (the backend only echoes it with OTP_DEV_ECHO=true).
  Future<String?> requestOtp(String phone) async {
    final r = await _send('POST', '/v1/auth/otp/request', body: {'phone': phone}, auth: false);
    return r['devCode'] as String?;
  }

  Future<void> verifyOtp(String phone, String code) async {
    await keys.ensure();
    final r = await _send('POST', '/v1/auth/otp/verify', auth: false, body: {
      'phone': phone,
      'code': code,
      'role': _roleName,
      'devicePublicKey': keys.publicKeyBase64(),
      'deviceName': defaultTargetPlatform.name,
    });
    await _takeSession(r);
  }

  Future<void> setPin(String pin, {String? currentPin}) async {
    await _send('PUT', '/v1/auth/pin', body: {'pin': pin, 'currentPin': ?currentPin});
    hasPin = true;
    notifyListeners();
  }

  Future<Map<String, dynamic>> me() async => await _send('GET', '/v1/me') as Map<String, dynamic>;
  Future<void> setName(String name) => _send('PUT', '/v1/me', body: {'fullName': name});

  Future<void> signOut() async {
    try {
      await _send('POST', '/v1/auth/sign-out');
    } catch (_) {}
    await signOutLocal();
  }

  Future<void> signOutLocal() async {
    _access = null;
    _refresh = null;
    await _store.delete(_refreshKey);
    notifyListeners();
  }

  // ------------------------------------------------------------------ requests

  Future<dynamic> get(String path) => _send('GET', path);
  Future<dynamic> post(String path, Object body) => _send('POST', path, body: body);
  Future<dynamic> put(String path, Object body) => _send('PUT', path, body: body);
  Future<dynamic> delete(String path) => _send('DELETE', path);

  /// A money-moving request: idempotent and signed with the device key.
  /// Pass the same [idempotencyKey] when retrying the same action so it is never applied twice.
  Future<dynamic> signedPost(String path, Object body, {String? idempotencyKey}) =>
      _send('POST', path, body: body, idempotencyKey: idempotencyKey ?? const Uuid().v4(), sign: true);

  Uri uri(String path) => Uri.parse('$baseUrl$path');
  Map<String, String> authHeaders() => {
        if (_access != null) 'Authorization': 'Bearer $_access',
        'X-Staff-Token': ?staffToken,
      };

  /// Point of sale: the staff member signed in with their PIN on a shared device (null: the owner).
  String? staffToken;

  Future<dynamic> _send(
    String method,
    String path, {
    Object? body,
    bool auth = true,
    String? idempotencyKey,
    bool sign = false,
    bool retried = false,
  }) async {
    final raw = body == null ? null : jsonEncode(body);
    final req = http.Request(method, uri(path));
    req.headers['Accept'] = 'application/json';
    if (raw != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = raw;
    }
    if (auth) req.headers.addAll(authHeaders());
    if (idempotencyKey != null) req.headers['Idempotency-Key'] = idempotencyKey;
    if (sign) {
      await keys.ensure();
      req.headers['X-Device-Signature'] = keys.sign(method, path, idempotencyKey!, utf8.encode(raw ?? ''));
    }

    final http.Response res;
    try {
      res = await http.Response.fromStream(await _http.send(req).timeout(const Duration(seconds: 15)));
    } on TimeoutException {
      throw ApiException(0, 'network_timeout', 'The connection timed out');
    } catch (e) {
      throw ApiException(0, 'network_error', 'No connection to SWNTQ');
    }

    if (res.statusCode == 401 && auth && !retried && _refresh != null) {
      await _doRefresh();
      return _send(method, path,
          body: body, auth: auth, idempotencyKey: idempotencyKey, sign: sign, retried: true);
    }
    final text = utf8.decode(res.bodyBytes);
    final decoded = text.isEmpty ? <String, dynamic>{} : jsonDecode(text);
    if (res.statusCode >= 400) {
      final err = decoded is Map ? decoded['error'] as Map? : null;
      throw ApiException(res.statusCode, err?['code'] as String? ?? 'http_${res.statusCode}',
          err?['message'] as String? ?? 'Request failed');
    }
    return decoded;
  }

  Future<void> _doRefresh() async {
    final r = await _send('POST', '/v1/auth/refresh', body: {'refreshToken': _refresh}, auth: false);
    await _takeSession(r);
  }

  Future<void> _takeSession(dynamic r) async {
    _access = r['accessToken'] as String;
    _refresh = r['refreshToken'] as String;
    hasPin = r['hasPin'] as bool? ?? false;
    await _store.write(_refreshKey, _refresh!);
    notifyListeners();
  }
}
