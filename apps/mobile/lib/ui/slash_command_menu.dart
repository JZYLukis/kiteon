import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

final RegExp _slashTokenRe = RegExp(r'^/([^\s]*)$');

/// Returns matching ACP slash commands when [composerText] is actively typing a
/// leading `/command` token (no whitespace yet). Prefix matches rank first.
List<SlashCommandInfo> filterSlashCommands(
  String composerText,
  List<SlashCommandInfo> commands, {
  int maxResults = 6,
}) {
  if (commands.isEmpty) return const [];
  final match = _slashTokenRe.firstMatch(composerText);
  if (match == null) return const [];
  final query = match.group(1)!.toLowerCase();

  final prefixMatches = <SlashCommandInfo>[];
  final containsMatches = <SlashCommandInfo>[];
  final seen = <String>{};
  for (final cmd in commands) {
    final name = cmd.name.trim();
    if (name.isEmpty) continue;
    final lower = name.toLowerCase();
    if (!seen.add(lower)) continue;
    if (query.isEmpty || lower.startsWith(query)) {
      prefixMatches.add(cmd);
    } else if (lower.contains(query) || (cmd.description?.toLowerCase().contains(query) ?? false)) {
      containsMatches.add(cmd);
    }
  }
  return [...prefixMatches, ...containsMatches].take(maxResults).toList(growable: false);
}

/// Compact monochrome slash-command autocomplete strip shown directly above the
/// composer while the user types `/...`.
class SlashCommandMenu extends StatelessWidget {
  const SlashCommandMenu({
    super.key,
    required this.matches,
    required this.strings,
    required this.onSelect,
    this.maxHeight = 180,
  });

  final List<SlashCommandInfo> matches;
  final KiteonStrings strings;
  final ValueChanged<SlashCommandInfo> onSelect;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    if (matches.isEmpty) return const SizedBox.shrink();
    final c = context.colors;

    return Container(
      key: const Key('slash_command_menu'),
      margin: const EdgeInsets.only(bottom: 8),
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: c.border),
        boxShadow: context.shadows.xs,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: c.surface,
              border: Border(bottom: BorderSide(color: c.borderFaint)),
            ),
            child: Text(
              strings.slashCommandsLabel,
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontWeight: FontWeight.w600,
                color: c.foregroundSubtlest,
              ),
            ),
          ),
          Flexible(
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: matches.length,
              separatorBuilder: (_, __) => Divider(height: 1, color: c.borderFaint),
              itemBuilder: (context, index) {
                final cmd = matches[index];
                final cleanName = cmd.name.trim();
                final desc = cmd.description?.trim() ?? '';
                return InkWell(
                  key: Key('slash_cmd_$cleanName'),
                  onTap: () => onSelect(cmd),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 36),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      child: Row(
                        children: [
                          Flexible(
                            flex: desc.isEmpty ? 1 : 0,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(maxWidth: desc.isEmpty ? double.infinity : 150),
                              child: Text(
                                '/$cleanName',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiCaption,
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w700,
                                  color: c.brandAccentBright,
                                ),
                              ),
                            ),
                          ),
                          if (desc.isNotEmpty) ...[
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                desc,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
