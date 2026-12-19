import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';
import 'package:swntq_core/swntq_core.dart';

void main() {
  test('money parses English and Arabic digits into piastres', () {
    expect(Money.parse('120.5'), 12050);
    expect(Money.parse('١٢٠٫٥٠'), 12050);
    expect(Money.parse('7'), 700);
    expect(Money.parse('1.234'), isNull);
    expect(Money.parse('abc'), isNull);
    expect(Money.format(12050), 'EGP 120.50');
  });

  test('device key signs in a format the backend verifies', () async {
    final keys = DeviceKeys(MemorySecretStore());
    await keys.ensure();
    final spki = base64.decode(keys.publicKeyBase64());
    expect(spki.length, 91); // P-256 SubjectPublicKeyInfo

    final sig = base64.decode(keys.sign('POST', '/v1/payments', 'key-123', utf8.encode('{"a":1}')));
    expect(sig[0], 0x30); // DER sequence

    // Verify with an independent decode of the DER signature and public key.
    final r = _readInt(sig, 2);
    final s = _readInt(sig, 2 + 2 + sig[3]);
    final domain = ECDomainParameters('secp256r1');
    final q = domain.curve.decodePoint(spki.sublist(26));
    final verifier = ECDSASigner(SHA256Digest())..init(false, PublicKeyParameter(ECPublicKey(q, domain)));
    final text = 'POST\n/v1/payments\nkey-123\n${DeviceKeys.sha256Hex(utf8.encode('{"a":1}'))}';
    expect(verifier.verifySignature(utf8.encode(text), ECSignature(r, s)), isTrue);
  });

  test('device key survives a restart', () async {
    final store = MemorySecretStore();
    final a = DeviceKeys(store);
    await a.ensure();
    final b = DeviceKeys(store);
    await b.ensure();
    expect(b.publicKeyBase64(), a.publicKeyBase64());
  });
}

BigInt _readInt(List<int> der, int at) {
  final len = der[at + 1];
  var v = BigInt.zero;
  for (final b in der.sublist(at + 2, at + 2 + len)) {
    v = (v << 8) | BigInt.from(b);
  }
  return v;
}
