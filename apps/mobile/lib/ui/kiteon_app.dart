import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/host_store.dart';
import '../state/session_controller.dart';

class KiteonApp extends StatefulWidget {
  const KiteonApp({
    super.key,
    required this.controller,
    this.initialLocale = const Locale('en'),
  });

  final SessionController controller;
  final Locale initialLocale;

  @override
  State<KiteonApp> createState() => _KiteonAppState();
}

class _KiteonAppState extends State<KiteonApp> {
  late Locale _locale;

  @override
  void initState() {
    super.initState();
    _locale = widget.initialLocale;
    unawaited(widget.controller.initialize());
  }

  void _toggleLocale() {
    setState(() {
      _locale = _locale.languageCode == 'zh' ? const Locale('en') : const Locale('zh', 'CN');
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Kiteon',
      debugShowCheckedModeBanner: false,
      theme: KiteonTheme.light(),
      darkTheme: KiteonTheme.dark(),
      themeMode: ThemeMode.system,
      locale: _locale,
      supportedLocales: const [Locale('en'), Locale('zh', 'CN')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: _KiteonHome(
        controller: widget.controller,
        strings: KiteonStrings.of(_locale),
        onToggleLocale: _toggleLocale,
      ),
    );
  }
}

class _KiteonHome extends StatefulWidget {
  const _KiteonHome({
    required this.controller,
    required this.strings,
    required this.onToggleLocale,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final VoidCallback onToggleLocale;

  @override
  State<_KiteonHome> createState() => _KiteonHomeState();
}

class _KiteonHomeState extends State<_KiteonHome> {
  final TextEditingController _uriController = TextEditingController();
  final TextEditingController _promptController = TextEditingController();

  @override
  void dispose() {
    _uriController.dispose();
    _promptController.dispose();
    super.dispose();
  }

  Future<void> _showCreateThreadDialog() async {
    final cwd = await showDialog<String>(
      context: context,
      builder: (_) => _CreateThreadDialog(strings: widget.strings),
    );
    if (!mounted) return;
    if (cwd != null && cwd.isNotEmpty) {
      await widget.controller.createThread(cwd);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        final width = MediaQuery.sizeOf(context).width;
        final wide = isWideLayout(width);

        return Scaffold(
          appBar: AppBar(
            titleSpacing: 12,
            title: Row(
              children: [
                Text(s.appTitle, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 18)),
                const SizedBox(width: 8),
                Flexible(
                  child: _StatusChip(
                    state: ctrl.connectionState,
                    seq: ctrl.activeTimeline?.lastSeq,
                    strings: s,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                key: const Key('locale_toggle_btn'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(36, 36),
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                onPressed: widget.onToggleLocale,
                child: Text(s.isZh ? 'EN' : '中文'),
              ),
              if (ctrl.isConnected) ...[
                IconButton(
                  key: const Key('create_thread_btn'),
                  visualDensity: VisualDensity.compact,
                  tooltip: s.newThread,
                  onPressed: ctrl.isBusy ? null : _showCreateThreadDialog,
                  icon: const Icon(Icons.add),
                ),
                IconButton(
                  key: const Key('reconnect_sync_btn'),
                  visualDensity: VisualDensity.compact,
                  tooltip: s.reconnectSync,
                  onPressed: ctrl.isBusy ? null : () => ctrl.reconnectAndSync(),
                  icon: const Icon(Icons.sync),
                ),
                IconButton(
                  key: const Key('disconnect_btn'),
                  visualDensity: VisualDensity.compact,
                  tooltip: s.disconnect,
                  onPressed: () => ctrl.disconnect(),
                  icon: const Icon(Icons.link_off),
                ),
              ],
            ],
            bottom: const PreferredSize(
              preferredSize: Size.fromHeight(1),
              child: Divider(height: 1),
            ),
          ),
          body: !ctrl.isConnected
              ? _PairingView(
                  controller: ctrl,
                  uriController: _uriController,
                  strings: s,
                )
              : Column(
                  children: [
                    if (ctrl.lastError != null)
                      Container(
                        key: const Key('connected_error_banner'),
                        width: double.infinity,
                        color: Theme.of(context).colorScheme.errorContainer,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        child: Text(ctrl.lastError!, style: const TextStyle(fontSize: 12)),
                      ),
                    Expanded(
                      child: wide
                          ? _WideDualPaneShell(
                              controller: ctrl,
                              promptController: _promptController,
                              strings: s,
                            )
                          : _NarrowSinglePaneShell(
                              controller: ctrl,
                              promptController: _promptController,
                              strings: s,
                            ),
                    ),
                  ],
                ),
        );
      },
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.state, required this.seq, required this.strings});

  final KiteonConnectionState state;
  final int? seq;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final String label;
    final Color dotColor;
    switch (state) {
      case KiteonConnectionState.connected:
        label = seq != null ? '${strings.e2eeConnected} · #$seq' : strings.e2eeConnected;
        dotColor = const Color(0xFF16A34A);
      case KiteonConnectionState.connecting:
        label = strings.connecting;
        dotColor = const Color(0xFFD97706);
      case KiteonConnectionState.error:
        label = strings.disconnected;
        dotColor = const Color(0xFFDC2626);
      case KiteonConnectionState.disconnected:
        label = strings.disconnected;
        dotColor = const Color(0xFF9CA3AF);
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Theme.of(context).colorScheme.outline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 7, height: 7, decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle)),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}

class _CreateThreadDialog extends StatefulWidget {
  const _CreateThreadDialog({required this.strings});

  final KiteonStrings strings;

  @override
  State<_CreateThreadDialog> createState() => _CreateThreadDialogState();
}

class _CreateThreadDialogState extends State<_CreateThreadDialog> {
  final TextEditingController _cwdController = TextEditingController();

  @override
  void dispose() {
    _cwdController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.newThread),
      content: TextField(
        key: const Key('new_thread_cwd_field'),
        controller: _cwdController,
        decoration: InputDecoration(
          labelText: s.workspacePathLabel,
          hintText: s.workspacePathHint,
        ),
        autofocus: true,
        onSubmitted: (v) => Navigator.pop(context, v.trim()),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(s.cancel)),
        FilledButton(
          onPressed: () => Navigator.pop(context, _cwdController.text.trim()),
          child: Text(s.create),
        ),
      ],
    );
  }
}

class _PairingView extends StatelessWidget {
  const _PairingView({
    required this.controller,
    required this.uriController,
    required this.strings,
  });

  final SessionController controller;
  final TextEditingController uriController;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      strings.pairHeading,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    Text(strings.pairSubtitle, style: Theme.of(context).textTheme.bodySmall),
                    const SizedBox(height: 14),
                    TextField(
                      key: const Key('pairing_uri_field'),
                      controller: uriController,
                      autocorrect: false,
                      enableSuggestions: false,
                      maxLines: 2,
                      decoration: InputDecoration(hintText: strings.pairUriHint),
                    ),
                    if (controller.lastError != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        controller.lastError!,
                        key: const Key('pairing_error_text'),
                        style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
                      ),
                    ],
                    const SizedBox(height: 14),
                    FilledButton(
                      key: const Key('pair_connect_btn'),
                      onPressed: controller.isBusy
                          ? null
                          : () async {
                              final ok = await controller.pairAndConnect(uriController.text);
                              if (ok) {
                                uriController.clear();
                              }
                            },
                      child: Text(strings.pairAndConnect),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              strings.savedHosts,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            if (controller.savedHosts.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(strings.noSavedHosts, style: Theme.of(context).textTheme.bodySmall),
              )
            else
              ...controller.savedHosts.map((host) => Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _SavedHostCard(host: host, controller: controller, strings: strings),
                  )),
          ],
        ),
      ),
    );
  }
}

class _SavedHostCard extends StatelessWidget {
  const _SavedHostCard({
    required this.host,
    required this.controller,
    required this.strings,
  });

  final HostProfile host;
  final SessionController controller;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        title: Text(host.daemonName, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(host.url, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            FilledButton.tonal(
              onPressed: controller.isBusy ? null : () => controller.connectSavedHost(host),
              child: Text(strings.connect),
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 18),
              onPressed: controller.isBusy ? null : () => controller.removeSavedHost(host.daemonIdentityPub),
            ),
          ],
        ),
      ),
    );
  }
}

class _WideDualPaneShell extends StatelessWidget {
  const _WideDualPaneShell({
    required this.controller,
    required this.promptController,
    required this.strings,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    return Row(
      key: const Key('wide_dual_pane_shell'),
      children: [
        SizedBox(
          width: 300,
          child: _ThreadListPane(controller: controller, strings: strings),
        ),
        const VerticalDivider(width: 1),
        Expanded(
          child: controller.selectedThreadId == null
              ? Center(child: Text(strings.selectThreadHint))
              : _ConversationPane(
                  controller: controller,
                  promptController: promptController,
                  strings: strings,
                  showBackButton: false,
                ),
        ),
      ],
    );
  }
}

class _NarrowSinglePaneShell extends StatelessWidget {
  const _NarrowSinglePaneShell({
    required this.controller,
    required this.promptController,
    required this.strings,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    if (controller.selectedThreadId == null) {
      return KeyedSubtree(
        key: const Key('narrow_thread_list'),
        child: _ThreadListPane(controller: controller, strings: strings),
      );
    }
    return KeyedSubtree(
      key: const Key('narrow_conversation_pane'),
      child: _ConversationPane(
        controller: controller,
        promptController: promptController,
        strings: strings,
        showBackButton: true,
      ),
    );
  }
}

class _ThreadListPane extends StatelessWidget {
  const _ThreadListPane({required this.controller, required this.strings});

  final SessionController controller;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    if (controller.threads.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(strings.noThreadsYet, textAlign: TextAlign.center),
        ),
      );
    }
    return ListView.separated(
      itemCount: controller.threads.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, idx) {
        final t = controller.threads[idx];
        final selected = t.threadId == controller.selectedThreadId;
        return ListTile(
          selected: selected,
          title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text('${t.activeEngineId} · ${t.status} · #${t.latestSeq}',
              maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: () => controller.selectThread(t.threadId),
        );
      },
    );
  }
}

class _ConversationPane extends StatelessWidget {
  const _ConversationPane({
    required this.controller,
    required this.promptController,
    required this.strings,
    required this.showBackButton,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;
  final bool showBackButton;

  @override
  Widget build(BuildContext context) {
    final timeline = controller.activeTimeline;
    final thread = controller.activeThread;
    final isRunning = timeline?.status == 'running' || timeline?.status == 'waiting_permission';

    return Column(
      children: [
        if (showBackButton || thread != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              border: Border(bottom: BorderSide(color: Theme.of(context).colorScheme.outline)),
            ),
            child: Row(
              children: [
                if (showBackButton) ...[
                  IconButton(
                    key: const Key('back_to_threads_btn'),
                    icon: const Icon(Icons.arrow_back, size: 18),
                    tooltip: strings.backToThreads,
                    onPressed: () => controller.selectThread(null),
                  ),
                ],
                Expanded(
                  child: Text(
                    (timeline?.title.isNotEmpty == true ? timeline!.title : thread?.title) ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                if (timeline?.config.currentModeId != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Chip(
                      label: Text(timeline!.config.currentModeId!, style: const TextStyle(fontSize: 11)),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.all(14),
            itemCount: timeline?.entries.length ?? 0,
            itemBuilder: (context, idx) {
              final entry = timeline!.entries[idx];
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _TimelineEntryTile(entry: entry, strings: strings),
              );
            },
          ),
        ),
        if (timeline != null && timeline.pendingPermissions.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 220),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: timeline.pendingPermissions
                    .map(
                      (perm) => _PermissionBanner(
                        permission: perm,
                        strings: strings,
                        onSelect: (optId) => controller.replyPermission(
                          requestId: perm.requestId,
                          outcome: 'selected',
                          optionId: optId,
                        ),
                        onCancel: () => controller.replyPermission(
                          requestId: perm.requestId,
                          outcome: 'cancelled',
                        ),
                      ),
                    )
                    .toList(growable: false),
              ),
            ),
          ),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            border: Border(top: BorderSide(color: Theme.of(context).colorScheme.outline)),
          ),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('prompt_input_field'),
                  controller: promptController,
                  decoration: InputDecoration(hintText: strings.promptHint),
                  onSubmitted: (val) async {
                    if (!isRunning && val.trim().isNotEmpty) {
                      final ok = await controller.sendPrompt(val);
                      if (ok && promptController.text == val) {
                        promptController.clear();
                      }
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              if (isRunning)
                FilledButton.tonal(
                  key: const Key('cancel_turn_btn'),
                  onPressed: () => controller.cancelTurn(),
                  child: Text(strings.stopTurn),
                )
              else
                FilledButton(
                  key: const Key('send_prompt_btn'),
                  onPressed: () async {
                    final text = promptController.text;
                    if (text.trim().isEmpty) return;
                    final ok = await controller.sendPrompt(text);
                    if (ok && promptController.text == text) {
                      promptController.clear();
                    }
                  },
                  child: Text(strings.send),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _TimelineEntryTile extends StatelessWidget {
  const _TimelineEntryTile({required this.entry, required this.strings});

  final TimelineEntry entry;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    switch (entry.kind) {
      case TimelineEntryKind.segmentDivider:
        final label = entry.title ?? (entry.recovered ? strings.sessionRecovered : strings.sessionStarted);
        return Center(
          child: Text(
            '$label · ${entry.engineId ?? 'acp'}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      case TimelineEntryKind.userMessage:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.primary,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(entry.text, style: const TextStyle(color: Colors.white)),
          ),
        );
      case TimelineEntryKind.assistantTurn:
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (entry.thought.isNotEmpty)
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(strings.thinkingLabel, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(entry.thought, style: Theme.of(context).textTheme.bodySmall),
                      ),
                    ],
                  ),
                if (entry.text.isNotEmpty) SelectableText(entry.text),
              ],
            ),
          ),
        );
      case TimelineEntryKind.toolCall:
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.build_outlined, size: 15),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        entry.title ?? strings.toolFallback,
                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (entry.status != null)
                      Text(entry.status!, style: Theme.of(context).textTheme.bodySmall),
                  ],
                ),
                if (entry.locations.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(entry.locations.join(', '), style: Theme.of(context).textTheme.bodySmall),
                  ),
                if (entry.diffs.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      entry.diffs.map((d) => '${d.path}\n+ ${d.newText}').join('\n'),
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                    ),
                  ),
              ],
            ),
          ),
        );
      case TimelineEntryKind.error:
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Text(
              entry.text.isNotEmpty ? entry.text : strings.unknownError,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        );
    }
  }
}

class _PermissionBanner extends StatelessWidget {
  const _PermissionBanner({
    required this.permission,
    required this.strings,
    required this.onSelect,
    required this.onCancel,
  });

  final PendingPermission permission;
  final KiteonStrings strings;
  final void Function(String optionId) onSelect;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: Key('permission_banner_${permission.requestId}'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(top: BorderSide(color: Theme.of(context).colorScheme.primary, width: 1.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${strings.permissionRequired}: ${permission.title}',
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
          ),
          if (permission.locations.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(permission.locations.join(', '), style: Theme.of(context).textTheme.bodySmall),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              ...permission.options.map((opt) {
                final isAllow = opt.kind.startsWith('allow');
                return isAllow
                    ? FilledButton(
                        key: Key('perm_opt_${opt.optionId}'),
                        onPressed: () => onSelect(opt.optionId),
                        child: Text(opt.name),
                      )
                    : OutlinedButton(
                        key: Key('perm_opt_${opt.optionId}'),
                        onPressed: () => onSelect(opt.optionId),
                        child: Text(opt.name),
                      );
              }),
              TextButton(onPressed: onCancel, child: Text(strings.cancel)),
            ],
          ),
        ],
      ),
    );
  }
}
