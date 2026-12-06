import 'dart:math';
import 'dart:typed_data';

import 'package:kiteon_client/kiteon_client.dart';
import 'package:test/test.dart';

const int _seed = 0x4B495445;

Uint8List _randomBytes(Random rng, int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rng.nextInt(256);
  }
  return out;
}

String _randomAlpha(Random rng, int minLen, int maxLen) {
  const chars =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-';
  final len = minLen + rng.nextInt(maxLen - minLen + 1);
  final buf = StringBuffer();
  for (var i = 0; i < len; i++) {
    buf.writeCharCode(chars.codeUnitAt(rng.nextInt(chars.length)));
  }
  return buf.toString();
}

String _randomValidWsUrl(Random rng) {
  final scheme = rng.nextBool() ? 'ws' : 'wss';
  final hostKind = rng.nextInt(4);
  final host = switch (hostKind) {
    0 => '127.0.0.1',
    1 => '192.168.${rng.nextInt(256)}.${1 + rng.nextInt(254)}',
    2 => '[::1]',
    _ => '${_randomAlpha(rng, 3, 10).toLowerCase()}.example.local',
  };
  final port = rng.nextBool() ? ':${1 + rng.nextInt(65535)}' : '';
  final path = rng.nextBool() ? '/${_randomAlpha(rng, 1, 8).toLowerCase()}' : '/ws';
  return '$scheme://$host$port$path';
}

void main() {
  test(
      'property/fuzz: base64/base64url canonical parity and parsePairingUri throw only KiteonCryptoException (1600+ cases)',
      () {
    final rng = Random(_seed);

    // 600 round-trips across lengths 1..256
    for (var i = 0; i < 600; i++) {
      final len = 1 + rng.nextInt(256);
      final raw = _randomBytes(rng, len);

      final b64 = toBase64(raw);
      final decodedB64 = fromBase64(b64);
      expect(decodedB64, equals(raw));

      final b64u = toBase64Url(raw);
      expect(b64u.contains('='), isFalse);
      final decodedB64u = fromBase64Url(b64u, expectedBytes: len);
      expect(decodedB64u, equals(raw));
    }

    // 600 mutated base64 / base64url strings must throw ONLY KiteonCryptoException
    const badChars = ['!', '@', '*', ' ', '\n', '\r', '\\', '\u00e9', '\x00'];
    for (var i = 0; i < 600; i++) {
      final raw = _randomBytes(rng, 1 + rng.nextInt(64));
      final validB64 = toBase64(raw);
      final validB64u = toBase64Url(raw);

      late String badB64;
      late String badB64u;
      switch (i % 6) {
        case 0:
          // Invalid length / stripped or extra padding
          badB64 = validB64.replaceAll('=', '');
          if (badB64.length % 4 == 0) {
            badB64 = '${badB64}A';
          }
          badB64u = '$validB64u=';
        case 1:
          // Non-canonical trailing unused bits (rem == 2 or rem == 3)
          badB64 = 'QUJ='; // pad=1, J=9 -> 9 & 3 != 0
          badB64u = 'QUJ'; // rem=3, J=9 -> 9 & 3 != 0
          if (rng.nextBool()) {
            badB64 = 'QUI=='; // invalid length 5
            badB64u = 'Q'; // rem=1
          } else if (rng.nextBool()) {
            badB64 = 'QB=='; // pad=2, B=1 -> 1 & 0x0F != 0
            badB64u = 'QB'; // rem=2, B=1 -> 1 & 0x0F != 0
          }
        case 2:
          // Invalid characters injected
          final ch = badChars[rng.nextInt(badChars.length)];
          final pos1 = rng.nextInt(validB64.length);
          badB64 = validB64.replaceRange(pos1, pos1 + 1, ch);
          final pos2 = rng.nextInt(validB64u.length);
          badB64u = validB64u.replaceRange(pos2, pos2 + 1, ch);
        case 3:
          // Empty or length 1
          badB64 = i % 2 == 0 ? '' : 'A';
          badB64u = i % 2 == 0 ? '' : 'A';
        case 4:
          // Excessive padding
          badB64 = 'A===';
          badB64u = '$validB64u==';
        default:
          // Wrong alphabet (url-safe char in std or std char in url-safe)
          badB64 = '-_-_';
          badB64u = '+/+/' ;
      }

      expect(() => fromBase64(badB64), throwsA(isA<KiteonCryptoException>()));
      expect(
        () => fromBase64Url(badB64u),
        throwsA(isA<KiteonCryptoException>()),
      );
    }

    // 400 valid pairing URI round-trips + fuzzed URI rejection
    for (var i = 0; i < 400; i++) {
      final url = _randomValidWsUrl(rng);
      final dpk = toBase64Url(_randomBytes(rng, 32));
      final tok = toBase64Url(_randomBytes(rng, 32));
      final name = rng.nextBool() ? _randomAlpha(rng, 1, 24) : null;
      final relayUrl = rng.nextBool() ? _randomValidWsUrl(rng) : null;

      final data = PairingUriData(
        version: kiteonProtocolVersion,
        url: url,
        daemonIdentityPub: dpk,
        pairingToken: tok,
        daemonName: name,
        relayUrl: relayUrl,
      );
      final uri = buildPairingUri(data);
      final parsed = parsePairingUri(uri);
      expect(parsed.version, kiteonProtocolVersion);
      expect(parsed.url, url);
      expect(parsed.daemonIdentityPub, dpk);
      expect(parsed.pairingToken, tok);
      expect(parsed.daemonName, name);
      expect(parsed.relayUrl, relayUrl);

      // Mutate into invalid URI and assert only KiteonCryptoException is thrown
      final badUri = switch (i % 10) {
        0 => uri.replaceFirst('kiteon://pair?', 'kiteon://pair/extra?'),
        1 => uri.replaceFirst('kiteon://', 'http://'),
        2 => uri.replaceFirst('v=1', 'v=2'),
        3 => '$uri&tok=$dpk',
        4 => '$uri#frag',
        5 => 'kiteon://pair?v=1&url=${Uri.encodeComponent('http://127.0.0.1:4190')}&dpk=$dpk&tok=$tok',
        6 => 'kiteon://pair?v=1&url=${Uri.encodeComponent('ws://user@127.0.0.1:4190')}&dpk=$dpk&tok=$tok',
        7 => 'kiteon://pair?v=1&url=${Uri.encodeComponent('ws://127.0.0.1:0/ws')}&dpk=$dpk&tok=$tok',
        8 => 'kiteon://pair?v=1&url=${Uri.encodeComponent(url)}&dpk=QUJ&tok=$tok',
        _ => 'kiteon://pair?v=1&url=${Uri.encodeComponent(url)}&dpk=$dpk&tok=$tok&name=${'X' * 4100}',
      };
      expect(
        () => parsePairingUri(badUri),
        throwsA(isA<KiteonCryptoException>()),
        reason: 'Failed to reject mutated pairing URI kind=${i % 10}',
      );
    }
  });

  test(
      'property/fuzz: ThreadTimelineState handles 1200+ randomized valid/malformed/out-of-order events without crashes or monotonic violations',
      () {
    final rng = Random(_seed ^ 0x55AA55AA);
    var totalEvents = 0;

    for (var ep = 0; ep < 20; ep++) {
      final threadId = 'th_fuzz_$ep';
      final state = ThreadTimelineState(threadId: threadId);
      var monotonicCounter = 0;

      for (var step = 0; step < 65; step++) {
        totalEvents++;
        final prevLastSeq = state.lastSeq;

        // Mix monotonic, duplicate, stale, and cross-thread events
        final seqMode = rng.nextInt(10);
        final int seq;
        if (seqMode < 7) {
          monotonicCounter += 1 + rng.nextInt(3);
          seq = monotonicCounter;
        } else if (seqMode == 7) {
          seq = prevLastSeq; // duplicate
        } else if (seqMode == 8) {
          seq = prevLastSeq > 1 ? prevLastSeq - 1 : 0; // stale
        } else {
          seq = monotonicCounter + 1; // may still have wrong threadId below
        }

        final targetThreadId =
            seqMode == 9 ? 'other_thread_$ep' : threadId;
        final segId = rng.nextBool() ? 'seg_${ep}_${step ~/ 15}' : '';

        final kinds = [
          'segment_started',
          'user_message',
          'thought_chunk',
          'message_chunk',
          'tool_call',
          'tool_call_update',
          'permission_request',
          'permission_resolved',
          'session_info',
          'usage_update',
          'commands_update',
          'config_update',
          'turn_completed',
          'error',
          'future_unknown_kind',
          '',
        ];
        final kind = kinds[rng.nextInt(kinds.length)];
        final malformed = rng.nextInt(3) == 0;

        Map<String, Object?> payload;
        if (malformed) {
          // Deliberately wrong types / missing keys / nested junk
          payload = <String, Object?>{
            'text': rng.nextBool() ? 12345 : null,
            'toolCallId': rng.nextBool() ? 99 : '',
            'title': rng.nextBool() ? const ['bad'] : '',
            'status': rng.nextBool() ? false : 'in_progress',
            'diffs': const [
              'not_a_map',
              {'path': 123},
              {'newText': 'missing_path'},
            ],
            'rawInput': {
              'nested': [
                'a',
                42,
                {'k': 'v' * 600},
              ],
            },
            'rawOutput': rng.nextBool() ? {'bad': 1} : '',
            'subagent': rng.nextBool() ? 'bad' : {'stepCount': -5},
            'commands': const [
              'bad',
              {'name': 123},
            ],
            'attachments': const [42, 'bad'],
            'used': 'NaN',
            'size': -1,
            'stopReason': 404,
            'message': rng.nextBool() ? null : 77,
          };
        } else {
          switch (kind) {
            case 'segment_started':
              payload = {
                'engineId': 'eng_${rng.nextInt(3)}',
                'handoff': rng.nextBool(),
                'recovered': rng.nextBool(),
              };
            case 'user_message':
              payload = {'text': 'user_${_randomAlpha(rng, 1, 40)}'};
            case 'thought_chunk':
              final big = rng.nextInt(12) == 0;
              payload = {
                'text': big
                    ? 'T' * 65536
                    : 'thought_${_randomAlpha(rng, 1, 32)} ',
              };
            case 'message_chunk':
              final big = rng.nextInt(12) == 0;
              payload = {
                'text': big
                    ? 'M' * 65536
                    : 'reply_${_randomAlpha(rng, 1, 32)} ',
              };
            case 'tool_call':
            case 'tool_call_update':
              payload = {
                'toolCallId': 'tc_${rng.nextInt(4)}',
                'name': rng.pickOr('read_file', 'bash', 'agent'),
                'title': 'Run ${_randomAlpha(rng, 2, 16)}',
                'kind': rng.nextBool() ? 'execute' : 'subagent',
                'status': rng.nextBool() ? 'in_progress' : 'completed',
                'locations': const ['src/main.dart'],
                'rawInput': {'cmd': _randomAlpha(rng, 2, 20)},
                'rawOutput': 'ok_${_randomAlpha(rng, 1, 30)}',
              };
            case 'permission_request':
              payload = {
                'requestId': 'perm_${rng.nextInt(3)}',
                'threadId': threadId,
                'segmentId': segId,
                'title': 'Approve tool',
                'options': const [
                  {
                    'optionId': 'allow_once',
                    'name': 'Allow',
                    'kind': 'allow_once',
                  },
                ],
                'createdAt': 1000 + step,
              };
            case 'permission_resolved':
              payload = {'requestId': 'perm_${rng.nextInt(3)}'};
            case 'session_info':
              payload = {'title': 'Session ${_randomAlpha(rng, 2, 10)}'};
            case 'usage_update':
              payload = {'used': 100 + step, 'size': 8192};
            case 'commands_update':
              payload = {
                'commands': const [
                  {'name': 'help', 'description': 'Show help'},
                ],
              };
            case 'config_update':
              payload = {
                'currentModelId': 'model-a',
                'currentModeId': 'default',
                'configOptions': const <Object?>[],
              };
            case 'turn_completed':
              payload = {'stopReason': 'end_turn'};
            case 'error':
              payload = {'message': 'err_${_randomAlpha(rng, 2, 20)}'};
            default:
              payload = {'extra': _randomAlpha(rng, 1, 12)};
          }
        }

        final event = EventRecord(
          seq: seq,
          ts: 1700000000000 + step,
          threadId: targetThreadId,
          segmentId: segId,
          kind: kind,
          payload: payload,
        );

        final applied = state.applyEvent(event);
        expect(
          state.lastSeq,
          greaterThanOrEqualTo(prevLastSeq),
          reason: 'lastSeq must be monotonically non-decreasing',
        );
        if (targetThreadId != threadId || seq <= prevLastSeq) {
          expect(applied, isFalse);
          expect(state.lastSeq, prevLastSeq);
        }
        for (final entry in state.entries) {
          expect(entry.text.length, lessThanOrEqualTo(512 * 1024 + 2));
          expect(entry.thought.length, lessThanOrEqualTo(256 * 1024 + 2));
        }
      }
    }

    expect(totalEvents, greaterThanOrEqualTo(1200));
  });
}

extension _RngPickExt on Random {
  String pickOr(String a, String b, String c) {
    final idx = nextInt(3);
    if (idx == 0) return a;
    if (idx == 1) return b;
    return c;
  }
}
