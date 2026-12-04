import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart' show DartAesGcm, DartCryptography;
import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

/// Test-only Cryptography subclass returning a non-DartAesGcm wrapper so
/// `_isNativeAesGcmActive` evaluates true and exercises the 64 KiB JSON-only
/// isolate offload path without requiring Flutter platform plugins.
class _WrappedAesGcm extends AesGcm {
  _WrappedAesGcm(this._inner) : super.constructor();
  final DartAesGcm _inner;

  @override
  int get secretKeyLength => _inner.secretKeyLength;

  @override
  int get nonceLength => _inner.nonceLength;

  @override
  MacAlgorithm get macAlgorithm => _inner.macAlgorithm;

  @override
  Future<SecretBox> encrypt(
    List<int> clearText, {
    required SecretKey secretKey,
    List<int>? nonce,
    List<int> aad = const <int>[],
    Uint8List? possibleBuffer,
  }) =>
      _inner.encrypt(
        clearText,
        secretKey: secretKey,
        nonce: nonce,
        aad: aad,
        possibleBuffer: possibleBuffer,
      );

  @override
  Future<List<int>> decrypt(
    SecretBox secretBox, {
    required SecretKey secretKey,
    List<int> aad = const <int>[],
    Uint8List? possibleBuffer,
  }) =>
      _inner.decrypt(
        secretBox,
        secretKey: secretKey,
        aad: aad,
        possibleBuffer: possibleBuffer,
      );

  @override
  Future<SecretKey> newSecretKey() => _inner.newSecretKey();

  @override
  Future<SecretKey> newSecretKeyFromBytes(List<int> bytes) =>
      _inner.newSecretKeyFromBytes(bytes);

  @override
  List<int> newNonce() => _inner.newNonce();
}

class _SimulatedNativeCryptography extends DartCryptography {
  @override
  AesGcm aesGcm({
    int secretKeyLength = 32,
    int nonceLength = 12,
  }) {
    if (secretKeyLength == 32 && nonceLength == 12) {
      return _WrappedAesGcm(DartAesGcm.with256bits());
    }
    return super.aesGcm(
      secretKeyLength: secretKeyLength,
      nonceLength: nonceLength,
    );
  }
}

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

  test('Large encrypted frames (4 MiB+) decrypt cleanly via background isolate without base64 StackOverflow and still reject non-canonical/tampered input',
      () async {
    // Strict canonical base64 / base64url edge cases
    expect(() => fromBase64(''), throwsA(isA<KiteonCryptoException>()));
    expect(() => fromBase64('===='), throwsA(isA<KiteonCryptoException>()));
    expect(() => fromBase64('A==='), throwsA(isA<KiteonCryptoException>()));
    expect(() => fromBase64('AA=A'), throwsA(isA<KiteonCryptoException>()));
    expect(() => fromBase64('AB=='), throwsA(isA<KiteonCryptoException>())); // non-zero bottom 4 bits
    expect(() => fromBase64('AAB='), throwsA(isA<KiteonCryptoException>())); // non-zero bottom 2 bits
    expect(() => fromBase64('AA\nA'), throwsA(isA<KiteonCryptoException>()));
    expect(fromBase64('AA=='), equals(Uint8List.fromList([0])));
    expect(fromBase64('AQ=='), equals(Uint8List.fromList([1])));
    expect(fromBase64('AAE='), equals(Uint8List.fromList([0, 1])));

    expect(() => fromBase64Url(''), throwsA(isA<KiteonCryptoException>()));
    expect(() => fromBase64Url('A'), throwsA(isA<KiteonCryptoException>())); // rem == 1 impossible
    expect(() => fromBase64Url('AA=='), throwsA(isA<KiteonCryptoException>())); // padding forbidden
    expect(() => fromBase64Url('AB'), throwsA(isA<KiteonCryptoException>())); // non-zero bottom 4 bits
    expect(() => fromBase64Url('AAB'), throwsA(isA<KiteonCryptoException>())); // non-zero bottom 2 bits
    expect(fromBase64Url('AA'), equals(Uint8List.fromList([0])));
    expect(fromBase64Url('AAE'), equals(Uint8List.fromList([0, 1])));

    // 4 MiB plaintext (~5.3 MiB base64 ciphertext) previously triggered RegExp StackOverflowError
    final keys = TransportKeys(
      c2dKey: randomBytes(32),
      d2cKey: randomBytes(32),
      c2dNoncePrefix: randomBytes(4),
      d2cNoncePrefix: randomBytes(4),
    );
    final daemonChan = EncryptedChannel(isClient: false, keys: keys);
    final clientChan = EncryptedChannel(isClient: true, keys: keys);

    final largeText = 'kiteon-large-sync-' * 240000; // ~4.3 MB
    final largeEnv = await daemonChan.encryptJson({'type': 'sync_batch', 'blob': largeText});
    expect(largeEnv.ciphertextBase64.length, greaterThan(4 * 1024 * 1024));

    // Tampered large frame (crossing isolate boundary) must fail auth without advancing recv counter
    final badCt = (largeEnv.ciphertextBase64[0] == 'A' ? 'B' : 'A') + largeEnv.ciphertextBase64.substring(1);
    final tamperedEnv = EncryptedEnvelope(
      version: largeEnv.version,
      counter: largeEnv.counter,
      ciphertextBase64: badCt,
    );
    await expectLater(clientChan.decryptJson(tamperedEnv), throwsA(anything));

    // Valid large frame still decrypts cleanly at counter 1 via background isolate
    final decoded = await clientChan.decryptJson(largeEnv);
    expect(decoded['type'], equals('sync_batch'));
    expect((decoded['blob']! as String).length, equals(largeText.length));

    // Subsequent small frame at counter 2 keeps strict monotonic ordering
    final smallEnv = await daemonChan.encryptJson({'type': 'event', 'seq': 2});
    final decodedSmall = await clientChan.decryptJson(smallEnv);
    expect(decodedSmall['seq'], equals(2));
  });

  test('P0 crypto fast-path (pre-derived pub keys) matches standard derivation bit-for-bit', () async {
    final id = await generateIdentityKeyPair();
    final ephA = await generateEphemeralKeyPair();
    final ephB = await generateEphemeralKeyPair();

    final ssSlow = await computeSharedSecret(ephA.privateKey, ephB.publicKey);
    final ssFast = await computeSharedSecret(
      ephA.privateKey,
      ephB.publicKey,
      myEphPub: ephA.publicKey,
    );
    expect(ssFast, equals(ssSlow));
    await expectLater(
      computeSharedSecret(ephA.privateKey, ephB.publicKey, myEphPub: Uint8List(16)),
      throwsA(isA<KiteonCryptoException>()),
    );

    final transcript = await computeHandshakeTranscript(
      clientIdentityPub: id.publicKey,
      daemonIdentityPub: id.publicKey,
      clientEphPub: ephA.publicKey,
      daemonEphPub: ephB.publicKey,
      clientNonce: randomBytes(32),
      daemonNonce: randomBytes(32),
      clientId: 'fast_path_client',
    );
    final sigSlow = await signHandshake('client', transcript, id.privateKey);
    final sigFast = await signHandshake(
      'client',
      transcript,
      id.privateKey,
      identityPub: id.publicKey,
    );
    expect(sigFast, equals(sigSlow));
    expect(await verifyHandshake('client', transcript, sigFast, id.publicKey), isTrue);
    await expectLater(
      signHandshake('client', transcript, id.privateKey, identityPub: Uint8List(8)),
      throwsA(isA<KiteonCryptoException>()),
    );
  });

  test('BackendCapabilitiesSnapshot round-trips JSON and rejects invalid grades/missing keys', () {
    final json = <String, Object?>{
      'schemaVersion': 1,
      'backendId': 'paseo',
      'displayName': 'Paseo Desktop Bridge',
      'continuityMode': 'live_desktop',
      'protocolSummary': 'Official @getpaseo/client',
      'deleteSemantics': 'archive',
      'verificationTier': 'gate0_verified',
      'capabilities': {
        'compliantAccess': {'level': 'native'},
        'sessionCrud': {'level': 'emulated', 'reason': 'Archive semantics'},
        'turnStreaming': {'level': 'native'},
        'losslessSync': {'level': 'emulated'},
        'liveDesktopContinuity': {'level': 'native'},
        'processTransparency': {'level': 'native'},
        'structuredDiff': {'level': 'native'},
        'permissionApproval': {'level': 'native'},
        'runtimeControls': {'level': 'native'},
        'imageAttachments': {'level': 'native'},
        'historyPagination': {'level': 'native'},
        'commandsAndContext': {'level': 'native'},
        'workspaceHierarchy': {'level': 'native'},
        'crossEngineHandoff': {'level': 'partial', 'reason': 'Same provider only'},
        'providerUsage': {'level': 'native'},
      },
    };
    final parsed = BackendCapabilitiesSnapshot.fromJson(json);
    expect(parsed.isLiveDesktop, isTrue);
    expect(parsed.deleteSemantics, equals(ThreadDeleteSemantics.archive));
    expect(parsed.verificationTier, equals(VerificationTier.gate0Verified));
    expect(parsed.capabilities.sessionCrud.level, equals(CapabilitySupportLevel.emulated));
    expect(parsed.capabilities.crossEngineHandoff.isSupported, isTrue);
    expect(BackendCapabilitiesSnapshot.fromJson(parsed.toJson()), equals(parsed));

    final noTier = Map<String, Object?>.from(json)..remove('verificationTier');
    expect(BackendCapabilitiesSnapshot.fromJson(noTier).verificationTier, isNull);
    expect(
      () => BackendCapabilitiesSnapshot.fromJson({...json, 'verificationTier': 'bogus'}),
      throwsFormatException,
    );
    expect(
      () => BackendCapabilitiesSnapshot.fromJson({...json, 'verificationTier': 42}),
      throwsFormatException,
    );

    final aggJson = <String, Object?>{
      ...json,
      'backendId': 'aggregate',
      'displayName': 'Multi-Backend Hub (2 connectors)',
      'connectors': [
        {
          'connectorId': 'paseo',
          'displayName': 'Paseo Desktop Bridge',
          'status': 'online',
          'continuityMode': 'live_desktop',
          'protocolSummary': 'Official @getpaseo/client',
          'deleteSemantics': 'archive',
          'verificationTier': 'gate0_verified',
          'capabilities': json['capabilities'],
        },
        {
          'connectorId': 'acp',
          'displayName': 'Native ACP Host',
          'status': 'offline',
          'error': 'Offline',
          'continuityMode': 'headless_local',
          'protocolSummary': 'Standard ACP over stdio',
          'deleteSemantics': 'delete',
          'verificationTier': 'unverified_custom',
          'capabilities': json['capabilities'],
        },
      ],
    };
    final agg = BackendCapabilitiesSnapshot.fromJson(aggJson);
    expect(agg.isAggregated, isTrue);
    expect(agg.connectors!.length, equals(2));
    expect(agg.connectorById('paseo')!.isOnline, isTrue);
    expect(agg.connectorById('paseo')!.verificationTier, equals(VerificationTier.gate0Verified));
    expect(agg.connectorById('acp')!.isOnline, isFalse);
    expect(agg.connectorById('acp')!.verificationTier, equals(VerificationTier.unverifiedCustom));
    expect(BackendCapabilitiesSnapshot.fromJson(agg.toJson()), equals(agg));

    final eng = EngineDescriptor.fromJson({
      'id': 'kimi-acp',
      'name': 'Kimi CLI (ACP)',
      'verificationTier': 'unverified_custom',
      'capabilities': {
        'supportsImages': false,
        'supportsLoadSession': true,
        'requiresAuth': true,
        'authMethods': ['kimi_login'],
        'probedAt': 1700000000000,
      },
    });
    expect(eng.verificationTier, equals(VerificationTier.unverifiedCustom));
    expect(eng.capabilities?.supportsImages, isFalse);
    expect(eng.capabilities?.supportsLoadSession, isTrue);
    expect(eng.capabilities?.requiresAuth, isTrue);
    expect(eng.capabilities?.authMethods, equals(['kimi_login']));
    final engRoundTrip = EngineDescriptor.fromJson(eng.toJson());
    expect(engRoundTrip, equals(eng));
    expect(engRoundTrip.hashCode, equals(eng.hashCode));
    // Empty authMethods normalizes to null (TS parity)
    final emptyAuthCaps =
        EngineRuntimeCapabilities.fromJson(const {'authMethods': <String>[]});
    expect(emptyAuthCaps.authMethods, isNull);
    expect(emptyAuthCaps.toJson().containsKey('authMethods'), isFalse);

    // Reject missing capability key
    final brokenCaps = Map<String, Object?>.from(json['capabilities']! as Map<String, Object?>)
      ..remove('providerUsage');
    expect(
      () => BackendCapabilitiesSnapshot.fromJson({...json, 'capabilities': brokenCaps}),
      throwsFormatException,
    );
    // Reject unknown support level
    final badLevel = Map<String, Object?>.from(json['capabilities']! as Map<String, Object?>)
      ..['providerUsage'] = {'level': 'magic'};
    expect(
      () => BackendCapabilitiesSnapshot.fromJson({...json, 'capabilities': badLevel}),
      throwsFormatException,
    );
  });

  test('Dart E2EE matches edge-case golden vectors (64-bit counter, empty & UTF-8 clientLabel, c2d+d2c)', () async {
    final vectorFile = File('../../../../packages/protocol/test-vectors/e2ee-v1-edge-cases.json');
    expect(vectorFile.existsSync(), isTrue, reason: 'Shared edge-case golden vector file must exist');
    final bundle = jsonDecode(vectorFile.readAsStringSync()) as Map<String, dynamic>;
    final vectors = (bundle['vectors'] as List<dynamic>).cast<Map<String, dynamic>>();
    expect(vectors.length, equals(3));

    for (final vector in vectors) {
      final name = vector['name'] as String;
      final expected = vector['expected'] as Map<String, dynamic>;
      final cId = await ed25519KeyPairFromSeed(_hexToBytes(vector['clientIdentitySeedHex'] as String));
      final dId = await ed25519KeyPairFromSeed(_hexToBytes(vector['daemonIdentitySeedHex'] as String));
      final cEph = await x25519KeyPairFromPrivate(_hexToBytes(vector['clientEphPrivHex'] as String));
      final dEph = await x25519KeyPairFromPrivate(_hexToBytes(vector['daemonEphPrivHex'] as String));
      final cNonce = _hexToBytes(vector['clientNonceHex'] as String);
      final dNonce = _hexToBytes(vector['daemonNonceHex'] as String);
      final pairTok = _hexToBytes(vector['pairingTokenHex'] as String);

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
      expect(_bytesToHex(transcript), equals(expected['transcriptHashHex']), reason: name);
      expect(_bytesToHex(await computePairingProof(pairTok, transcript)), equals(expected['pairingProofHex']), reason: name);
      expect(_bytesToHex(await signHandshake('server', transcript, dId.privateKey)), equals(expected['serverSigHex']), reason: name);
      expect(_bytesToHex(await signHandshake('client', transcript, cId.privateKey)), equals(expected['clientSigHex']), reason: name);

      final ss = await computeSharedSecret(cEph.privateKey, dEph.publicKey);
      final keys = await deriveTransportKeys(ss, transcript);
      expect(_bytesToHex(keys.c2dKey), equals(expected['c2dKeyHex']), reason: name);
      expect(_bytesToHex(keys.d2cKey), equals(expected['d2cKeyHex']), reason: name);
      expect(_bytesToHex(keys.c2dNoncePrefix), equals(expected['c2dNoncePrefixHex']), reason: name);
      expect(_bytesToHex(keys.d2cNoncePrefix), equals(expected['d2cNoncePrefixHex']), reason: name);

      final counter = vector['counter'] as int;
      final plaintext = vector['plaintext'] as String;
      final encC2d = await encryptRecord(
        key: keys.c2dKey,
        noncePrefix: keys.c2dNoncePrefix,
        direction: KiteonDirection.c2d,
        counter: counter,
        plaintextUtf8: plaintext,
      );
      expect(encC2d.ciphertextBase64, equals(expected['c2dCiphertextBase64']), reason: name);
      expect(
        await decryptRecord(
          key: keys.c2dKey,
          noncePrefix: keys.c2dNoncePrefix,
          direction: KiteonDirection.c2d,
          expectedCounter: counter,
          envelope: encC2d,
        ),
        equals(plaintext),
        reason: name,
      );

      final encD2c = await encryptRecord(
        key: keys.d2cKey,
        noncePrefix: keys.d2cNoncePrefix,
        direction: KiteonDirection.d2c,
        counter: counter,
        plaintextUtf8: plaintext,
      );
      expect(encD2c.ciphertextBase64, equals(expected['d2cCiphertextBase64']), reason: name);
      expect(
        await decryptRecord(
          key: keys.d2cKey,
          noncePrefix: keys.d2cNoncePrefix,
          direction: KiteonDirection.d2c,
          expectedCounter: counter,
          envelope: encD2c,
        ),
        equals(plaintext),
        reason: name,
      );
    }
  });

  test('Dart E2EE hardening: strict pairing URI parity, non-int envelope version, >16MiB ciphertext guard, dispose zeroing, and native AES-GCM 64KiB isolate JSON branch', () async {
    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    for (final badV in const ['1.0', '1e0', '0x1', '01', '+1', ' 1 ']) {
      expect(
        () => parsePairingUri('kiteon://pair?v=${Uri.encodeQueryComponent(badV)}&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok'),
        throwsA(isA<KiteonCryptoException>()),
        reason: 'Must reject non-canonical version $badV',
      );
    }
    expect(
      () => parsePairingUri('kiteon://pair/extra?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri('kiteon://user@pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri('kiteon://pair:8080?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri('kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok#frag'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => parsePairingUri('kiteon://pair?v=1&url=ws%3A%2F%2F%2F127.0.0.1%3A8765%2Fws&dpk=$dpk&tok=$tok'),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => buildPairingUri(PairingUriData(
        version: 9,
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: dpk,
        pairingToken: tok,
      )),
      throwsA(isA<KiteonCryptoException>()),
    );

    // EncryptedEnvelope.fromJson throws KiteonCryptoException (not TypeError) on float v/n and oversized ct
    expect(
      () => EncryptedEnvelope.fromJson({'type': 'enc', 'v': 1.0, 'n': 1, 'ct': 'AAAA'}),
      throwsA(isA<KiteonCryptoException>()),
    );
    expect(
      () => EncryptedEnvelope.fromJson({'type': 'enc', 'v': 1, 'n': 1.5, 'ct': 'AAAA'}),
      throwsA(isA<KiteonCryptoException>()),
    );
    final hugeCt = 'A' * (kiteonMaxEncryptedCiphertextChars + 4);
    expect(
      () => EncryptedEnvelope.fromJson({'type': 'enc', 'v': 1, 'n': 1, 'ct': hugeCt}),
      throwsA(isA<KiteonCryptoException>()),
    );

    // Native AES-GCM active branch with >=64 KiB JSON payload offloads JSON decode cleanly
    final prevCrypto = Cryptography.instance;
    Cryptography.instance = _SimulatedNativeCryptography();
    try {
      final keys = TransportKeys(
        c2dKey: randomBytes(32),
        d2cKey: randomBytes(32),
        c2dNoncePrefix: randomBytes(4),
        d2cNoncePrefix: randomBytes(4),
      );
      final daemonChan = EncryptedChannel(isClient: false, keys: keys);
      final clientChan = EncryptedChannel(isClient: true, keys: keys);
      final payloadText = 'native-aes-gcm-json-isolate-' * 3000; // >64 KiB
      final env = await daemonChan.encryptJson({'type': 'sync_batch', 'data': payloadText});
      final decoded = await clientChan.decryptJson(env);
      expect(decoded['type'], equals('sync_batch'));
      expect((decoded['data']! as String).length, equals(payloadText.length));

      // dispose() zeroes key material and rejects subsequent operations
      clientChan.dispose();
      expect(keys.c2dKey.every((b) => b == 0), isTrue);
      expect(keys.d2cKey.every((b) => b == 0), isTrue);
      expect(keys.c2dNoncePrefix.every((b) => b == 0), isTrue);
      expect(keys.d2cNoncePrefix.every((b) => b == 0), isTrue);
      await expectLater(
        clientChan.encryptJson({'type': 'ping'}),
        throwsA(isA<KiteonCryptoException>()),
      );
      await expectLater(
        clientChan.decryptJson(env),
        throwsA(isA<KiteonCryptoException>()),
      );
    } finally {
      Cryptography.instance = prevCrypto;
    }
  });
}
