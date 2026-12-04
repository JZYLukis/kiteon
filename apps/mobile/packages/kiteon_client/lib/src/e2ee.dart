import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart' show DartAesGcm;
import 'package:meta/meta.dart';

import 'protocol_types.dart';

const int kiteonKeyBytes = 32;
const int kiteonNonceBytes = 32;
const int kiteonSignatureBytes = 64;
const int kiteonPairingProofBytes = 32;
const int kiteonGcmTagBytes = 16;
const int kiteonNoncePrefixBytes = 4;
const int kiteonMaxFrameCounter = 9007199254740991; // 2^53 - 1 (JS MAX_SAFE_INTEGER parity)
const int kiteonMaxPairingUriLength = 4096;
const int kiteonMaxDaemonNameLength = 80;
const int kiteonMaxEncryptedCiphertextChars = 16 * 1024 * 1024;

final Uint8List _transcriptDomain = Uint8List.fromList(utf8.encode('kiteon-e2ee-v1-transcript'));
final Uint8List _serverAuthDomain = Uint8List.fromList(utf8.encode('kiteon-server-auth'));
final Uint8List _clientAuthDomain = Uint8List.fromList(utf8.encode('kiteon-client-auth'));
final Uint8List _pairIdDomain = Uint8List.fromList(utf8.encode('kiteon-pair-id'));
final Uint8List _pairAuthDomain = Uint8List.fromList(utf8.encode('kiteon-pair-auth'));
final Uint8List _hkdfInfo = Uint8List.fromList(utf8.encode('kiteon-e2ee-v1-keys'));
final Uint8List _relayChannelDomain = Uint8List.fromList(utf8.encode('kiteon-relay-channel-v1'));

// Offload pure-Dart AES-256-GCM decrypt + JSON parse to a worker isolate once
// the base64 ciphertext crosses 32 KiB (~24 KiB plaintext) so large sync_batch
// snapshots never block Flutter UI frames while small chunks stay zero-overhead.
const int _kIsolateDecryptBase64Threshold = 32768;
// When native platform crypto (e.g. FlutterCryptography) handles AES-256-GCM on
// the main isolate via hardware acceleration, only offload large JSON decoding.
const int _kIsolateJsonDecodeThreshold = 65536;

final Int8List _base64DecodeTable = _buildBase64Table(urlSafe: false);
final Int8List _base64UrlDecodeTable = _buildBase64Table(urlSafe: true);

Int8List _buildBase64Table({required bool urlSafe}) {
  final table = Int8List(128)..fillRange(0, 128, -1);
  for (var i = 0; i < 26; i++) {
    table[0x41 + i] = i; // A-Z
    table[0x61 + i] = 26 + i; // a-z
  }
  for (var i = 0; i < 10; i++) {
    table[0x30 + i] = 52 + i; // 0-9
  }
  if (urlSafe) {
    table[0x2D] = 62; // -
    table[0x5F] = 63; // _
  } else {
    table[0x2B] = 62; // +
    table[0x2F] = 63; // /
  }
  return table;
}

Cryptography? _cachedCryptoInstance;
late Ed25519 _cachedEd25519;
late X25519 _cachedX25519;
late Sha256 _cachedSha256;
late Hmac _cachedHmacSha256;
late Hkdf _cachedHkdf72;
late AesGcm _cachedAesGcm256;

void _ensureCryptoPrimitives() {
  final current = Cryptography.instance;
  if (identical(_cachedCryptoInstance, current)) return;
  _cachedCryptoInstance = current;
  _cachedEd25519 = current.ed25519();
  _cachedX25519 = current.x25519();
  _cachedSha256 = current.sha256();
  _cachedHmacSha256 = current.hmac(_cachedSha256);
  _cachedHkdf72 = Hkdf(hmac: _cachedHmacSha256, outputLength: 72);
  _cachedAesGcm256 = current.aesGcm(secretKeyLength: 32);
}

bool get _isNativeAesGcmActive {
  _ensureCryptoPrimitives();
  return _cachedAesGcm256 is! DartAesGcm &&
      !identical(Cryptography.instance, Cryptography.defaultInstance);
}

Ed25519 get _ed25519 {
  _ensureCryptoPrimitives();
  return _cachedEd25519;
}

X25519 get _x25519 {
  _ensureCryptoPrimitives();
  return _cachedX25519;
}

Sha256 get _sha256 {
  _ensureCryptoPrimitives();
  return _cachedSha256;
}

Hmac get _hmacSha256 {
  _ensureCryptoPrimitives();
  return _cachedHmacSha256;
}

Hkdf get _hkdf72 {
  _ensureCryptoPrimitives();
  return _cachedHkdf72;
}

AesGcm get _aesGcm256 {
  _ensureCryptoPrimitives();
  return _cachedAesGcm256;
}

final Random _secureRandom = Random.secure();

class KiteonCryptoException implements Exception {
  KiteonCryptoException(this.message);
  final String message;

  @override
  String toString() => 'KiteonCryptoException: $message';
}

@immutable
class RawKeyPair {
  const RawKeyPair({required this.publicKey, required this.privateKey});

  final Uint8List publicKey; // 32 bytes
  final Uint8List privateKey; // 32 bytes (Ed25519 seed or X25519 private scalar)

  String get publicKeyBase64Url => toBase64Url(publicKey);
  String get privateKeyBase64Url => toBase64Url(privateKey);
}

@immutable
class TransportKeys {
  const TransportKeys({
    required this.c2dKey,
    required this.d2cKey,
    required this.c2dNoncePrefix,
    required this.d2cNoncePrefix,
  });

  final Uint8List c2dKey; // 32 bytes
  final Uint8List d2cKey; // 32 bytes
  final Uint8List c2dNoncePrefix; // 4 bytes
  final Uint8List d2cNoncePrefix; // 4 bytes
}

@immutable
class EncryptedEnvelope {
  const EncryptedEnvelope({
    required this.version,
    required this.counter,
    required this.ciphertextBase64,
  });

  final int version;
  final int counter;
  final String ciphertextBase64;

  Map<String, Object?> toJson() => {
        'type': 'enc',
        'v': version,
        'n': counter,
        'ct': ciphertextBase64,
      };

  factory EncryptedEnvelope.fromJson(Map<String, Object?> json) {
    final type = json['type'];
    final v = json['v'];
    final n = json['n'];
    final ct = json['ct'];
    if (type != 'enc' || v is! int || v != kiteonProtocolVersion) {
      throw KiteonCryptoException('Unsupported encrypted envelope version');
    }
    if (n is! int || n < 1 || n > kiteonMaxFrameCounter) {
      throw KiteonCryptoException('Invalid encrypted envelope counter');
    }
    if (ct is! String ||
        ct.isEmpty ||
        ct.length > kiteonMaxEncryptedCiphertextChars) {
      throw KiteonCryptoException('Invalid encrypted envelope ciphertext');
    }
    return EncryptedEnvelope(version: v, counter: n, ciphertextBase64: ct);
  }
}

Uint8List randomBytes(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = _secureRandom.nextInt(256);
  }
  return out;
}

String toBase64Url(Uint8List bytes) {
  return base64Url.encode(bytes).replaceAll('=', '');
}

Uint8List fromBase64Url(String str, {int? expectedBytes}) {
  final len = str.length;
  final rem = len & 3;
  if (len == 0 || rem == 1) {
    throw KiteonCryptoException('Invalid base64url encoding');
  }
  final table = _base64UrlDecodeTable;
  final outLen = (len >> 2) * 3 + (rem == 0 ? 0 : rem - 1);
  final out = Uint8List(outLen);
  final fullEnd = len - rem;
  var o = 0;
  for (var i = 0; i < fullEnd; i += 4) {
    final c0 = str.codeUnitAt(i);
    final c1 = str.codeUnitAt(i + 1);
    final c2 = str.codeUnitAt(i + 2);
    final c3 = str.codeUnitAt(i + 3);
    if ((c0 | c1 | c2 | c3) >= 128) {
      throw KiteonCryptoException('Invalid base64url encoding');
    }
    final v0 = table[c0];
    final v1 = table[c1];
    final v2 = table[c2];
    final v3 = table[c3];
    if ((v0 | v1 | v2 | v3) < 0) {
      throw KiteonCryptoException('Invalid base64url encoding');
    }
    out[o++] = (v0 << 2) | (v1 >> 4);
    out[o++] = ((v1 & 0x0F) << 4) | (v2 >> 2);
    out[o++] = ((v2 & 0x03) << 6) | v3;
  }
  if (rem == 2) {
    final c0 = str.codeUnitAt(fullEnd);
    final c1 = str.codeUnitAt(fullEnd + 1);
    if ((c0 | c1) >= 128) {
      throw KiteonCryptoException('Invalid base64url encoding');
    }
    final v0 = table[c0];
    final v1 = table[c1];
    if ((v0 | v1) < 0) {
      throw KiteonCryptoException('Invalid base64url encoding');
    }
    // Enforce canonical encoding (bottom 4 unused bits must be zero).
    if ((v1 & 0x0F) != 0) {
      throw KiteonCryptoException('Non-canonical base64url encoding');
    }
    out[o++] = (v0 << 2) | (v1 >> 4);
  } else if (rem == 3) {
    final c0 = str.codeUnitAt(fullEnd);
    final c1 = str.codeUnitAt(fullEnd + 1);
    final c2 = str.codeUnitAt(fullEnd + 2);
    if ((c0 | c1 | c2) >= 128) {
      throw KiteonCryptoException('Invalid base64url encoding');
    }
    final v0 = table[c0];
    final v1 = table[c1];
    final v2 = table[c2];
    if ((v0 | v1 | v2) < 0) {
      throw KiteonCryptoException('Invalid base64url encoding');
    }
    // Enforce canonical encoding (bottom 2 unused bits must be zero).
    if ((v2 & 0x03) != 0) {
      throw KiteonCryptoException('Non-canonical base64url encoding');
    }
    out[o++] = (v0 << 2) | (v1 >> 4);
    out[o++] = ((v1 & 0x0F) << 4) | (v2 >> 2);
  }
  if (expectedBytes != null && out.length != expectedBytes) {
    throw KiteonCryptoException('Expected $expectedBytes bytes, got ${out.length}');
  }
  return out;
}

String toBase64(Uint8List bytes) => base64.encode(bytes);

Uint8List fromBase64(String str) {
  final len = str.length;
  if (len == 0 || (len & 3) != 0) {
    throw KiteonCryptoException('Invalid base64 encoding');
  }
  var pad = 0;
  if (str.codeUnitAt(len - 1) == 0x3D /* = */) {
    pad = 1;
    if (str.codeUnitAt(len - 2) == 0x3D /* = */) {
      pad = 2;
    }
  }
  final table = _base64DecodeTable;
  final outLen = (len >> 2) * 3 - pad;
  final out = Uint8List(outLen);
  final fullEnd = pad == 0 ? len : len - 4;
  var o = 0;
  for (var i = 0; i < fullEnd; i += 4) {
    final c0 = str.codeUnitAt(i);
    final c1 = str.codeUnitAt(i + 1);
    final c2 = str.codeUnitAt(i + 2);
    final c3 = str.codeUnitAt(i + 3);
    if ((c0 | c1 | c2 | c3) >= 128) {
      throw KiteonCryptoException('Invalid base64 encoding');
    }
    final v0 = table[c0];
    final v1 = table[c1];
    final v2 = table[c2];
    final v3 = table[c3];
    if ((v0 | v1 | v2 | v3) < 0) {
      throw KiteonCryptoException('Invalid base64 encoding');
    }
    out[o++] = (v0 << 2) | (v1 >> 4);
    out[o++] = ((v1 & 0x0F) << 4) | (v2 >> 2);
    out[o++] = ((v2 & 0x03) << 6) | v3;
  }
  if (pad == 1) {
    final c0 = str.codeUnitAt(fullEnd);
    final c1 = str.codeUnitAt(fullEnd + 1);
    final c2 = str.codeUnitAt(fullEnd + 2);
    if ((c0 | c1 | c2) >= 128) {
      throw KiteonCryptoException('Invalid base64 encoding');
    }
    final v0 = table[c0];
    final v1 = table[c1];
    final v2 = table[c2];
    if ((v0 | v1 | v2) < 0) {
      throw KiteonCryptoException('Invalid base64 encoding');
    }
    // Enforce canonical encoding (bottom 2 unused bits must be zero).
    if ((v2 & 0x03) != 0) {
      throw KiteonCryptoException('Non-canonical base64 encoding');
    }
    out[o++] = (v0 << 2) | (v1 >> 4);
    out[o++] = ((v1 & 0x0F) << 4) | (v2 >> 2);
  } else if (pad == 2) {
    final c0 = str.codeUnitAt(fullEnd);
    final c1 = str.codeUnitAt(fullEnd + 1);
    if ((c0 | c1) >= 128) {
      throw KiteonCryptoException('Invalid base64 encoding');
    }
    final v0 = table[c0];
    final v1 = table[c1];
    if ((v0 | v1) < 0) {
      throw KiteonCryptoException('Invalid base64 encoding');
    }
    // Enforce canonical encoding (bottom 4 unused bits must be zero).
    if ((v1 & 0x0F) != 0) {
      throw KiteonCryptoException('Non-canonical base64 encoding');
    }
    out[o++] = (v0 << 2) | (v1 >> 4);
  }
  return out;
}

bool timingSafeEqualBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

void _assertLength(Uint8List bytes, int expected, String label) {
  if (bytes.length != expected) {
    throw KiteonCryptoException('$label must be $expected bytes');
  }
}

Future<RawKeyPair> ed25519KeyPairFromSeed(Uint8List seed) async {
  _assertLength(seed, kiteonKeyBytes, 'Ed25519 seed');
  final kp = await _ed25519.newKeyPairFromSeed(seed);
  final pub = await kp.extractPublicKey();
  return RawKeyPair(
    publicKey: Uint8List.fromList(pub.bytes),
    privateKey: Uint8List.fromList(seed),
  );
}

Future<RawKeyPair> x25519KeyPairFromPrivate(Uint8List privateKey) async {
  _assertLength(privateKey, kiteonKeyBytes, 'X25519 private key');
  final kp = await _x25519.newKeyPairFromSeed(privateKey);
  final pub = await kp.extractPublicKey();
  return RawKeyPair(
    publicKey: Uint8List.fromList(pub.bytes),
    privateKey: Uint8List.fromList(privateKey),
  );
}

Future<RawKeyPair> generateIdentityKeyPair() => ed25519KeyPairFromSeed(randomBytes(kiteonKeyBytes));

Future<RawKeyPair> generateEphemeralKeyPair() => x25519KeyPairFromPrivate(randomBytes(kiteonKeyBytes));

Future<Uint8List> computeSharedSecret(
  Uint8List myEphPriv,
  Uint8List peerEphPub, {
  Uint8List? myEphPub,
}) async {
  _assertLength(myEphPriv, kiteonKeyBytes, 'X25519 private key');
  _assertLength(peerEphPub, kiteonKeyBytes, 'X25519 peer public key');
  final KeyPair kp;
  if (myEphPub != null) {
    _assertLength(myEphPub, kiteonKeyBytes, 'X25519 public key');
    kp = SimpleKeyPairData(
      myEphPriv,
      publicKey: SimplePublicKey(myEphPub, type: KeyPairType.x25519),
      type: KeyPairType.x25519,
    );
  } else {
    kp = await _x25519.newKeyPairFromSeed(myEphPriv);
  }
  final remote = SimplePublicKey(peerEphPub, type: KeyPairType.x25519);
  final SecretKey secret;
  try {
    secret = await _x25519.sharedSecretKey(keyPair: kp, remotePublicKey: remote);
  } catch (err) {
    throw KiteonCryptoException('Rejected invalid or low-order X25519 public key ($err)');
  }
  final bytes = Uint8List.fromList(await secret.extractBytes());
  var orAcc = 0;
  for (final b in bytes) {
    orAcc |= b;
  }
  if (orAcc == 0) {
    throw KiteonCryptoException('Rejected invalid or low-order X25519 public key (all-zero shared secret)');
  }
  return bytes;
}

Uint8List _encodeLengthPrefixedUtf8(String value, String label) {
  final bytes = utf8.encode(value);
  if (bytes.length > 0xffff) {
    throw KiteonCryptoException('$label exceeds uint16 UTF-8 byte length');
  }
  final out = Uint8List(2 + bytes.length);
  out[0] = (bytes.length >> 8) & 0xff;
  out[1] = bytes.length & 0xff;
  out.setRange(2, out.length, bytes);
  return out;
}

Future<Uint8List> computeHandshakeTranscript({
  required Uint8List clientIdentityPub,
  required Uint8List daemonIdentityPub,
  required Uint8List clientEphPub,
  required Uint8List daemonEphPub,
  required Uint8List clientNonce,
  required Uint8List daemonNonce,
  required String clientId,
  String clientLabel = '',
}) async {
  _assertLength(clientIdentityPub, kiteonKeyBytes, 'clientIdentityPub');
  _assertLength(daemonIdentityPub, kiteonKeyBytes, 'daemonIdentityPub');
  _assertLength(clientEphPub, kiteonKeyBytes, 'clientEphPub');
  _assertLength(daemonEphPub, kiteonKeyBytes, 'daemonEphPub');
  _assertLength(clientNonce, kiteonNonceBytes, 'clientNonce');
  _assertLength(daemonNonce, kiteonNonceBytes, 'daemonNonce');
  if (clientId.isEmpty) {
    throw KiteonCryptoException('clientId must be non-empty');
  }

  final builder = BytesBuilder(copy: false)
    ..add(_transcriptDomain)
    ..addByte((kiteonProtocolVersion >> 8) & 0xff)
    ..addByte(kiteonProtocolVersion & 0xff)
    ..add(clientIdentityPub)
    ..add(daemonIdentityPub)
    ..add(clientEphPub)
    ..add(daemonEphPub)
    ..add(clientNonce)
    ..add(daemonNonce)
    ..add(_encodeLengthPrefixedUtf8(clientId, 'clientId'))
    ..add(_encodeLengthPrefixedUtf8(clientLabel, 'clientLabel'));

  final digest = await _sha256.hash(builder.takeBytes());
  return Uint8List.fromList(digest.bytes);
}

Future<Uint8List> computePairingTokenId(Uint8List pairingTokenBytes) async {
  _assertLength(pairingTokenBytes, kiteonKeyBytes, 'pairingTokenBytes');
  final payload = BytesBuilder(copy: false)
    ..add(_pairIdDomain)
    ..add(pairingTokenBytes);
  final digest = await _sha256.hash(payload.takeBytes());
  return Uint8List.fromList(digest.bytes);
}

Future<Uint8List> computePairingProof(Uint8List pairingTokenBytes, Uint8List transcriptHash) async {
  _assertLength(pairingTokenBytes, kiteonKeyBytes, 'pairingTokenBytes');
  _assertLength(transcriptHash, 32, 'transcriptHash');
  final msg = BytesBuilder(copy: false)
    ..add(_pairAuthDomain)
    ..add(transcriptHash);
  final mac = await _hmacSha256.calculateMac(
    msg.takeBytes(),
    secretKey: SecretKey(pairingTokenBytes),
  );
  return Uint8List.fromList(mac.bytes);
}

Future<bool> verifyPairingProof(
  Uint8List pairingTokenBytes,
  Uint8List transcriptHash,
  Uint8List candidateProof,
) async {
  if (candidateProof.length != kiteonPairingProofBytes) return false;
  try {
    final expected = await computePairingProof(pairingTokenBytes, transcriptHash);
    return timingSafeEqualBytes(expected, candidateProof);
  } catch (_) {
    return false;
  }
}

Uint8List _handshakeRoleDomain(String role) {
  if (role == 'server') return _serverAuthDomain;
  if (role == 'client') return _clientAuthDomain;
  throw KiteonCryptoException('Invalid handshake role: $role');
}

Future<Uint8List> signHandshake(
  String role, // 'server' | 'client'
  Uint8List transcriptHash,
  Uint8List identityPriv, {
  Uint8List? identityPub,
}) async {
  _assertLength(transcriptHash, 32, 'transcriptHash');
  _assertLength(identityPriv, kiteonKeyBytes, 'Ed25519 private seed');
  final domain = _handshakeRoleDomain(role);
  final payload = BytesBuilder(copy: false)
    ..add(domain)
    ..add(transcriptHash);
  final KeyPair kp;
  if (identityPub != null) {
    _assertLength(identityPub, kiteonKeyBytes, 'Ed25519 public key');
    kp = SimpleKeyPairData(
      identityPriv,
      publicKey: SimplePublicKey(identityPub, type: KeyPairType.ed25519),
      type: KeyPairType.ed25519,
    );
  } else {
    kp = await _ed25519.newKeyPairFromSeed(identityPriv);
  }
  final sig = await _ed25519.sign(payload.takeBytes(), keyPair: kp);
  return Uint8List.fromList(sig.bytes);
}

Future<bool> verifyHandshake(
  String role, // 'server' | 'client'
  Uint8List transcriptHash,
  Uint8List signature,
  Uint8List identityPub,
) async {
  if (role != 'server' && role != 'client') {
    throw KiteonCryptoException('Invalid handshake role: $role');
  }
  if (transcriptHash.length != 32 ||
      signature.length != kiteonSignatureBytes ||
      identityPub.length != kiteonKeyBytes) {
    return false;
  }
  try {
    final domain = _handshakeRoleDomain(role);
    final payload = BytesBuilder(copy: false)
      ..add(domain)
      ..add(transcriptHash);
    final pub = SimplePublicKey(identityPub, type: KeyPairType.ed25519);
    return await _ed25519.verify(
      payload.takeBytes(),
      signature: Signature(signature, publicKey: pub),
    );
  } catch (_) {
    return false;
  }
}

Future<TransportKeys> deriveTransportKeys(Uint8List sharedSecret, Uint8List transcriptHash) async {
  _assertLength(sharedSecret, kiteonKeyBytes, 'sharedSecret');
  _assertLength(transcriptHash, 32, 'transcriptHash');
  final derived = await _hkdf72.deriveKey(
    secretKey: SecretKey(sharedSecret),
    nonce: transcriptHash,
    info: _hkdfInfo,
  );
  final okm = Uint8List.fromList(await derived.extractBytes());
  try {
    return TransportKeys(
      c2dKey: Uint8List.fromList(okm.sublist(0, 32)),
      d2cKey: Uint8List.fromList(okm.sublist(32, 64)),
      c2dNoncePrefix: Uint8List.fromList(okm.sublist(64, 68)),
      d2cNoncePrefix: Uint8List.fromList(okm.sublist(68, 72)),
    );
  } finally {
    okm.fillRange(0, okm.length, 0);
  }
}

Uint8List _buildGcmNonce(Uint8List prefix, int counter) {
  _assertLength(prefix, kiteonNoncePrefixBytes, 'noncePrefix');
  if (counter < 1 || counter > kiteonMaxFrameCounter) {
    throw KiteonCryptoException('Invalid frame counter: $counter');
  }
  final nonce = Uint8List(12);
  nonce.setRange(0, 4, prefix);
  final high = counter ~/ 0x100000000;
  final low = counter & 0xffffffff;
  final bd = ByteData.sublistView(nonce);
  bd.setUint32(4, high, Endian.big);
  bd.setUint32(8, low, Endian.big);
  return nonce;
}

Uint8List _buildAad(KiteonDirection dir, int counter) {
  return Uint8List.fromList(utf8.encode('kiteon-v$kiteonProtocolVersion|${dir.wireValue}|$counter'));
}

Future<EncryptedEnvelope> encryptRecord({
  required Uint8List key,
  required Uint8List noncePrefix,
  required KiteonDirection direction,
  required int counter,
  required String plaintextUtf8,
}) async {
  _assertLength(key, kiteonKeyBytes, 'AES-256-GCM key');
  final nonce = _buildGcmNonce(noncePrefix, counter);
  final aad = _buildAad(direction, counter);
  final secretBox = await _aesGcm256.encrypt(
    utf8.encode(plaintextUtf8),
    secretKey: SecretKey(key),
    nonce: nonce,
    aad: aad,
  );
  final combined = Uint8List(secretBox.cipherText.length + secretBox.mac.bytes.length);
  combined.setRange(0, secretBox.cipherText.length, secretBox.cipherText);
  combined.setRange(secretBox.cipherText.length, combined.length, secretBox.mac.bytes);
  return EncryptedEnvelope(
    version: kiteonProtocolVersion,
    counter: counter,
    ciphertextBase64: toBase64(combined),
  );
}

Future<String> decryptRecord({
  required Uint8List key,
  required Uint8List noncePrefix,
  required KiteonDirection direction,
  required int expectedCounter,
  required EncryptedEnvelope envelope,
}) async {
  _assertLength(key, kiteonKeyBytes, 'AES-256-GCM key');
  if (envelope.version != kiteonProtocolVersion) {
    throw KiteonCryptoException('Unsupported encrypted envelope version');
  }
  if (envelope.counter != expectedCounter) {
    throw KiteonCryptoException('Frame counter mismatch: expected $expectedCounter, got ${envelope.counter}');
  }
  if (envelope.ciphertextBase64.isEmpty ||
      envelope.ciphertextBase64.length > kiteonMaxEncryptedCiphertextChars) {
    throw KiteonCryptoException('Encrypted envelope ciphertext exceeds maximum size');
  }
  final combined = fromBase64(envelope.ciphertextBase64);
  if (combined.length < kiteonGcmTagBytes) {
    throw KiteonCryptoException('Ciphertext shorter than GCM tag');
  }
  final ctLen = combined.length - kiteonGcmTagBytes;
  final cipherText = Uint8List.sublistView(combined, 0, ctLen);
  final mac = Mac(Uint8List.sublistView(combined, ctLen));
  final nonce = _buildGcmNonce(noncePrefix, expectedCounter);
  final aad = _buildAad(direction, expectedCounter);

  final clearBytes = await _aesGcm256.decrypt(
    SecretBox(cipherText, nonce: nonce, mac: mac),
    secretKey: SecretKey(key),
    aad: aad,
  );
  return utf8.decode(clearBytes);
}

Map<String, Object?> _decodeJsonObject(String plain) {
  final decoded = jsonDecode(plain);
  if (decoded is! Map<Object?, Object?>) {
    throw KiteonCryptoException('Decrypted payload is not a JSON object');
  }
  return decoded.map((k, v) => MapEntry(k.toString(), v));
}

Future<Map<String, Object?>> _decodeJsonObjectInIsolate(String plain) {
  return Isolate.run(() => _decodeJsonObject(plain));
}

Future<Map<String, Object?>> _decryptAndDecodeJson({
  required Uint8List key,
  required Uint8List noncePrefix,
  required KiteonDirection direction,
  required int expectedCounter,
  required EncryptedEnvelope envelope,
}) async {
  final plain = await decryptRecord(
    key: key,
    noncePrefix: noncePrefix,
    direction: direction,
    expectedCounter: expectedCounter,
    envelope: envelope,
  );
  return _decodeJsonObject(plain);
}

// Top-level helper so the closure passed to Isolate.run has no enclosing
// instance (`this` / EncryptedChannel) in its lexical capture chain.
Future<Map<String, Object?>> _decryptAndDecodeJsonInIsolate({
  required Uint8List key,
  required Uint8List noncePrefix,
  required KiteonDirection direction,
  required int expectedCounter,
  required EncryptedEnvelope envelope,
}) {
  return Isolate.run(
    () => _decryptAndDecodeJson(
      key: key,
      noncePrefix: noncePrefix,
      direction: direction,
      expectedCounter: expectedCounter,
      envelope: envelope,
    ),
  );
}

/// Async-safe encrypted channel that strictly serializes send and receive
/// counter transitions so concurrent callers can never reuse or reorder nonces.
class EncryptedChannel {
  EncryptedChannel({required bool isClient, required TransportKeys keys})
      : _sendKey = isClient ? keys.c2dKey : keys.d2cKey,
        _sendPrefix = isClient ? keys.c2dNoncePrefix : keys.d2cNoncePrefix,
        _sendDir = isClient ? KiteonDirection.c2d : KiteonDirection.d2c,
        _recvKey = isClient ? keys.d2cKey : keys.c2dKey,
        _recvPrefix = isClient ? keys.d2cNoncePrefix : keys.c2dNoncePrefix,
        _recvDir = isClient ? KiteonDirection.d2c : KiteonDirection.c2d;

  final Uint8List _sendKey;
  final Uint8List _sendPrefix;
  final KiteonDirection _sendDir;
  final Uint8List _recvKey;
  final Uint8List _recvPrefix;
  final KiteonDirection _recvDir;

  int _sendCounter = 0;
  int _expectedRecvCounter = 1;
  bool _disposed = false;
  Future<void> _sendLock = Future<void>.value();
  Future<void> _recvLock = Future<void>.value();

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _sendKey.fillRange(0, _sendKey.length, 0);
    _recvKey.fillRange(0, _recvKey.length, 0);
    _sendPrefix.fillRange(0, _sendPrefix.length, 0);
    _recvPrefix.fillRange(0, _recvPrefix.length, 0);
  }

  Future<EncryptedEnvelope> encryptJson(Object payload) {
    return _enqueueSend(() async {
      if (_disposed) {
        throw KiteonCryptoException('EncryptedChannel has been disposed');
      }
      if (_sendCounter >= kiteonMaxFrameCounter) {
        throw KiteonCryptoException('Frame counter exhausted; rekey required');
      }
      final serialized = jsonEncode(payload);
      final nextCounter = _sendCounter + 1;
      final env = await encryptRecord(
        key: _sendKey,
        noncePrefix: _sendPrefix,
        direction: _sendDir,
        counter: nextCounter,
        plaintextUtf8: serialized,
      );
      _sendCounter = nextCounter;
      return env;
    });
  }

  Future<Map<String, Object?>> decryptJson(EncryptedEnvelope envelope) {
    return _enqueueRecv(() async {
      if (_disposed) {
        throw KiteonCryptoException('EncryptedChannel has been disposed');
      }
      final key = _recvKey;
      final prefix = _recvPrefix;
      final dir = _recvDir;
      final expectedCounter = _expectedRecvCounter;
      final Map<String, Object?> decoded;
      if (_isNativeAesGcmActive) {
        // Keep AES-256-GCM on the root isolate so native platform plugins
        // (e.g. FlutterCryptography -> BoringSSL / CryptoKit) hardware-accelerate
        // decryption, offloading only large JSON parsing to a worker isolate.
        final plain = await decryptRecord(
          key: key,
          noncePrefix: prefix,
          direction: dir,
          expectedCounter: expectedCounter,
          envelope: envelope,
        );
        decoded = plain.length >= _kIsolateJsonDecodeThreshold
            ? await _decodeJsonObjectInIsolate(plain)
            : _decodeJsonObject(plain);
      } else if (envelope.ciphertextBase64.length >=
          _kIsolateDecryptBase64Threshold) {
        decoded = await _decryptAndDecodeJsonInIsolate(
          key: key,
          noncePrefix: prefix,
          direction: dir,
          expectedCounter: expectedCounter,
          envelope: envelope,
        );
      } else {
        decoded = await _decryptAndDecodeJson(
          key: key,
          noncePrefix: prefix,
          direction: dir,
          expectedCounter: expectedCounter,
          envelope: envelope,
        );
      }
      _expectedRecvCounter += 1;
      return decoded;
    });
  }

  Future<T> _enqueueSend<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    _sendLock = _sendLock.then((_) async {
      try {
        completer.complete(await fn());
      } catch (err, st) {
        completer.completeError(err, st);
      }
    });
    return completer.future;
  }

  Future<T> _enqueueRecv<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    _recvLock = _recvLock.then((_) async {
      try {
        completer.complete(await fn());
      } catch (err, st) {
        completer.completeError(err, st);
      }
    });
    return completer.future;
  }
}

/// Derives the deterministic 256-bit unguessable relay channel ID matching
/// `@kiteon/protocol`'s `computeRelayChannelId`.
Future<String> computeRelayChannelId(Uint8List daemonIdentityPub) async {
  _assertLength(daemonIdentityPub, kiteonKeyBytes, 'daemonIdentityPub');
  final builder = BytesBuilder(copy: false)
    ..add(_relayChannelDomain)
    ..add(daemonIdentityPub);
  final digest = await _sha256.hash(builder.takeBytes());
  return toBase64Url(Uint8List.fromList(digest.bytes));
}

void _assertStrictWsUrl(String raw, String label) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(trimmed) || trimmed.contains('#')) {
    throw KiteonCryptoException('Invalid $label');
  }
  final Uri wsUri;
  try {
    wsUri = Uri.parse(trimmed);
  } on FormatException {
    throw KiteonCryptoException('Invalid $label');
  }
  if ((wsUri.scheme != 'ws' && wsUri.scheme != 'wss') ||
      wsUri.host.isEmpty ||
      wsUri.userInfo.isNotEmpty ||
      wsUri.hasFragment) {
    throw KiteonCryptoException('$label must be a valid ws:// or wss:// URL');
  }
  // Inspect raw authority because Dart Uri.parse normalizes `:0` to hasPort=false
  // and does not reject bare `@` in authority.
  final schemeSep = trimmed.indexOf('://');
  final afterScheme = trimmed.substring(schemeSep + 3);
  final authorityEnd = afterScheme.indexOf(RegExp(r'[/?#]'));
  final rawAuthority = authorityEnd == -1 ? afterScheme : afterScheme.substring(0, authorityEnd);
  if (rawAuthority.isEmpty) {
    throw KiteonCryptoException('$label must contain a non-empty host');
  }
  if (rawAuthority.contains('@')) {
    throw KiteonCryptoException('$label must not contain credentials or "@" in authority');
  }
  final String portCheckTarget;
  if (rawAuthority.startsWith('[')) {
    final closeBracket = rawAuthority.indexOf(']');
    if (closeBracket == -1) {
      throw KiteonCryptoException('Invalid $label');
    }
    portCheckTarget = rawAuthority.substring(closeBracket + 1);
  } else {
    portCheckTarget = rawAuthority;
  }
  final colonIdx = portCheckTarget.lastIndexOf(':');
  if (colonIdx != -1) {
    final portText = portCheckTarget.substring(colonIdx + 1);
    if (!RegExp(r'^[0-9]+$').hasMatch(portText)) {
      throw KiteonCryptoException('Invalid port in $label');
    }
    final portNum = int.tryParse(portText);
    if (portNum == null || portNum <= 0 || portNum > 65535) {
      throw KiteonCryptoException('Invalid port in $label');
    }
  } else if (wsUri.hasPort && (wsUri.port <= 0 || wsUri.port > 65535)) {
    throw KiteonCryptoException('Invalid port in $label');
  }
}

String? _sanitizeDaemonName(String? raw) {
  if (raw == null) return null;
  final clean = raw.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
  if (clean.isEmpty) return null;
  if (clean.length <= kiteonMaxDaemonNameLength) return clean;
  // Truncate safely without splitting UTF-16 surrogate pairs.
  var end = kiteonMaxDaemonNameLength;
  if (end > 0 && clean.codeUnitAt(end - 1) >= 0xD800 && clean.codeUnitAt(end - 1) <= 0xDBFF) {
    end -= 1;
  }
  return clean.substring(0, end).trimRight();
}

String buildPairingUri(PairingUriData data) {
  if (data.version != kiteonProtocolVersion) {
    throw KiteonCryptoException('Unsupported pairing URI version: ${data.version}');
  }
  _assertStrictWsUrl(data.url, 'pairing WebSocket URL');
  final cleanRelay = data.relayUrl?.trim();
  if (cleanRelay != null && cleanRelay.isNotEmpty) {
    _assertStrictWsUrl(cleanRelay, 'pairing relay URL');
  }
  final cleanName = _sanitizeDaemonName(data.daemonName);
  final params = <String, String>{
    'v': data.version.toString(),
    'url': data.url.trim(),
    'dpk': data.daemonIdentityPub,
    'tok': data.pairingToken,
    if (cleanName != null) 'name': cleanName,
    if (cleanRelay != null && cleanRelay.isNotEmpty) 'relay': cleanRelay,
  };
  return Uri(scheme: 'kiteon', host: 'pair', queryParameters: params).toString();
}

PairingUriData parsePairingUri(String rawUri) {
  final trimmed = rawUri.trim();
  if (trimmed.isEmpty || trimmed.length > kiteonMaxPairingUriLength) {
    throw KiteonCryptoException('Pairing URI exceeds maximum length or is empty');
  }
  final Uri uri;
  try {
    uri = Uri.parse(trimmed);
  } on FormatException {
    throw KiteonCryptoException('Invalid pairing URI syntax');
  }
  if (uri.scheme != 'kiteon' ||
      uri.host != 'pair' ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasFragment) {
    throw KiteonCryptoException('Pairing URI must start with kiteon://pair');
  }
  for (final key in const ['v', 'url', 'dpk', 'tok', 'name', 'relay']) {
    final values = uri.queryParametersAll[key];
    if (values != null && values.length > 1) {
      throw KiteonCryptoException('Duplicate query parameter "$key" in pairing URI');
    }
  }
  final rawV = uri.queryParameters['v'];
  if (rawV != '$kiteonProtocolVersion') {
    throw KiteonCryptoException('Unsupported pairing URI version: $rawV');
  }
  final url = (uri.queryParameters['url'] ?? '').trim();
  _assertStrictWsUrl(url, 'pairing WebSocket URL');
  final rawRelay = uri.queryParameters['relay']?.trim();
  final relayUrl = (rawRelay != null && rawRelay.isNotEmpty) ? rawRelay : null;
  if (relayUrl != null) {
    _assertStrictWsUrl(relayUrl, 'pairing relay URL');
  }
  final dpk = uri.queryParameters['dpk'] ?? '';
  final tok = uri.queryParameters['tok'] ?? '';
  fromBase64Url(dpk, expectedBytes: kiteonKeyBytes);
  fromBase64Url(tok, expectedBytes: kiteonKeyBytes);
  final name = _sanitizeDaemonName(uri.queryParameters['name']);
  return PairingUriData(
    version: kiteonProtocolVersion,
    url: url,
    daemonIdentityPub: dpk,
    pairingToken: tok,
    daemonName: name,
    relayUrl: relayUrl,
  );
}
