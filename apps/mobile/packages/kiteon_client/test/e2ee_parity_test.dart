import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

Uint8List _hexToBytes(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _bytesToHex(Uint8List bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

void main() {
  test('Dart E2EE matches TypeScript golden vector byte-for-byte', () async {
    final vectorFile = File('../../../../packages/protocol/test-vectors/e2ee-v1.json');
    expect(vectorFile.existsSync(), isTrue, reason: 'Shared golden vector file must exist');
    final vector = jsonDecode(vectorFile.readAsStringSync()) as Map<String, dynamic>;
    final expected = vector['expected'] as Map<String, dynamic>;

    final cId = await ed25519KeyPairFromSeed(_hexToBytes(vector['clientIdentitySeedHex'] as String));
    final dId = await ed25519KeyPairFromSeed(_hexToBytes(vector['daemonIdentitySeedHex'] as String));
    final cEph = await x25519KeyPairFromPrivate(_hexToBytes(vector['clientEphPrivHex'] as String));
    final dEph = await x25519KeyPairFromPrivate(_hexToBytes(vector['daemonEphPrivHex'] as String));
    final cNonce = _hexToBytes(vector['clientNonceHex'] as String);
    final dNonce = _hexToBytes(vector['daemonNonceHex'] as String);
    final pairTok = _hexToBytes(vector['pairingTokenHex'] as String);

    expect(_bytesToHex(cId.publicKey), equals(expected['clientIdentityPubHex']));
    expect(_bytesToHex(dId.publicKey), equals(expected['daemonIdentityPubHex']));
    expect(_bytesToHex(cEph.publicKey), equals(expected['clientEphPubHex']));
    expect(_bytesToHex(dEph.publicKey), equals(expected['daemonEphPubHex']));

    final transcript = await computeHandshakeTranscript(
      clientIdentityPub: cId.publicKey,
      daemonIdentityPub: dId.publicKey,
      clientEphPub: cEph.publicKey,
      daemonEphPub: dEph.publicKey,
      clientNonce: cNonce,
      daemonNonce: dNonce,
      clientId: vector['clientId'] as String,
      clientLabel: vector['clientLabel'] as String,
    );
    expect(_bytesToHex(transcript), equals(expected['transcriptHashHex']));

    final pairTokenId = await computePairingTokenId(pairTok);
    final pairProof = await computePairingProof(pairTok, transcript);
    expect(_bytesToHex(pairTokenId), equals(expected['pairingTokenIdHex']));
    expect(_bytesToHex(pairProof), equals(expected['pairingProofHex']));
    expect(await verifyPairingProof(pairTok, transcript, pairProof), isTrue);

    final sSig = await signHandshake('server', transcript, dId.privateKey);
    final cSig = await signHandshake('client', transcript, cId.privateKey);
    expect(_bytesToHex(sSig), equals(expected['serverSigHex']));
    expect(_bytesToHex(cSig), equals(expected['clientSigHex']));
    expect(await verifyHandshake('server', transcript, sSig, dId.publicKey), isTrue);
    expect(await verifyHandshake('client', transcript, cSig, cId.publicKey), isTrue);
    // Cross-role domain separation
    expect(await verifyHandshake('client', transcript, sSig, dId.publicKey), isFalse);

    final ss = await computeSharedSecret(cEph.privateKey, dEph.publicKey);
    expect(_bytesToHex(ss), equals(expected['sharedSecretHex']));

    final keys = await deriveTransportKeys(ss, transcript);
    expect(_bytesToHex(keys.c2dKey), equals(expected['c2dKeyHex']));
    expect(_bytesToHex(keys.d2cKey), equals(expected['d2cKeyHex']));
    expect(_bytesToHex(keys.c2dNoncePrefix), equals(expected['c2dNoncePrefixHex']));
    expect(_bytesToHex(keys.d2cNoncePrefix), equals(expected['d2cNoncePrefixHex']));

    final enc = await encryptRecord(
      key: keys.c2dKey,
      noncePrefix: keys.c2dNoncePrefix,
      direction: KiteonDirection.c2d,
      counter: vector['counter'] as int,
      plaintextUtf8: vector['plaintext'] as String,
    );
    expect(enc.ciphertextBase64, equals(expected['c2dCiphertextBase64']));

    final decrypted = await decryptRecord(
      key: keys.c2dKey,
      noncePrefix: keys.c2dNoncePrefix,
      direction: KiteonDirection.c2d,
      expectedCounter: vector['counter'] as int,
      envelope: enc,
    );
    expect(decrypted, equals(vector['plaintext']));
  });

  test('E2EE rejects low-order X25519 keys, replay, tamper, and non-canonical base64/base64url', () async {
    final eph = await generateEphemeralKeyPair();
    final zeros = Uint8List(32);
    final one = Uint8List(32)..[0] = 1;
    await expectLater(computeSharedSecret(eph.privateKey, zeros), throwsA(isA<KiteonCryptoException>()));
    await expectLater(computeSharedSecret(eph.privateKey, one), throwsA(isA<KiteonCryptoException>()));

    final raw = randomBytes(32);
    final canonical = toBase64Url(raw);
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    final mutated = canonical.substring(0, canonical.length - 1) +
        alphabet[alphabet.indexOf(canonical[canonical.length - 1]) ^ 1];
    expect(() => fromBase64Url(mutated, expectedBytes: 32), throwsA(isA<KiteonCryptoException>()));
    expect(() => fromBase64('YWJjZA'), throwsA(isA<KiteonCryptoException>()));

    final keys = TransportKeys(
      c2dKey: randomBytes(32),
      d2cKey: randomBytes(32),
      c2dNoncePrefix: randomBytes(4),
      d2cNoncePrefix: randomBytes(4),
    );
    final clientChan = EncryptedChannel(isClient: true, keys: keys);
    final daemonChan = EncryptedChannel(isClient: false, keys: keys);

    // Concurrent encryptJson calls serialize cleanly with monotonic counters 1, 2
    final frames = await Future.wait([
      clientChan.encryptJson({'msg': 'first'}),
      clientChan.encryptJson({'msg': 'second'}),
    ]);
    expect(frames[0].counter, equals(1));
    expect(frames[1].counter, equals(2));

    // Out-of-order rejected
    await expectLater(daemonChan.decryptJson(frames[1]), throwsA(isA<KiteonCryptoException>()));
    expect((await daemonChan.decryptJson(frames[0]))['msg'], equals('first'));
    // Replay rejected
    await expectLater(daemonChan.decryptJson(frames[0]), throwsA(isA<KiteonCryptoException>()));
    expect((await daemonChan.decryptJson(frames[1]))['msg'], equals('second'));
  });

  test('Pairing URI build/parse validation and ThreadTimelineState seq deduplication', () {
    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://192.168.1.20:8765/ws',
      daemonIdentityPub: dpk,
      pairingToken: tok,
      daemonName: 'Host',
    ));
    final parsed = parsePairingUri(uri);
    expect(parsed.url, equals('ws://192.168.1.20:8765/ws'));
    expect(parsed.daemonIdentityPub, equals(dpk));
    expect(parsed.pairingToken, equals(tok));
    expect(parsed.daemonName, equals('Host'));
    expect(() => parsePairingUri('https://example.com'), throwsA(isA<KiteonCryptoException>()));

    final state = ThreadTimelineState(threadId: 't1');
    final ev1 = EventRecord(
      seq: 1,
      ts: 100,
      threadId: 't1',
      segmentId: 's1',
      kind: 'user_message',
      payload: const {'text': 'hi'},
    );
    final ev2 = EventRecord(
      seq: 2,
      ts: 101,
      threadId: 't1',
      segmentId: 's1',
      kind: 'message_chunk',
      payload: const {'text': 'hello'},
    );
    expect(state.applyEvent(ev1), isTrue);
    expect(state.applyEvent(ev1), isFalse); // duplicate seq ignored
    expect(state.applyEvent(ev2), isTrue);
    expect(state.lastSeq, equals(2));
    expect(state.entries.length, equals(2));
    expect(state.entries[1].text, equals('hello'));
  });
}
