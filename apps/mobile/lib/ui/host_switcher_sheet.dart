import 'package:flutter/material.dart';

import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/host_store.dart';
import '../state/session_controller.dart';
import 'backend_capability_card.dart';
import 'pairing_page.dart';
import 'qr_scan_page.dart';
import 'wide_layout_widgets.dart';

/// Bottom sheet opened from the Task Home top bar to switch hosts, pair a new
/// host via QR/URI, remove saved hosts, or toggle offline Demo Mode.
Future<void> showHostSwitcherSheet({
  required BuildContext context,
  required SessionController controller,
  required KiteonStrings strings,
  QrScannerSurfaceBuilder? qrScannerSurfaceBuilder,
}) {
  final rootNav = Navigator.of(context, rootNavigator: true);
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) {
      return ListenableBuilder(
        listenable: controller,
        builder: (listCtx, _) {
          final c = listCtx.colors;
          final hosts = controller.savedHosts;
          return SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(listCtx).height * 0.75),
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          strings.hostsTitle,
                          style: const TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (controller.isConnected && !controller.isDemoMode) ...[
                        IconButton(
                          key: const Key('sheet_reconnect_sync_btn'),
                          visualDensity: VisualDensity.compact,
                          tooltip: strings.reconnectSync,
                          onPressed: controller.isBusy
                              ? null
                              : () {
                                  Navigator.of(sheetCtx).pop();
                                  controller.reconnectAndSync();
                                },
                          icon: const Icon(Icons.sync, size: 18),
                        ),
                        TextButton.icon(
                          key: const Key('sheet_disconnect_btn'),
                          onPressed: () {
                            Navigator.of(sheetCtx).pop();
                            controller.disconnect();
                          },
                          icon: const Icon(Icons.link_off, size: 16),
                          label: Text(strings.disconnect),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (controller.isConnected &&
                      controller.backendCapabilities != null) ...[
                    Builder(
                      builder: (_) {
                        final capSnap = controller.backendCapabilities!;
                        final supported =
                            countSupportedCapabilities(capSnap.capabilities);
                        final isLive = capSnap.isLiveDesktop;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Card(
                            key: const Key('host_sheet_capability_summary'),
                            child: ListTile(
                              dense: true,
                              leading: Icon(
                                isLive
                                    ? Icons.sync_alt
                                    : Icons.terminal_outlined,
                                size: 20,
                                color: isLive
                                    ? c.brandAccentBright
                                    : c.foregroundSubtle,
                              ),
                              title: Text(
                                capSnap.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: AppType.uiBase,
                                ),
                              ),
                              subtitle: Text(
                                '${isLive ? strings.continuityLiveDesktop : strings.continuityHeadlessLocal} · ${strings.capabilitiesSupportedCount(supported, 15)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtle,
                                ),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    strings.capabilitiesDetailsAction,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w600,
                                      color: c.brandAccentBright,
                                    ),
                                  ),
                                  const SizedBox(width: 2),
                                  Icon(
                                    Icons.chevron_right,
                                    size: 18,
                                    color: c.foregroundSubtle,
                                  ),
                                ],
                              ),
                              onTap: () {
                                Navigator.of(sheetCtx).pop();
                                showBackendCapabilitiesSheet(
                                  context: context,
                                  controller: controller,
                                  strings: strings,
                                );
                              },
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                  if (controller.lastError != null && controller.lastError!.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Container(
                        key: const Key('host_sheet_error_banner'),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: c.destructive.withValues(alpha: AppAlpha.light),
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(color: c.destructive.withValues(alpha: AppAlpha.mid)),
                        ),
                        child: Text(
                          formatUserFriendlyError(controller.lastError!, strings),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: AppType.uiXs, color: c.destructive),
                        ),
                      ),
                    ),
                  if (hosts.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        strings.noSavedHosts,
                        style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle),
                      ),
                    )
                  else
                    WideTwoColumnGrid(
                      key: const Key('host_switcher_grid'),
                      rowSpacing: 8,
                      children: [
                        for (final host in hosts)
                          Card(
                            margin: EdgeInsets.zero,
                            child: ListTile(
                              key: Key('saved_host_tile_${host.daemonId}'),
                              dense: true,
                              leading: Icon(
                                Icons.computer_outlined,
                                size: 20,
                                color: (!controller.isDemoMode &&
                                        controller.activeHost?.daemonIdentityPub == host.daemonIdentityPub &&
                                        controller.isConnected)
                                    ? c.success
                                    : c.foregroundSubtle,
                              ),
                              title: Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 220),
                                    child: Text(
                                      host.daemonName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: AppType.uiBase),
                                    ),
                                  ),
                                  if (!controller.isDemoMode &&
                                      controller.activeHost?.daemonIdentityPub == host.daemonIdentityPub)
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: c.brandAccent.withValues(alpha: AppAlpha.light),
                                        borderRadius: BorderRadius.circular(AppRadius.pill),
                                      ),
                                      child: Text(
                                        strings.activeHostBadge,
                                        style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          color: c.brandAccentBright,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  if (host.relayUrl != null && host.relayUrl!.isNotEmpty)
                                    Container(
                                      key: Key('host_relay_badge_${host.daemonId}'),
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: c.accent,
                                        borderRadius: BorderRadius.circular(AppRadius.pill),
                                      ),
                                      child: Text(
                                        strings.transportRelay,
                                        style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          color: c.foregroundSubtle,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              subtitle: Text(
                                host.relayUrl != null && host.relayUrl!.isNotEmpty
                                    ? '${host.url}\n${strings.transportRelay}: ${host.relayUrl}'
                                    : host.url,
                                maxLines: host.relayUrl != null ? 2 : 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    key: Key('edit_host_btn_${host.daemonId}'),
                                    visualDensity: VisualDensity.compact,
                                    tooltip: strings.editHostTooltip,
                                    icon: Icon(Icons.edit_outlined, size: 17, color: c.foregroundSubtle),
                                    onPressed: controller.isBusy
                                        ? null
                                        : () async {
                                            final edited = await showDialog<({String name, String url, String relayUrl})>(
                                              context: listCtx,
                                              builder: (_) => _EditHostDialog(host: host, strings: strings),
                                            );
                                            if (edited != null) {
                                              await controller.updateSavedHost(
                                                daemonIdentityPub: host.daemonIdentityPub,
                                                daemonName: edited.name,
                                                url: edited.url,
                                                relayUrl: edited.relayUrl,
                                              );
                                            }
                                          },
                                  ),
                                  IconButton(
                                    key: Key('remove_host_btn_${host.daemonId}'),
                                    visualDensity: VisualDensity.compact,
                                    tooltip: strings.removeHostTooltip,
                                    icon: Icon(Icons.delete_outline, size: 18, color: c.foregroundSubtle),
                                    onPressed: controller.isBusy
                                        ? null
                                        : () async {
                                            final isActive = !controller.isDemoMode &&
                                                controller.activeHost?.daemonIdentityPub ==
                                                    host.daemonIdentityPub;
                                            final confirmed = await showDialog<bool>(
                                              context: listCtx,
                                              builder: (dlgCtx) {
                                                final dc = dlgCtx.colors;
                                                return AlertDialog(
                                                  title: Text(strings.removeHostConfirmTitle),
                                                  content: Text(
                                                    strings.removeHostConfirmBody(
                                                      host.daemonName,
                                                      isActive: isActive,
                                                    ),
                                                  ),
                                                  actions: [
                                                    TextButton(
                                                      key: const Key('cancel_remove_host_btn'),
                                                      onPressed: () => Navigator.of(dlgCtx).pop(false),
                                                      child: Text(strings.cancel),
                                                    ),
                                                    FilledButton(
                                                      key: const Key('confirm_remove_host_btn'),
                                                      style: FilledButton.styleFrom(
                                                        backgroundColor: dc.destructive,
                                                        foregroundColor:
                                                            Theme.of(dlgCtx).brightness == Brightness.dark
                                                                ? dc.onBrand
                                                                : Colors.white,
                                                      ),
                                                      onPressed: () => Navigator.of(dlgCtx).pop(true),
                                                      child: Text(strings.removeHostAction),
                                                    ),
                                                  ],
                                                );
                                              },
                                            );
                                            if (confirmed != true || !sheetCtx.mounted) return;
                                            await controller.removeSavedHost(host.daemonIdentityPub);
                                            if (!controller.shouldShowTaskHome && sheetCtx.mounted) {
                                              Navigator.of(sheetCtx).pop();
                                            }
                                          },
                                  ),
                                ],
                              ),
                              onTap: controller.isBusy
                                  ? null
                                  : () {
                                      Navigator.of(sheetCtx).pop();
                                      controller.connectSavedHost(host);
                                    },
                            ),
                          ),
                      ],
                    ),
                  const Divider(height: 20),
                  ListTile(
                    key: const Key('sheet_add_host_btn'),
                    dense: true,
                    leading: Icon(Icons.qr_code_scanner, size: 20, color: c.brandAccentBright),
                    title: Text(strings.addHost, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text(
                      strings.addHostSubtitle,
                      style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                    ),
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      rootNav.push<bool>(
                        MaterialPageRoute<bool>(
                          builder: (_) => PairingPage(
                            controller: controller,
                            strings: strings,
                            isModal: true,
                            qrScannerSurfaceBuilder: qrScannerSurfaceBuilder,
                          ),
                        ),
                      );
                    },
                  ),
                  if (controller.isDemoMode)
                    ListTile(
                      key: const Key('sheet_exit_demo_btn'),
                      dense: true,
                      leading: Icon(Icons.logout, size: 20, color: c.warning),
                      title: Text(strings.exitDemo),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        controller.exitDemoMode();
                      },
                    )
                  else
                    ListTile(
                      key: const Key('sheet_enter_demo_btn'),
                      dense: true,
                      leading: Icon(Icons.play_circle_outline, size: 20, color: c.foregroundSubtle),
                      title: Text(strings.tryOfflineDemo),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        controller.enterDemoMode();
                      },
                    ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}

class _EditHostDialog extends StatefulWidget {
  const _EditHostDialog({required this.host, required this.strings});

  final HostProfile host;
  final KiteonStrings strings;

  @override
  State<_EditHostDialog> createState() => _EditHostDialogState();
}

class _EditHostDialogState extends State<_EditHostDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _relayCtrl;
  String? _urlError;
  String? _relayError;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.host.daemonName);
    _urlCtrl = TextEditingController(text: widget.host.url);
    _relayCtrl = TextEditingController(text: widget.host.relayUrl ?? '');
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _relayCtrl.dispose();
    super.dispose();
  }

  void _save() {
    final url = _urlCtrl.text.trim();
    final relayUrl = _relayCtrl.text.trim();
    String? nextUrlError;
    String? nextRelayError;
    if (!isValidWebSocketUrl(url)) {
      nextUrlError = widget.strings.invalidHostUrlError;
    }
    if (relayUrl.isNotEmpty && !isValidWebSocketUrl(relayUrl)) {
      nextRelayError = widget.strings.invalidRelayUrlError;
    }
    if (nextUrlError != null || nextRelayError != null) {
      setState(() {
        _urlError = nextUrlError;
        _relayError = nextRelayError;
      });
      return;
    }
    Navigator.of(context).pop<({String name, String url, String relayUrl})>((
      name: _nameCtrl.text.trim(),
      url: url,
      relayUrl: relayUrl,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.editHostTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const Key('edit_host_name_field'),
              controller: _nameCtrl,
              maxLength: 80,
              decoration: InputDecoration(
                labelText: s.hostNameLabel,
                counterText: '',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('edit_host_url_field'),
              controller: _urlCtrl,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: s.hostUrlLabel,
                errorText: _urlError,
              ),
              onChanged: (_) {
                if (_urlError != null) setState(() => _urlError = null);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('edit_host_relay_field'),
              controller: _relayCtrl,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: s.hostRelayUrlLabel,
                hintText: s.hostRelayUrlHint,
                errorText: _relayError,
              ),
              onChanged: (_) {
                if (_relayError != null) setState(() => _relayError = null);
              },
              onSubmitted: (_) => _save(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(s.cancel)),
        FilledButton(
          key: const Key('confirm_edit_host_btn'),
          onPressed: _save,
          child: Text(s.saveAction),
        ),
      ],
    );
  }
}
