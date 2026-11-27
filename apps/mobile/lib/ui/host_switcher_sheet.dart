import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'pairing_page.dart';
import 'qr_scan_page.dart';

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
                      if (controller.isConnected && !controller.isDemoMode)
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
                  ),
                  const SizedBox(height: 8),
                  if (hosts.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        strings.noSavedHosts,
                        style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle),
                      ),
                    )
                  else
                    for (final host in hosts)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Card(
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
                            title: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    host.daemonName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: AppType.uiBase),
                                  ),
                                ),
                                if (!controller.isDemoMode &&
                                    controller.activeHost?.daemonIdentityPub == host.daemonIdentityPub) ...[
                                  const SizedBox(width: 6),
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
                                ],
                              ],
                            ),
                            subtitle: Text(
                              host.url,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                            ),
                            trailing: IconButton(
                              key: Key('remove_host_btn_${host.daemonId}'),
                              tooltip: strings.removeHostTooltip,
                              icon: Icon(Icons.delete_outline, size: 18, color: c.foregroundSubtle),
                              onPressed: controller.isBusy
                                  ? null
                                  : () async {
                                      await controller.removeSavedHost(host.daemonIdentityPub);
                                      if (!controller.shouldShowTaskHome && sheetCtx.mounted) {
                                        Navigator.of(sheetCtx).pop();
                                      }
                                    },
                            ),
                            onTap: controller.isBusy
                                ? null
                                : () {
                                    Navigator.of(sheetCtx).pop();
                                    controller.connectSavedHost(host);
                                  },
                          ),
                        ),
                      ),
                  const Divider(height: 20),
                  ListTile(
                    key: const Key('sheet_add_host_btn'),
                    dense: true,
                    leading: Icon(Icons.qr_code_scanner, size: 20, color: c.brandAccentBright),
                    title: Text(strings.addHost, style: const TextStyle(fontWeight: FontWeight.w600)),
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
