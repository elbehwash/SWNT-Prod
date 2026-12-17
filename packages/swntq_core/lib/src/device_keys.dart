import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:pointycastle/export.dart';

/// Abstracts where secrets live so tests can use memory instead of the phone's keystore.
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Android Keystore / iOS Keychain backed storage.
class SecureSecretStore implements SecretStore {
  final _s = const FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
}

class MemorySecretStore implements SecretStore {
  final Map<String, String> _m = {};
  @override
  Future<String?> read(String key) async => _m[key];
  @override
  Future<void> write(String key, String value) async => _m[key] = value;
  @override
  Future<void> delete(String key) async => _m.remove(key);
}

/// The device's signing key (ECDSA P-256). The server registers the public key at sign-in and checks
/// every payment and top-up against it, so a stolen access token alone cannot move money.
///
/// MVP: the private key is stored encrypted by the OS keystore through flutter_secure_storage.
/// Before the pilot: generate it inside the secure hardware (Android StrongBox / iOS Secure Enclave)
/// through a platform channel so it can never be exported.
class DeviceKeys {
  DeviceKeys(this._store);

  static const _keyName = 'swntq.device.private_key';
  static final _domain = ECDomainParameters('secp256r1');
  final SecretStore _store;
  ECPrivateKey? _private;
  ECPublicKey? _public;

  Future<void> ensure() async {
    if (_private != null) return;
    final saved = await _store.read(_keyName);
    if (saved != null) {
      final d = BigInt.parse(saved, radix: 16);
      _private = ECPrivateKey(d, _domain);
      _public = ECPublicKey(_domain.G * d, _domain);
      return;
    }
    final gen = ECKeyGenerator()
      ..init(ParametersWithRandom(ECKeyGeneratorParameters(_domain), _secureRandom()));
    final pair = gen.generateKeyPair();
    _private = pair.privateKey;
    _public = pair.publicKey;
    await _store.write(_keyName, _private!.d!.toRadixString(16));
  }

  Future<void> reset() async {
    await _store.delete(_keyName);
    _private = null;
    _public = null;
  }

  /// X.509 SubjectPublicKeyInfo, base64: the format the backend expects.
  String publicKeyBase64() {
    final q = _public!.Q!;
    const prefix = [
      0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, //
      0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
    ];
    return base64.encode([...prefix, ..._fixed(q.x!.toBigInteger()!), ..._fixed(q.y!.toBigInteger()!)]);
  }

  /// Signs METHOD\nPATH\nIDEMPOTENCY-KEY\nhex(sha256(body)) and returns a base64 DER signature.
  String sign(String method, String path, String idempotencyKey, List<int> body) {
    final text = '${method.toUpperCase()}\n$path\n$idempotencyKey\n${sha256Hex(body)}';
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64)) // deterministic (RFC 6979)
      ..init(true, PrivateKeyParameter<ECPrivateKey>(_private!));
    final sig = signer.generateSignature(Uint8List.fromList(utf8.encode(text))) as ECSignature;
    return base64.encode(_der(sig.r, sig.s));
  }

  static String sha256Hex(List<int> bytes) =>
      SHA256Digest().process(Uint8List.fromList(bytes)).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static SecureRandom _secureRandom() {
    final r = Random.secure();
    return FortunaRandom()..seed(KeyParameter(Uint8List.fromList(List.generate(32, (_) => r.nextInt(256)))));
  }

  static List<int> _fixed(BigInt v) {
    final out = List<int>.filled(32, 0);
    var x = v;
    for (var i = 31; i >= 0; i--) {
      out[i] = (x & BigInt.from(0xff)).toInt();
      x = x >> 8;
    }
    return out;
  }

  static List<int> _derInt(BigInt v) {
    var bytes = _fixed(v);
    while (bytes.length > 1 && bytes[0] == 0) {
      bytes = bytes.sublist(1);
    }
    if (bytes[0] & 0x80 != 0) bytes = [0, ...bytes];
    return [0x02, bytes.length, ...bytes];
  }

  static List<int> _der(BigInt r, BigInt s) {
    final body = [..._derInt(r), ..._derInt(s)];
    return [0x30, body.length, ...body];
  }
}
