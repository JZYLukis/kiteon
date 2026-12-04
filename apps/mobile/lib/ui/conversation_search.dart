import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

const int _kMaxRegexPatternLength = 256;
const int _kMaxMatchesPerEntry = 200;
const int _kMaxRegexMatchesPerEntry = _kMaxMatchesPerEntry;
const int _kMaxTotalSearchMatches = 2000;
const int _kMaxRegexScanLength = 200000;
const int _kMaxQuantifiedRegexScanLength = 25000;
const int _kMaxUnboundedQuantifiers = 1;
const int _kMaxOptionalQuantifiers = 4;
const int _kMaxAlternationGroups = 3;
final RegExp _whitespaceRe = RegExp(r'\s+');

({int end, bool variableRepeat, bool repeatsMultiple, bool overflow})? _readBracedQuantifier(
  String pattern,
  int start,
) {
  if (start >= pattern.length || pattern.codeUnitAt(start) != 0x7B) return null;
  var i = start + 1;
  final minStart = i;
  while (i < pattern.length) {
    final c = pattern.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) break;
    i++;
  }
  if (i == minStart) return null;
  final minDigits = i - minStart;
  final minCount = minDigits > 6 ? null : int.tryParse(pattern.substring(minStart, i));
  var hasComma = false;
  int? maxCount = minCount;
  var maxOverflow = false;
  if (i < pattern.length && pattern.codeUnitAt(i) == 0x2C) {
    hasComma = true;
    i++;
    final maxStart = i;
    while (i < pattern.length) {
      final c = pattern.codeUnitAt(i);
      if (c < 0x30 || c > 0x39) break;
      i++;
    }
    final maxDigits = i - maxStart;
    if (maxDigits == 0) {
      maxCount = null;
    } else if (maxDigits > 6) {
      maxOverflow = true;
      maxCount = null;
    } else {
      maxCount = int.tryParse(pattern.substring(maxStart, i));
    }
  }
  if (i >= pattern.length || pattern.codeUnitAt(i) != 0x7D) return null;
  final overflow = minCount == null || maxOverflow;
  final variableRepeat = overflow || (hasComma && (maxCount == null || maxCount > minCount));
  final repeatsMultiple = overflow || maxCount == null || maxCount >= 2 || minCount >= 2;
  return (
    end: i,
    variableRepeat: variableRepeat,
    repeatsMultiple: repeatsMultiple,
    overflow: overflow,
  );
}

/// Linear-time pre-check rejecting catastrophic backtracking (ReDoS) patterns:
/// 1. Overly long regex patterns (> 256 chars) or huge braced quantifiers (> 6 digits)
/// 2. Nested quantifiers including optional `?` and `{0,1}`: `(a+)+`, `(a?a)+`, `(a{0,1}a)+`, `(.*)+`
/// 3. Quantified alternation groups: `(a|aa)+`
/// 4. Quantified backreferences: `(a+)\1+`, `(?<x>a+)\k<x>*`
/// 5. Multiple ungrouped unbounded quantifiers (`.*.*.*!$`)
bool isPotentiallyUnsafeRegex(String pattern) {
  if (pattern.length > _kMaxRegexPatternLength) return true;

  final groupHasQuantifier = <bool>[];
  final groupHasAlternation = <bool>[];
  var inCharClass = false;
  var unboundedCount = 0;
  var optionalCount = 0;
  var alternationGroupCount = 0;

  for (var i = 0; i < pattern.length; i++) {
    final c = pattern.codeUnitAt(i);
    if (c == 0x5C) {
      if (i + 1 < pattern.length) {
        final esc = pattern.codeUnitAt(i + 1);
        // Reject numeric (\1..\9) and named (\k<name>) backreferences outright
        // because even unquantified backreferences after quantified captures
        // enable cubic O(N^3) backtracking (e.g. `(a+)\1b`).
        if (!inCharClass && esc >= 0x31 && esc <= 0x39) {
          return true;
        }
        if (!inCharClass && esc == 0x6B && i + 2 < pattern.length && pattern.codeUnitAt(i + 2) == 0x3C) {
          return true;
        }
      }
      i++;
      continue;
    }
    if (inCharClass) {
      if (c == 0x5D) inCharClass = false;
      continue;
    }
    if (c == 0x5B) {
      inCharClass = true;
      continue;
    }
    if (c == 0x28) {
      groupHasQuantifier.add(false);
      groupHasAlternation.add(false);
      // Skip group modifier prefix (?... so the `?` in `(?:`, `(?=`, `(?<name>` is not mistaken for a quantifier
      if (i + 1 < pattern.length && pattern.codeUnitAt(i + 1) == 0x3F) {
        i++;
      }
      continue;
    }
    if (c == 0x7C) {
      if (groupHasAlternation.isNotEmpty) {
        groupHasAlternation[groupHasAlternation.length - 1] = true;
      }
      continue;
    }
    if (c == 0x29) {
      if (groupHasQuantifier.isEmpty) continue;
      final innerHasQuantifier = groupHasQuantifier.removeLast();
      final innerHasAlternation = groupHasAlternation.removeLast();
      if (innerHasAlternation) {
        alternationGroupCount++;
        if (alternationGroupCount > _kMaxAlternationGroups) return true;
      }
      var outerQuantified = false;
      if (i + 1 < pattern.length) {
        final next = pattern.codeUnitAt(i + 1);
        if (next == 0x2B || next == 0x2A) {
          outerQuantified = true;
          unboundedCount++;
          i++;
          // Consume optional lazy modifier `+?` / `*?` without inflating optionalCount
          if (i + 1 < pattern.length && pattern.codeUnitAt(i + 1) == 0x3F) i++;
        } else if (next == 0x7B) {
          final braced = _readBracedQuantifier(pattern, i + 1);
          if (braced != null) {
            if (braced.overflow) return true;
            // Both variable `{m,n}` and fixed `{N}` (N >= 2) outer quantifiers on
            // quantified/alternation groups enable exponential backtracking: `(a|aa){30}!`.
            outerQuantified = braced.repeatsMultiple;
            if (braced.variableRepeat) unboundedCount++;
            i = braced.end;
            if (i + 1 < pattern.length && pattern.codeUnitAt(i + 1) == 0x3F) i++;
          }
        }
      }
      if ((innerHasQuantifier || innerHasAlternation) && outerQuantified) {
        return true;
      }
      if (unboundedCount > _kMaxUnboundedQuantifiers) {
        return true;
      }
      if (groupHasQuantifier.isNotEmpty && (innerHasQuantifier || outerQuantified)) {
        groupHasQuantifier[groupHasQuantifier.length - 1] = true;
      }
      if (groupHasAlternation.isNotEmpty && innerHasAlternation) {
        groupHasAlternation[groupHasAlternation.length - 1] = true;
      }
      continue;
    }
    if (c == 0x2B || c == 0x2A) {
      unboundedCount++;
      if (unboundedCount > _kMaxUnboundedQuantifiers) return true;
      if (groupHasQuantifier.isNotEmpty) {
        groupHasQuantifier[groupHasQuantifier.length - 1] = true;
      }
      // Consume trailing lazy modifier (`+?` / `*?`) without counting as optional `?`
      if (i + 1 < pattern.length && pattern.codeUnitAt(i + 1) == 0x3F) i++;
      continue;
    }
    if (c == 0x3F) {
      // Optional `?` inside a group (e.g. `(a?a)+`) OR chained optional `?`
      // (`a?a?a?...a^n`) enables exponential backtracking.
      optionalCount++;
      if (optionalCount > _kMaxOptionalQuantifiers) return true;
      if (groupHasQuantifier.isNotEmpty) {
        groupHasQuantifier[groupHasQuantifier.length - 1] = true;
      }
      // Consume lazy optional `??` modifier without double-counting
      if (i + 1 < pattern.length && pattern.codeUnitAt(i + 1) == 0x3F) i++;
      continue;
    }
    if (c == 0x7B) {
      final braced = _readBracedQuantifier(pattern, i);
      if (braced != null) {
        if (braced.overflow) return true;
        if (braced.variableRepeat) {
          unboundedCount++;
          if (unboundedCount > _kMaxUnboundedQuantifiers) return true;
        }
        if ((braced.variableRepeat || braced.repeatsMultiple) && groupHasQuantifier.isNotEmpty) {
          groupHasQuantifier[groupHasQuantifier.length - 1] = true;
        }
        i = braced.end;
        if (i + 1 < pattern.length && pattern.codeUnitAt(i + 1) == 0x3F) i++;
      }
    }
  }
  return false;
}

({RegExp? regex, String? errorCode}) compileSearchRegex(String query) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return (regex: null, errorCode: null);
  if (isPotentiallyUnsafeRegex(trimmed)) {
    return (regex: null, errorCode: 'UNSAFE_REGEX');
  }
  try {
    return (
      regex: RegExp(trimmed, caseSensitive: false, multiLine: true, unicode: true),
      errorCode: null,
    );
  } on FormatException {
    return (regex: null, errorCode: 'INVALID_REGEX');
  }
}

bool _patternHasQuantifier(String pattern) {
  var inCharClass = false;
  for (var i = 0; i < pattern.length; i++) {
    final c = pattern.codeUnitAt(i);
    if (c == 0x5C) {
      i++;
      continue;
    }
    if (inCharClass) {
      if (c == 0x5D) inCharClass = false;
      continue;
    }
    if (c == 0x5B) {
      inCharClass = true;
      continue;
    }
    if (c == 0x2A || c == 0x2B || c == 0x3F || c == 0x7B || c == 0x28 || c == 0x7C) {
      return true;
    }
  }
  return false;
}

String _clipScanSource(String source, {int maxLen = _kMaxRegexScanLength}) {
  if (source.length <= maxLen) return source;
  var end = maxLen;
  final last = source.codeUnitAt(end - 1);
  if (last >= 0xD800 && last <= 0xDBFF) end--;
  return source.substring(0, end);
}

List<({int start, int end})> _findLiteralRanges(String haystack, String needle) {
  final ranges = <({int start, int end})>[];
  var from = 0;
  while (from <= haystack.length - needle.length) {
    final start = haystack.indexOf(needle, from);
    if (start < 0) break;
    ranges.add((start: start, end: start + needle.length));
    if (ranges.length >= _kMaxMatchesPerEntry) break;
    from = start + needle.length;
  }
  return ranges;
}

/// Finds match ranges within [source].
/// Literal mode uses phrase-first matching and falls back to multi-term AND;
/// regex mode uses ReDoS-guarded compilation and bounded scan windows.
List<({int start, int end})> findSearchMatchRanges(
  String source,
  String query, {
  bool useRegex = false,
  RegExp? compiledRegex,
}) {
  if (source.isEmpty) return const [];
  final trimmed = query.trim();
  if (trimmed.isEmpty) return const [];

  if (useRegex) {
    final re = compiledRegex ?? compileSearchRegex(trimmed).regex;
    if (re == null) return const [];
    final maxLen = _patternHasQuantifier(re.pattern) ? _kMaxQuantifiedRegexScanLength : _kMaxRegexScanLength;
    final scanSource = _clipScanSource(source, maxLen: maxLen);
    final ranges = <({int start, int end})>[];
    for (final m in re.allMatches(scanSource)) {
      if (m.end <= m.start) continue;
      ranges.add((start: m.start, end: m.end));
      if (ranges.length >= _kMaxRegexMatchesPerEntry) break;
    }
    return ranges;
  }

  final terms = trimmed
      .toLowerCase()
      .split(_whitespaceRe)
      .where((t) => t.isNotEmpty)
      .toSet()
      .toList(growable: false);
  if (terms.isEmpty) return const [];

  final haystack = source.toLowerCase();
  if (terms.length == 1) {
    return _findLiteralRanges(haystack, terms.first);
  }
  final phrase = trimmed.toLowerCase();
  if (haystack.contains(phrase)) {
    return _findLiteralRanges(haystack, phrase);
  }

  final raw = <({int start, int end})>[];
  for (final term in terms) {
    final found = _findLiteralRanges(haystack, term);
    if (found.isEmpty) return const [];
    raw.addAll(found);
  }
  raw.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : a.end.compareTo(b.end));
  final merged = <({int start, int end})>[];
  for (final r in raw) {
    if (merged.isEmpty || r.start > merged.last.end) {
      merged.add(r);
    } else if (r.end > merged.last.end) {
      merged[merged.length - 1] = (start: merged.last.start, end: r.end);
    }
  }
  return merged;
}

@immutable
class TimelineSearchResult {
  const TimelineSearchResult({
    required this.matchingEntryIndices,
    required this.totalMatches,
    this.errorCode,
  });

  final List<int> matchingEntryIndices;
  final int totalMatches;
  final String? errorCode;
}

void _appendSearchableRawInput(Map<String, Object?>? rawInput, List<String> parts) {
  if (rawInput == null || rawInput.isEmpty) return;
  var added = 0;
  for (final kv in rawInput.entries) {
    if (added >= 16) break;
    final val = kv.value;
    if (kv.key == 'todos' && val is List) {
      for (final item in val.take(24)) {
        if (item is Map<Object?, Object?>) {
          final text = (item['content'] ?? item['text'] ?? item['title'] ?? item['subject'])?.toString().trim();
          if (text != null && text.isNotEmpty) {
            parts.add(text.length > 300 ? text.substring(0, 300) : text);
            added++;
          }
        } else if (item is String && item.trim().isNotEmpty) {
          final trimmed = item.trim();
          parts.add(trimmed.length > 300 ? trimmed.substring(0, 300) : trimmed);
          added++;
        }
      }
      continue;
    }
    if (val is String && val.trim().isNotEmpty) {
      final trimmed = val.trim();
      parts.add(trimmed.length > 600 ? trimmed.substring(0, 600) : trimmed);
      added++;
    } else if (val is List) {
      final joined = val.whereType<String>().map((s) => s.trim()).where((s) => s.isNotEmpty).take(8).join(' ');
      if (joined.isNotEmpty) {
        parts.add(joined.length > 600 ? joined.substring(0, 600) : joined);
        added++;
      }
    }
  }
}

String _searchableTextForEntry(TimelineEntry entry) {
  final sub = entry.subagent;
  final parts = <String>[
    if (entry.title != null && entry.title!.isNotEmpty) entry.title!,
    if (entry.toolName != null && entry.toolName!.isNotEmpty) entry.toolName!,
    if (entry.thought.isNotEmpty) entry.thought,
    if (entry.text.isNotEmpty) entry.text,
    if (entry.rawOutput != null && entry.rawOutput!.isNotEmpty) entry.rawOutput!,
    if (sub != null) ...[
      if (sub.agentType != null && sub.agentType!.isNotEmpty) sub.agentType!,
      if (sub.title != null && sub.title!.isNotEmpty) sub.title!,
      if (sub.description != null && sub.description!.isNotEmpty) sub.description!,
      if (sub.subtitle != null && sub.subtitle!.isNotEmpty) sub.subtitle!,
      if (sub.prompt != null && sub.prompt!.isNotEmpty) sub.prompt!,
      if (sub.currentActivity != null && sub.currentActivity!.isNotEmpty) sub.currentActivity!,
      if (sub.result != null && sub.result!.isNotEmpty) sub.result!,
      for (final step in sub.steps) ...[
        if (step.title != null && step.title!.isNotEmpty) step.title!,
        if (step.text != null && step.text!.isNotEmpty) step.text!,
      ],
    ],
    ...entry.locations,
    for (final d in entry.diffs) ...[d.path, d.newText],
  ];
  _appendSearchableRawInput(entry.rawInput, parts);
  return parts.join('\n');
}

/// Searches all [entries] in order and returns indices of matching timeline rows.
TimelineSearchResult searchTimelineEntries(
  List<TimelineEntry> entries,
  String query, {
  bool useRegex = false,
}) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) {
    return const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
  }

  RegExp? compiled;
  if (useRegex) {
    final res = compileSearchRegex(trimmed);
    if (res.errorCode != null) {
      return TimelineSearchResult(matchingEntryIndices: const [], totalMatches: 0, errorCode: res.errorCode);
    }
    compiled = res.regex;
  }

  final indices = <int>[];
  var total = 0;
  for (var i = 0; i < entries.length; i++) {
    final text = _searchableTextForEntry(entries[i]);
    if (text.isEmpty) continue;
    final ranges = findSearchMatchRanges(text, trimmed, useRegex: useRegex, compiledRegex: compiled);
    if (ranges.isNotEmpty) {
      indices.add(i);
      total += ranges.length;
      if (total >= _kMaxTotalSearchMatches) break;
    }
  }
  return TimelineSearchResult(matchingEntryIndices: indices, totalMatches: total);
}

/// Compact inline conversation search bar rendered under the conversation header.
class ConversationSearchBar extends StatefulWidget {
  const ConversationSearchBar({
    super.key,
    required this.controller,
    required this.strings,
    required this.useRegex,
    required this.activeMatchPosition,
    required this.matchCount,
    required this.errorCode,
    required this.onChanged,
    required this.onToggleRegex,
    required this.onPrev,
    required this.onNext,
    required this.onClose,
    this.debounceDuration = const Duration(milliseconds: 95),
  });

  final TextEditingController controller;
  final KiteonStrings strings;
  final bool useRegex;
  final int activeMatchPosition;
  final int matchCount;
  final String? errorCode;
  final ValueChanged<String> onChanged;
  final VoidCallback onToggleRegex;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onClose;
  final Duration debounceDuration;

  @override
  State<ConversationSearchBar> createState() => _ConversationSearchBarState();
}

class _ConversationSearchBarState extends State<ConversationSearchBar> {
  Timer? _debounceTimer;
  late final FocusNode _fieldFocusNode = FocusNode(
    onKeyEvent: _handleFieldKeyEvent,
  );

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _fieldFocusNode.dispose();
    super.dispose();
  }

  bool _flushDebounce() {
    final wasActive = _debounceTimer?.isActive ?? false;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (wasActive) {
      widget.onChanged(widget.controller.text);
    }
    return wasActive;
  }

  void _handleTextChanged(String value) {
    _debounceTimer?.cancel();
    if (widget.debounceDuration <= Duration.zero) {
      _debounceTimer = null;
      widget.onChanged(value);
      return;
    }
    _debounceTimer = Timer(widget.debounceDuration, () {
      _debounceTimer = null;
      if (!mounted) return;
      widget.onChanged(widget.controller.text);
    });
  }

  void _navigateMatch({required bool reverse}) {
    final flushed = _flushDebounce();
    void dispatch() {
      if (!mounted || widget.matchCount <= 0) return;
      if (reverse) {
        widget.onPrev();
      } else {
        widget.onNext();
      }
    }

    if (flushed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => dispatch());
    } else {
      dispatch();
    }
  }

  KeyEventResult _handleFieldKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      final isShift = HardwareKeyboard.instance.isShiftPressed;
      _navigateMatch(reverse: isShift);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final errorText = switch (widget.errorCode) {
      'UNSAFE_REGEX' => widget.strings.unsafeRegexError,
      'INVALID_REGEX' => widget.strings.invalidRegexError,
      _ => null,
    };

    return Container(
      key: const Key('conv_search_bar'),
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      decoration: BoxDecoration(
        color: c.header,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('conv_search_field'),
                  controller: widget.controller,
                  focusNode: _fieldFocusNode,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  onChanged: _handleTextChanged,
                  onSubmitted: (_) => _navigateMatch(reverse: false),
                  style: const TextStyle(fontSize: AppType.uiCaption),
                  decoration: InputDecoration(
                    hintText: widget.strings.searchThreadHint,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              InkWell(
                key: const Key('conv_search_regex_btn'),
                borderRadius: BorderRadius.circular(AppRadius.sm),
                onTap: () {
                  _flushDebounce();
                  widget.onToggleRegex();
                },
                child: Tooltip(
                  message: widget.strings.regexToggleTooltip,
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                    decoration: BoxDecoration(
                      color: widget.useRegex ? c.brandAccent.withValues(alpha: AppAlpha.light) : c.surface,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(color: widget.useRegex ? c.brandAccent : c.border),
                    ),
                    child: Text(
                      '.*',
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w700,
                        color: widget.useRegex ? c.brandAccentBright : c.foregroundSubtle,
                      ),
                    ),
                  ),
                ),
              ),
              if (widget.controller.text.trim().isNotEmpty && errorText == null)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 64),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    child: Text(
                      widget.matchCount > 0
                          ? '${widget.activeMatchPosition + 1}/${widget.matchCount}'
                          : '0/0',
                      key: const Key('conv_search_counter'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: AppType.uiXs, fontFamily: 'monospace', color: c.foregroundSubtle),
                    ),
                  ),
                ),
              IconButton(
                key: const Key('conv_search_prev_btn'),
                style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                padding: EdgeInsets.zero,
                tooltip: widget.strings.prevMatch,
                icon: const Icon(Icons.keyboard_arrow_up, size: 18),
                onPressed: widget.matchCount > 0 ? widget.onPrev : null,
              ),
              IconButton(
                key: const Key('conv_search_next_btn'),
                style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                padding: EdgeInsets.zero,
                tooltip: widget.strings.nextMatch,
                icon: const Icon(Icons.keyboard_arrow_down, size: 18),
                onPressed: widget.matchCount > 0 ? widget.onNext : null,
              ),
              IconButton(
                key: const Key('conv_search_close_btn'),
                style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                padding: EdgeInsets.zero,
                tooltip: widget.strings.close,
                icon: const Icon(Icons.close, size: 17),
                onPressed: () {
                  _flushDebounce();
                  widget.onClose();
                },
              ),
            ],
          ),
          if (errorText != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                errorText,
                key: const Key('conv_search_error'),
                style: TextStyle(fontSize: AppType.uiXs, color: c.destructive),
              ),
            ),
        ],
      ),
    );
  }
}
