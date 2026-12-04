import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

final RegExp _slashTokenRe = RegExp(r'^/([^\s]*)$');
final RegExp _slashFirstWsRe = RegExp(r'\s');

String? _extractLeadingSlashQuery(String composerText, {int? cursorOffset}) {
  if (cursorOffset == null) {
    final match = _slashTokenRe.firstMatch(composerText);
    return match?.group(1);
  }
  if (!composerText.startsWith('/')) return null;
  final wsIdx = composerText.indexOf(_slashFirstWsRe);
  final tokenEnd = wsIdx >= 0 ? wsIdx : composerText.length;
  if (cursorOffset < 1 || cursorOffset > tokenEnd) return null;
  return composerText.substring(1, tokenEnd);
}

/// Replaces ONLY the leading `/token` in [current] with `/<commandName> `
/// while preserving any trailing draft text after the token.
TextEditingValue applySlashCommandSelection(
  TextEditingValue current,
  String commandName,
) {
  final clean = commandName.trim();
  final replacement = '/$clean';
  final text = current.text;
  if (!text.startsWith('/')) {
    final trimmedLeft = text.trimLeft();
    if (trimmedLeft.isEmpty) {
      final out = '$replacement ';
      return TextEditingValue(
        text: out,
        selection: TextSelection.collapsed(offset: out.length),
      );
    }
    final out = '$replacement $trimmedLeft';
    return TextEditingValue(
      text: out,
      selection: TextSelection.collapsed(offset: replacement.length + 1),
    );
  }
  final wsIdx = text.indexOf(_slashFirstWsRe);
  final tokenEnd = wsIdx >= 0 ? wsIdx : text.length;
  final tail = text.substring(tokenEnd);
  final needsSpace = tail.isEmpty ||
      (!tail.startsWith(' ') &&
          !tail.startsWith('\t') &&
          !tail.startsWith('\n'));
  final inserted = needsSpace ? '$replacement ' : replacement;
  final nextText = '$inserted$tail';
  final cursorPos = needsSpace
      ? inserted.length
      : (tail.startsWith(' ') ? replacement.length + 1 : replacement.length);
  return TextEditingValue(
    text: nextText,
    selection: TextSelection.collapsed(offset: cursorPos.clamp(0, nextText.length)),
  );
}

/// Returns matching ACP slash commands when [composerText] is actively typing a
/// leading `/command` token. Prefix matches rank first.
List<SlashCommandInfo> filterSlashCommands(
  String composerText,
  List<SlashCommandInfo> commands, {
  int maxResults = 6,
  int? cursorOffset,
}) {
  if (commands.isEmpty) return const [];
  final rawQuery =
      _extractLeadingSlashQuery(composerText, cursorOffset: cursorOffset);
  if (rawQuery == null) return const [];
  final query = rawQuery.toLowerCase();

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
class SlashCommandMenu extends StatefulWidget {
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
  State<SlashCommandMenu> createState() => _SlashCommandMenuState();
}

class _SlashCommandMenuState extends State<SlashCommandMenu> {
  int _highlightedIndex = 0;
  bool _handlerRegistered = false;

  @override
  void initState() {
    super.initState();
    _syncKeyHandler();
  }

  @override
  void didUpdateWidget(covariant SlashCommandMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.matches.length != oldWidget.matches.length ||
        !_sameCommandNames(widget.matches, oldWidget.matches)) {
      _highlightedIndex = 0;
    } else if (_highlightedIndex >= widget.matches.length) {
      _highlightedIndex = 0;
    }
    _syncKeyHandler();
  }

  @override
  void dispose() {
    if (_handlerRegistered) {
      HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
      _handlerRegistered = false;
    }
    super.dispose();
  }

  static bool _sameCommandNames(
    List<SlashCommandInfo> a,
    List<SlashCommandInfo> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].name != b[i].name) return false;
    }
    return true;
  }

  void _syncKeyHandler() {
    final shouldRegister = widget.matches.isNotEmpty;
    if (shouldRegister && !_handlerRegistered) {
      HardwareKeyboard.instance.addHandler(_handleHardwareKey);
      _handlerRegistered = true;
    } else if (!shouldRegister && _handlerRegistered) {
      HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
      _handlerRegistered = false;
    }
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted || widget.matches.isEmpty) return false;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;

    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() {
        _highlightedIndex = (_highlightedIndex + 1) % widget.matches.length;
      });
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() {
        _highlightedIndex =
            (_highlightedIndex - 1 + widget.matches.length) % widget.matches.length;
      });
      return true;
    }
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.tab) {
      final idx = _highlightedIndex.clamp(0, widget.matches.length - 1);
      widget.onSelect(widget.matches[idx]);
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.matches.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    final activeIdx = _highlightedIndex.clamp(0, widget.matches.length - 1);

    return Container(
      key: const Key('slash_command_menu'),
      margin: const EdgeInsets.only(bottom: 8),
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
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
              widget.strings.slashCommandsLabel,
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
              itemCount: widget.matches.length,
              separatorBuilder: (_, __) => Divider(height: 1, color: c.borderFaint),
              itemBuilder: (context, index) {
                final cmd = widget.matches[index];
                final cleanName = cmd.name.trim();
                final desc = cmd.description?.trim() ?? '';
                final highlighted = index == activeIdx;
                return Semantics(
                  button: true,
                  selected: highlighted,
                  label: '/$cleanName',
                  child: Material(
                    color: highlighted ? c.selected : Colors.transparent,
                    child: InkWell(
                      key: Key('slash_cmd_$cleanName'),
                      onTap: () => widget.onSelect(cmd),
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
