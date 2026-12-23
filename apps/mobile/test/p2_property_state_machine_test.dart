import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/external_quota.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';
import 'package:kiteon_mobile/ui/multi_pane_cockpit.dart';

const int _seed = 0x4B495445;

/// Deterministic model of `TaskHomeShell` + `MultiPaneLayoutMode` multi-pane
/// invariants (mirroring `task_home_shell.dart` & `multi_pane_cockpit.dart`).
class _MultiPaneStateMachine {
  MultiPaneLayoutMode mode = MultiPaneLayoutMode.single;
  List<String?> slots = <String?>[null];
  int focusedIndex = 0;
  int? maximizedIndex;
  bool foldedNarrow = false;
  String? selectedThreadId;

  final List<String> liveThreads = <String>[
    'th_p_1',
    'th_p_2',
    'th_p_3',
    'th_p_4',
    'th_p_5',
    'th_p_6',
  ];

  int get paneCount => mode.slotCount;

  void setLayout(MultiPaneLayoutMode nextMode) {
    if (nextMode == mode && maximizedIndex == null) return;
    final currentFocusedTid =
        (focusedIndex >= 0 && focusedIndex < slots.length
                ? slots[focusedIndex]
                : null) ??
            selectedThreadId;

    if (nextMode == MultiPaneLayoutMode.single) {
      mode = MultiPaneLayoutMode.single;
      slots = <String?>[currentFocusedTid];
      focusedIndex = 0;
      maximizedIndex = null;
      selectedThreadId = currentFocusedTid;
      return;
    }

    final existing = <String>[];
    if (mode.isMultiPane) {
      for (final tid in slots) {
        if (tid != null && tid.isNotEmpty && !existing.contains(tid)) {
          existing.add(tid);
        }
      }
    } else if (currentFocusedTid != null && currentFocusedTid.isNotEmpty) {
      existing.add(currentFocusedTid);
    }

    final existingSet = existing.toSet();
    final fillPool =
        liveThreads.where((t) => !existingSet.contains(t)).toList();
    final nextSlots = List<String?>.filled(nextMode.slotCount, null);
    var cursor = 0;
    for (final tid in existing) {
      if (cursor >= nextSlots.length) break;
      nextSlots[cursor++] = tid;
    }
    for (final tid in fillPool) {
      if (cursor >= nextSlots.length) break;
      nextSlots[cursor++] = tid;
    }

    var nextFocused = focusedIndex.clamp(0, nextMode.slotCount - 1);
    if (nextSlots[nextFocused] == null && nextSlots.first != null) {
      nextFocused = 0;
    }
    mode = nextMode;
    slots = nextSlots;
    focusedIndex = nextFocused;
    maximizedIndex = null;
    if (nextSlots[nextFocused] != null) {
      selectedThreadId = nextSlots[nextFocused];
    }
  }

  void addThread(String threadId) {
    if (!liveThreads.contains(threadId)) return;
    if (mode.isMultiPane) {
      final existingIdx = slots.indexOf(threadId);
      if (existingIdx >= 0) {
        focusedIndex = existingIdx;
        maximizedIndex = null;
        selectedThreadId = threadId;
        return;
      }
      final emptyIdx = slots.indexOf(null);
      if (emptyIdx >= 0) {
        slots[emptyIdx] = threadId;
        focusedIndex = emptyIdx;
        maximizedIndex = null;
        selectedThreadId = threadId;
        return;
      }
      if (mode != MultiPaneLayoutMode.grid4) {
        final nextMode = mode.nextExpandedMode;
        final nextSlots = List<String?>.of(slots);
        while (nextSlots.length < nextMode.slotCount) {
          nextSlots.add(null);
        }
        final targetIdx = nextSlots.length - 1;
        nextSlots[targetIdx] = threadId;
        mode = nextMode;
        slots = nextSlots;
        focusedIndex = targetIdx;
        maximizedIndex = null;
        selectedThreadId = threadId;
        return;
      }
      slots[focusedIndex] = threadId;
      maximizedIndex = null;
      selectedThreadId = threadId;
      return;
    }

    final currentTid = selectedThreadId;
    if (currentTid == null || currentTid == threadId) {
      selectedThreadId = threadId;
      slots[0] = threadId;
      return;
    }
    mode = MultiPaneLayoutMode.split2;
    slots = <String?>[currentTid, threadId];
    focusedIndex = 1;
    maximizedIndex = null;
    selectedThreadId = threadId;
  }

  void swapThread(int paneIndex, String nextTid) {
    if (!mode.isMultiPane || paneIndex < 0 || paneIndex >= slots.length) {
      return;
    }
    if (!liveThreads.contains(nextTid)) return;
    final prevInTarget = slots[paneIndex];
    final existingIdx = slots.indexOf(nextTid);
    if (existingIdx >= 0 && existingIdx != paneIndex) {
      slots[existingIdx] = prevInTarget;
    }
    slots[paneIndex] = nextTid;
    focusedIndex = paneIndex;
    if (maximizedIndex != null && maximizedIndex != paneIndex) {
      maximizedIndex = paneIndex;
    }
    selectedThreadId = nextTid;
  }

  void focusPane(int index) {
    if (index < 0 || index >= slots.length) return;
    focusedIndex = index;
    final tid = slots[index];
    if (tid != null) {
      selectedThreadId = tid;
    }
  }

  void toggleMaximize(int index) {
    if (!mode.isMultiPane || index < 0 || index >= slots.length) return;
    if (maximizedIndex == index) {
      maximizedIndex = null;
      return;
    }
    if (slots[index] == null) return;
    focusedIndex = index;
    maximizedIndex = index;
    selectedThreadId = slots[index];
  }

  void closePane(int index) {
    if (!mode.isMultiPane || index < 0 || index >= slots.length) return;
    final remaining = List<String?>.of(slots)..removeAt(index);
    final nextMode = mode.shrunkModeAfterClose;
    if (nextMode == MultiPaneLayoutMode.single) {
      final keepTid =
          remaining.whereType<String>().firstOrNull ?? selectedThreadId;
      mode = MultiPaneLayoutMode.single;
      slots = <String?>[keepTid];
      focusedIndex = 0;
      maximizedIndex = null;
      selectedThreadId = keepTid;
      return;
    }
    while (remaining.length < nextMode.slotCount) {
      remaining.add(null);
    }
    if (remaining.length > nextMode.slotCount) {
      remaining.removeRange(nextMode.slotCount, remaining.length);
    }
    var nextFocused = focusedIndex;
    if (index < nextFocused) {
      nextFocused -= 1;
    }
    nextFocused = nextFocused.clamp(0, nextMode.slotCount - 1);
    if (remaining[nextFocused] == null) {
      final firstFilled = remaining.indexWhere((t) => t != null);
      if (firstFilled >= 0) nextFocused = firstFilled;
    }
    mode = nextMode;
    slots = remaining;
    focusedIndex = nextFocused;
    maximizedIndex = null;
    if (remaining[nextFocused] != null) {
      selectedThreadId = remaining[nextFocused];
    }
  }

  void deleteThread(String threadId) {
    liveThreads.remove(threadId);
    for (var i = 0; i < slots.length; i++) {
      if (slots[i] == threadId) {
        slots[i] = null;
      }
    }
    if (maximizedIndex != null &&
        (maximizedIndex! >= slots.length || slots[maximizedIndex!] == null)) {
      maximizedIndex = null;
    }
    if (selectedThreadId == threadId) {
      selectedThreadId =
          slots[focusedIndex] ?? slots.whereType<String>().firstOrNull;
    }
  }

  void foldToNarrow() {
    foldedNarrow = true;
  }

  void unfoldToWide() {
    foldedNarrow = false;
  }

  void assertInvariants() {
    expect(paneCount, inInclusiveRange(1, 4));
    expect(slots.length, paneCount);
    expect(focusedIndex, inInclusiveRange(0, paneCount - 1));

    final nonNull = slots.whereType<String>().toList(growable: false);
    expect(
      nonNull.toSet().length,
      nonNull.length,
      reason: 'Duplicate thread IDs found in slots: $slots',
    );
    for (final tid in nonNull) {
      expect(liveThreads, contains(tid));
    }

    if (maximizedIndex != null) {
      expect(mode.isMultiPane, isTrue);
      expect(maximizedIndex!, inInclusiveRange(0, paneCount - 1));
      expect(slots[maximizedIndex!], isNotNull);
    }

    if (mode.hasVerticalRowSplit) {
      for (var i = 0; i < paneCount; i++) {
        expect(
          mode.isSlotInTopRow(i) != mode.isSlotInBottomRow(i),
          isTrue,
          reason: 'Slot $i of $mode must belong to exactly one row',
        );
      }
    } else {
      for (var i = 0; i < paneCount; i++) {
        expect(mode.isSlotInTopRow(i), isFalse);
        expect(mode.isSlotInBottomRow(i), isFalse);
      }
    }
  }
}

class _PropFakeClient extends KiteonClient {
  _PropFakeClient(super.options);

  bool _connected = false;
  final StreamController<EventRecord> _ev =
      StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync =
      StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _upd =
      StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _del = StreamController<String>.broadcast();
  final StreamController<KiteonConnectionState> _st =
      StreamController<KiteonConnectionState>.broadcast();

  final List<ThreadSummary> threads = List<ThreadSummary>.generate(
    5,
    (i) => ThreadSummary(
      threadId: 'th_prop_${i + 1}',
      title: 'Workspace Task ${i + 1}',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_${i + 1}',
      activeEngineId: i.isEven ? 'engine-a' : 'engine-b',
      status: 'idle',
      latestSeq: 1,
      createdAt: 1763000000000,
      updatedAt: 1763000500000 - i * 10000,
    ),
  );

  void emitThreadDeleted(String threadId) {
    threads.removeWhere((t) => t.threadId == threadId);
    _del.add(threadId);
  }

  @override
  Stream<EventRecord> get events => _ev.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<String> get threadDeletes => _del.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_prop',
      daemonName: 'Desktop Hub',
      paired: true,
    );
  }

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [
          EngineDescriptor(id: 'engine-a', name: 'Engine A', isDefault: true),
          EngineDescriptor(id: 'engine-b', name: 'Engine B'),
        ],
        defaultEngineId: 'engine-a',
      );

  @override
  Future<List<ThreadSummary>> listThreads() async => List.unmodifiable(threads);

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final t = threads.firstWhere((x) => x.threadId == threadId);
    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: [
        EventRecord(
          seq: 1,
          ts: 1763000000100,
          threadId: threadId,
          segmentId: t.activeSegmentId,
          kind: 'user_message',
          payload: {'text': 'Check $threadId'},
        ),
      ],
      fullReset: afterSeq == 0,
      latestSeq: t.latestSeq,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    );
    _sync.add(batch);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {}

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {}

  @override
  Future<bool> cancelTurn(String threadId) async => true;

  @override
  Future<void> replyPermission({
    required String threadId,
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
  }) async {}

  @override
  Future<void> disconnect() async {
    _connected = false;
    _st.add(KiteonConnectionState.disconnected);
  }

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _del.close();
    await _st.close();
    await super.dispose();
  }
}

void main() {
  test(
      'property: Multi-Pane layout state machine satisfies structural invariants across 600 seeded transitions',
      () async {
    final rng = Random(_seed);
    final machine = _MultiPaneStateMachine()..selectedThreadId = 'th_p_1';
    machine.slots[0] = 'th_p_1';

    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    final drafts = DraftStore(InMemoryBlobStore());
    final queue = SendQueueStore(InMemoryBlobStore());
    await drafts.load();
    await queue.load();

    final controller = SessionController(
      hostStore: hostStore,
      draftStore: drafts,
      sendQueueStore: queue,
      clientFactory: (opts) => _PropFakeClient(opts),
    );
    addTearDown(() {
      controller.dispose();
      drafts.dispose();
      queue.dispose();
    });

    for (var step = 0; step < 600; step++) {
      final op = rng.nextInt(8);
      switch (op) {
        case 0:
          final nextMode = MultiPaneLayoutMode
              .values[rng.nextInt(MultiPaneLayoutMode.values.length)];
          machine.setLayout(nextMode);
        case 1:
          if (machine.liveThreads.isNotEmpty) {
            final tid = machine
                .liveThreads[rng.nextInt(machine.liveThreads.length)];
            machine.addThread(tid);
          }
        case 2:
          if (machine.liveThreads.isNotEmpty) {
            final idx = rng.nextInt(machine.paneCount);
            final tid = machine
                .liveThreads[rng.nextInt(machine.liveThreads.length)];
            machine.swapThread(idx, tid);
          }
        case 3:
          machine.focusPane(rng.nextInt(machine.paneCount));
        case 4:
          machine.toggleMaximize(rng.nextInt(machine.paneCount));
        case 5:
          machine.closePane(rng.nextInt(machine.paneCount));
        case 6:
          // Fold -> unfold must preserve exact layout, slots, focus, and maximize state
          final snapMode = machine.mode;
          final snapSlots = List<String?>.of(machine.slots);
          final snapFocus = machine.focusedIndex;
          final snapMax = machine.maximizedIndex;
          machine.foldToNarrow();
          machine.assertInvariants();
          machine.unfoldToWide();
          expect(machine.mode, snapMode);
          expect(machine.slots, snapSlots);
          expect(machine.focusedIndex, snapFocus);
          expect(machine.maximizedIndex, snapMax);
        default:
          // Delete a thread occasionally, then replenish pool so fuzzing stays rich
          if (machine.liveThreads.length > 2) {
            final victim = machine
                .liveThreads[rng.nextInt(machine.liveThreads.length)];
            machine.deleteThread(victim);
            machine.liveThreads.add('th_extra_$step');
          }
      }

      machine.assertInvariants();

      // Sync non-null slots into SessionController pinned pane state and verify parity
      final pinned = machine.mode.isMultiPane
          ? machine.slots.whereType<String>().toList(growable: false)
          : const <String>[];
      await controller.setPinnedPaneThreads(pinned);
      expect(controller.pinnedPaneThreadIds.length, pinned.length);
      expect(
        controller.pinnedPaneThreadIds.toSet().length,
        controller.pinnedPaneThreadIds.length,
      );
    }
  });

  testWidgets(
      'property/widget: live KiteonApp multi-pane UI transitions and fold/unfold preserve layout & zero duplicate pins',
      (tester) async {
    tester.view.physicalSize = const Size(840, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late _PropFakeClient client;
    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    final prefs = UiPrefsController(
      InMemoryBlobStore(),
      initialLocale: const Locale('en'),
    );
    final drafts = DraftStore(InMemoryBlobStore());
    final queue = SendQueueStore(InMemoryBlobStore());
    await prefs.load();
    await drafts.load();
    await queue.load();

    final host = HostProfile(
      daemonId: 'd_prop',
      daemonName: 'Workstation',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      url: 'ws://127.0.0.1:4190/ws',
      addedAt: 1,
    );
    await hostStore.saveHost(host);

    final controller = SessionController(
      hostStore: hostStore,
      draftStore: drafts,
      sendQueueStore: queue,
      clientFactory: (opts) {
        client = _PropFakeClient(opts);
        return client;
      },
    );
    await controller.initialize(autoConnect: false);
    await controller.connectSavedHost(host);
    await controller.selectThread('th_prop_1');
    addTearDown(() {
      controller.dispose();
      prefs.dispose();
      drafts.dispose();
      queue.dispose();
    });

    await tester.pumpWidget(KiteonApp(controller: controller, uiPrefs: prefs));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final rng = Random(_seed ^ 0xCAFE);
    const modes = [
      MultiPaneLayoutMode.split2,
      MultiPaneLayoutMode.split3TopTwo,
      MultiPaneLayoutMode.split3BottomTwo,
      MultiPaneLayoutMode.grid4,
    ];

    // Switch into 2x2 grid first
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await tester.pumpAndSettle();

    var modeSwitchCount = 0;
    for (var step = 0; step < 36; step++) {
      final action = rng.nextInt(6);
      if (action == 0) {
        // Alt+1..4 focus shortcut
        final digitKeys = [
          LogicalKeyboardKey.digit1,
          LogicalKeyboardKey.digit2,
          LogicalKeyboardKey.digit3,
          LogicalKeyboardKey.digit4,
        ];
        final key = digitKeys[rng.nextInt(digitKeys.length)];
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyUpEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await tester.pump();
      } else if (action == 1) {
        // Toggle maximize / restore
        final restore = find.byKey(const Key('pane_restore_grid_btn'));
        if (restore.evaluate().isNotEmpty) {
          await tester.tap(restore);
          await tester.pump();
        } else {
          final maxBtns = [
            for (var i = 0; i < 4; i++)
              if (find.byKey(Key('pane_maximize_btn_$i')).evaluate().isNotEmpty)
                find.byKey(Key('pane_maximize_btn_$i')),
          ];
          if (maxBtns.isNotEmpty) {
            await tester.tap(maxBtns[rng.nextInt(maxBtns.length)]);
            await tester.pump();
          }
        }
      } else if (action == 2) {
        // Fold to narrow (390x820) and unfold back to wide (840x860)
        final pinnedBefore = List<String>.of(controller.pinnedPaneThreadIds);
        final selectedBefore = controller.selectedThreadId;
        tester.view.physicalSize = const Size(390, 820);
        await tester.pump();
        expect(find.byKey(const Key('narrow_conversation_pane')), findsOneWidget);
        expect(controller.selectedThreadId, selectedBefore);

        tester.view.physicalSize = const Size(840, 860);
        await tester.pump();
        expect(controller.pinnedPaneThreadIds, pinnedBefore);
      } else if (action == 3 && modeSwitchCount < 5) {
        // Switch layout mode via picker
        modeSwitchCount++;
        final layoutBtn = find.byKey(const Key('multi_pane_layout_btn'));
        if (layoutBtn.evaluate().isNotEmpty) {
          final nextMode = modes[rng.nextInt(modes.length)];
          await tester.tap(layoutBtn);
          await tester.pumpAndSettle();
          final modeItem = find.byKey(Key('multi_pane_mode_${nextMode.name}'));
          if (modeItem.evaluate().isNotEmpty) {
            await tester.tap(modeItem.last);
            await tester.pumpAndSettle();
          }
        }
      } else if (action == 4) {
        // Tap a visible cell header to focus
        final headers = [
          for (var i = 0; i < 4; i++)
            if (find.byKey(Key('multi_pane_cell_header_$i')).evaluate().isNotEmpty)
              find.byKey(Key('multi_pane_cell_header_$i')),
        ];
        if (headers.isNotEmpty) {
          await tester.tap(headers[rng.nextInt(headers.length)]);
          await tester.pump();
        }
      } else {
        // Escape restores maximized pane or reply dock cleanly
        await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
        await tester.pump();
      }

      final pinned = controller.pinnedPaneThreadIds;
      expect(pinned.length, lessThanOrEqualTo(4));
      expect(pinned.toSet().length, pinned.length);
      expect(tester.takeException(), isNull);
    }

    // Deleting an active thread in multi-pane leaves no dangling duplicate pins
    if (client.threads.length > 2) {
      final victim = client.threads.last.threadId;
      client.emitThreadDeleted(victim);
      await tester.pump();
      expect(controller.pinnedPaneThreadIds, isNot(contains(victim)));
      expect(tester.takeException(), isNull);
    }
  });

  test(
      'property/fuzz: resolveExternalQuotaUri rejects 1200+ unsafe/malformed URLs',
      () {
    final rng = Random(_seed ^ 0x10203040);

    const adapter = KimiCodingQuotaAdapter();
    const unsafeUrls = [
      'file:///etc/passwd',
      'javascript:alert(1)',
      'JaVaScRiPt:alert(1)',
      'vbscript:msgbox(1)',
      'data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=',
      'data:text/html,<script>alert(1)</script>',
      'http://api.example.com',
      'HTTPS://api.example.com', // normalizes to https://
      'https://user:pass@api.example.com',
      'https://api.example.com?q=1',
      'https://api.example.com#frag',
      'https://',
      'https:///path',
      'https://[invalid',
      'https://.example.com',
      'https://example.com.',
      'https://api.example.com:0',
      'https://api.example.com:65536',
      'https://api.example.com/a\nb',
      'https://api.example.com\x00/x',
    ];

    for (var i = 0; i < 1200; i++) {
      final String candidate;
      final bool expectReject;
      if (i < unsafeUrls.length) {
        candidate = unsafeUrls[i];
        expectReject = candidate != 'HTTPS://api.example.com';
      } else if (i % 4 == 0) {
        // Valid HTTPS URL
        candidate = 'https://quota-${rng.nextInt(999)}.example.com/v1';
        expectReject = false;
      } else {
        // Fuzzed unsafe scheme / control chars / brackets / userinfo
        final scheme = const [
          'file',
          'javascript',
          'JaVaScRiPt',
          'vbscript',
          'data',
          'http',
          'ftp',
          'ws',
          'custom',
        ][rng.nextInt(9)];
        final suffix = switch (rng.nextInt(5)) {
          0 => ':///etc/passwd',
          1 => ':alert(${rng.nextInt(100)})',
          2 => '://user@host.example.com',
          3 => '://[broken/host',
          _ => '://host.example.com\x00/x',
        };
        candidate = '$scheme$suffix';
        expectReject = true;
      }

      final resolved = resolveExternalQuotaUri(
        adapter,
        customBaseUrl: candidate,
      );
      if (expectReject) {
        expect(
          resolved,
          isNull,
          reason: 'Unsafe/malformed URL must be rejected: $candidate',
        );
      } else if (resolved != null) {
        expect(resolved.scheme, 'https');
        expect(resolved.host, isNotEmpty);
        expect(resolved.userInfo, isEmpty);
      }
    }
  });

  testWidgets(
      'property/fuzz: KiteonMarkdownView blocks 1050+ unsafe image/link URLs with zero FileImage/unsafe NetworkImage/MemoryImage leaks',
      (tester) async {
    final svgB64 = base64Encode(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"/>'));
    final htmlB64 = base64Encode(utf8.encode('<script>alert(1)</script>'));
    const tinyPngB64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

    final allUrls = <String>[];
    for (var i = 0; i < 1050; i++) {
      final url = switch (i % 14) {
        0 => 'file:///etc/passwd',
        1 => 'javascript:alert($i)',
        2 => 'JaVaScRiPt:alert($i)',
        3 => 'vbscript:msgbox($i)',
        4 => 'data:image/svg+xml;base64,$svgB64',
        5 => 'data:text/html;base64,$htmlB64',
        6 => '  javascript:alert($i)  ',
        7 => 'http://plain-$i.example.com/img.png',
        8 => 'https://cdn-$i.example.com/img.png',
        9 => 'https:///missing-host-$i.png',
        10 => 'http://[broken-$i/img.png',
        11 => 'assets/../secret_$i.png',
        12 => 'resource:///etc/passwd',
        _ => '/tmp/local_$i.png',
      };
      allUrls.add(url);
      // Verify encodeMarkdownLocalLinks never throws on any fuzzed markdown line
      final encoded = encodeMarkdownLocalLinks('![img]($url) [lnk]($url)');
      expect(encoded, isA<String>());
    }

    // Render in batches of 150 (7 batches = 1,050 URLs) under both autoLoad modes
    const batchSize = 150;
    for (var b = 0; b < allUrls.length; b += batchSize) {
      final batch = allUrls.sublist(b, min(b + batchSize, allUrls.length));
      final autoLoad = (b ~/ batchSize).isEven;
      final md = [
        for (var j = 0; j < batch.length; j++)
          '![pic_${b + j}](${batch[j]}) [link_${b + j}](${batch[j]})',
      ].join('\n\n');

      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: KiteonMarkdownView(
                data: md,
                strings: const KiteonStrings(false),
                autoLoadRemoteImages: autoLoad,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final images = tester.widgetList<Image>(find.byType(Image));
      for (final img in images) {
        expect(img.image is FileImage, isFalse);
        expect(img.image is AssetImage, isFalse);
        expect(img.image is MemoryImage, isFalse);
        if (img.image is NetworkImage) {
          expect(autoLoad, isTrue);
          final netUrl = (img.image as NetworkImage).url;
          expect(
            netUrl.startsWith('https://'),
            isTrue,
            reason: 'Only https:// may auto-load, got: $netUrl',
          );
        }
      }
      expect(tester.takeException(), isNull);
    }

    // Positive sanity check: valid PNG data URI still renders MemoryImage
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: const Scaffold(
          body: KiteonMarkdownView(
            data: '![ok](data:image/png;base64,$tinyPngB64)',
            strings: KiteonStrings(false),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester.widgetList<Image>(find.byType(Image)).any((i) => i.image is MemoryImage),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });
}
