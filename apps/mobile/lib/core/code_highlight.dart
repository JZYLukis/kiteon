import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:highlight/highlight.dart' as hljs;

/// Dual light/dark syntax token themes aligned with github-light / github-dark.
/// Backgrounds stay transparent so code blocks inherit Kiteon surface tokens.
abstract final class AppCodeTheme {
  static const Map<String, Color> light = {
    'keyword': Color(0xFFD73A49),
    'storage': Color(0xFFD73A49),
    'literal': Color(0xFF005CC5),
    'number': Color(0xFF005CC5),
    'string': Color(0xFF032F62),
    'regexp': Color(0xFF032F62),
    'comment': Color(0xFF6A737D),
    'quote': Color(0xFF22863A),
    'doctag': Color(0xFF6A737D),
    'title': Color(0xFF6F42C1),
    'function': Color(0xFF6F42C1),
    'class': Color(0xFF6F42C1),
    'type': Color(0xFF6F42C1),
    'built_in': Color(0xFF005CC5),
    'attr': Color(0xFF6F42C1),
    'attribute': Color(0xFF6F42C1),
    'variable': Color(0xFFB34700),
    'template-variable': Color(0xFFB34700),
    'tag': Color(0xFF22863A),
    'name': Color(0xFF22863A),
    'symbol': Color(0xFF005CC5),
    'bullet': Color(0xFFB34700),
    'section': Color(0xFF005CC5),
    'selector-tag': Color(0xFF22863A),
    'selector-class': Color(0xFF6F42C1),
    'selector-id': Color(0xFF6F42C1),
    'selector-attr': Color(0xFF005CC5),
    'selector-pseudo': Color(0xFF6F42C1),
    'template-tag': Color(0xFFD73A49),
    'addition': Color(0xFF22863A),
    'deletion': Color(0xFFB31D28),
    'emphasis': Color(0xFF24292E),
    'strong': Color(0xFF24292E),
    'code': Color(0xFF24292E),
    'subst': Color(0xFF24292E),
    'operator': Color(0xFF24292E),
    'punctuation': Color(0xFF24292E),
    'char.escape': Color(0xFF032F62),
    'string.special': Color(0xFF032F62),
    'property': Color(0xFF005CC5),
  };

  static const Map<String, Color> dark = {
    'keyword': Color(0xFFF97583),
    'storage': Color(0xFFF97583),
    'literal': Color(0xFF79B8FF),
    'number': Color(0xFF79B8FF),
    'string': Color(0xFF9ECBFF),
    'regexp': Color(0xFFDBEDFF),
    'comment': Color(0xFF8B949E),
    'quote': Color(0xFF85E89D),
    'doctag': Color(0xFF8B949E),
    'title': Color(0xFFB392F0),
    'function': Color(0xFFB392F0),
    'class': Color(0xFFB392F0),
    'type': Color(0xFFB392F0),
    'built_in': Color(0xFF79B8FF),
    'attr': Color(0xFFB392F0),
    'attribute': Color(0xFFB392F0),
    'variable': Color(0xFFFFAB70),
    'template-variable': Color(0xFFFFAB70),
    'tag': Color(0xFF85E89D),
    'name': Color(0xFF85E89D),
    'symbol': Color(0xFF79B8FF),
    'bullet': Color(0xFFFFAB70),
    'section': Color(0xFF79B8FF),
    'selector-tag': Color(0xFF85E89D),
    'selector-class': Color(0xFFB392F0),
    'selector-id': Color(0xFFB392F0),
    'selector-attr': Color(0xFF79B8FF),
    'selector-pseudo': Color(0xFFB392F0),
    'template-tag': Color(0xFFF97583),
    'addition': Color(0xFF85E89D),
    'deletion': Color(0xFFFDAEB7),
    'emphasis': Color(0xFFE1E4E8),
    'strong': Color(0xFFE1E4E8),
    'code': Color(0xFFE1E4E8),
    'subst': Color(0xFFE1E4E8),
    'operator': Color(0xFFE1E4E8),
    'punctuation': Color(0xFFE1E4E8),
    'char.escape': Color(0xFF9ECBFF),
    'string.special': Color(0xFF9ECBFF),
    'property': Color(0xFF79B8FF),
  };

  static const Color lightFg = Color(0xFF24292E);
  static const Color darkFg = Color(0xFFE1E4E8);
}

const Set<String> _skipLanguages = {'text', 'txt', 'plain', 'log', 'output', ''};

const Set<String> _knownLanguages = {
  'bash', 'c', 'cpp', 'csharp', 'css', 'dart', 'diff', 'dockerfile',
  'go', 'gradle', 'groovy', 'html', 'ini', 'java', 'javascript', 'json',
  'kotlin', 'lua', 'markdown', 'objectivec', 'perl', 'php', 'powershell',
  'python', 'ruby', 'rust', 'scala', 'scss', 'shell', 'sql', 'swift',
  'toml', 'typescript', 'xml', 'yaml',
};

const Map<String, String> _languageAliases = {
  'js': 'javascript',
  'ts': 'typescript',
  'py': 'python',
  'rb': 'ruby',
  'sh': 'bash',
  'shell': 'bash',
  'zsh': 'bash',
  'golang': 'go',
  'yml': 'yaml',
  'tsx': 'typescript',
  'jsx': 'javascript',
  'mjs': 'javascript',
  'cjs': 'javascript',
  'rs': 'rust',
  'docker': 'dockerfile',
  'objective-c': 'objectivec',
  'md': 'markdown',
  'c++': 'cpp',
  'cs': 'csharp',
  'kt': 'kotlin',
  'ps1': 'powershell',
  'powershell': 'powershell',
};

const int _maxSyncHighlightChars = 24000;
const int _maxSyncHighlightLines = 1200;
const int _maxSyncHighlightLineLength = 2000;
const int _maxSyncNestingDepth = 128;
const int _maxConsecutiveDelimRun = 64;
const int _maxPerLineDelims = 160;
const int _cacheLimit = 64;
const int _cacheCharBudget = 512000;
const int _maxLcsMatrixCells = 120000;

/// Single-pass O(N) guard rejecting oversized buffers, minified ultra-long lines,
/// and pathological bracket/quote/escape runs before invoking `highlight.parse`.
bool _isSafeToHighlight(String code) {
  if (code.length > _maxSyncHighlightChars) return false;
  var lines = 1;
  var lineLen = 0;
  var lineDelims = 0;
  var nestingDepth = 0;
  var consecutiveDelims = 0;

  for (var i = 0; i < code.length; i++) {
    final cu = code.codeUnitAt(i);
    if (cu == 0x0A /* \n */) {
      lines++;
      if (lines > _maxSyncHighlightLines) return false;
      lineLen = 0;
      lineDelims = 0;
      consecutiveDelims = 0;
      continue;
    }
    lineLen++;
    if (lineLen > _maxSyncHighlightLineLength) return false;

    final isOpen = cu == 0x28 /* ( */ || cu == 0x5B /* [ */ || cu == 0x7B /* { */;
    final isClose = cu == 0x29 /* ) */ || cu == 0x5D /* ] */ || cu == 0x7D /* } */;
    final isDelimOrQuote = isOpen ||
        isClose ||
        cu == 0x3C /* < */ ||
        cu == 0x3E /* > */ ||
        cu == 0x22 /* " */ ||
        cu == 0x27 /* ' */ ||
        cu == 0x60 /* ` */ ||
        cu == 0x5C /* \ */;

    if (isOpen) {
      nestingDepth++;
      if (nestingDepth > _maxSyncNestingDepth) return false;
    } else if (isClose && nestingDepth > 0) {
      nestingDepth--;
    }

    if (isDelimOrQuote) {
      consecutiveDelims++;
      if (consecutiveDelims > _maxConsecutiveDelimRun) return false;
      lineDelims++;
      if (lineDelims > _maxPerLineDelims) return false;
    } else {
      consecutiveDelims = 0;
    }
  }
  return true;
}

final Map<String, ({List<InlineSpan> spans, int chars})> _cache = {};
int _cacheChars = 0;
final Map<String, ({List<List<InlineSpan>> lines, int chars})> _linesCache = {};
int _linesCacheChars = 0;
final hljs.Highlight _highlighter = hljs.highlight;

String? _normalizeLanguage(String? language) {
  if (language == null) return null;
  final raw = language.trim().toLowerCase();
  if (raw.isEmpty || _skipLanguages.contains(raw)) return null;
  final alias = _languageAliases[raw] ?? raw;
  return _knownLanguages.contains(alias) ? alias : null;
}

/// Infers a syntax highlighting language from a file path extension.
String? languageForFilePath(String? path) {
  if (path == null) return null;
  final p = path.trim().toLowerCase();
  final lastSlash = math.max(p.lastIndexOf('/'), p.lastIndexOf('\\'));
  final base = lastSlash >= 0 ? p.substring(lastSlash + 1) : p;
  if (base == 'dockerfile') return 'dockerfile';
  if (!base.contains('.')) return null;
  final ext = base.substring(base.lastIndexOf('.') + 1);
  if (ext.isEmpty || ext == 'md' || ext == 'markdown') return null;
  const byExt = {
    'dart': 'dart',
    'ts': 'typescript',
    'tsx': 'typescript',
    'js': 'javascript',
    'jsx': 'javascript',
    'mjs': 'javascript',
    'cjs': 'javascript',
    'py': 'python',
    'rb': 'ruby',
    'rs': 'rust',
    'go': 'go',
    'java': 'java',
    'kt': 'kotlin',
    'kts': 'kotlin',
    'c': 'c',
    'h': 'c',
    'cpp': 'cpp',
    'cc': 'cpp',
    'hpp': 'cpp',
    'c++': 'cpp',
    'cs': 'csharp',
    'swift': 'swift',
    'm': 'objectivec',
    'mm': 'objectivec',
    'php': 'php',
    'sql': 'sql',
    'sh': 'bash',
    'bash': 'bash',
    'zsh': 'bash',
    'json': 'json',
    'yml': 'yaml',
    'yaml': 'yaml',
    'toml': 'toml',
    'ini': 'ini',
    'cfg': 'ini',
    'css': 'css',
    'scss': 'scss',
    'html': 'html',
    'xml': 'xml',
    'gradle': 'gradle',
    'groovy': 'groovy',
    'lua': 'lua',
    'pl': 'perl',
    'ps1': 'powershell',
    'diff': 'diff',
    'patch': 'diff',
    'dockerfile': 'dockerfile',
  };
  final lang = byExt[ext];
  return (lang != null && _knownLanguages.contains(lang)) ? lang : null;
}

Color _colorOf(String? className, Map<String, Color> theme, Color fg) {
  if (className == null) return fg;
  for (final part in className.split(' ')) {
    final c = theme[part];
    if (c != null) return c;
    for (final sub in part.split('.')) {
      final c2 = theme[sub];
      if (c2 != null) return c2;
    }
  }
  return fg;
}

List<InlineSpan> _spansOf(
  List<hljs.Node>? nodes,
  Map<String, Color> theme,
  Color fg, {
  String? inheritedClass,
}) {
  if (nodes == null) return const [];
  return [
    for (final node in nodes)
      if (node.value != null)
        TextSpan(
          text: node.value,
          style: TextStyle(color: _colorOf(node.className ?? inheritedClass, theme, fg)),
        )
      else
        ..._spansOf(node.children, theme, fg, inheritedClass: node.className ?? inheritedClass),
  ];
}

/// Tokenizes [code] into syntax-colored [InlineSpan]s, with O(N) safety
/// caps (24k chars, bounded line length, nesting/delimiter limits) and a
/// 64-entry LRU cache. Returns `null` to fall back to plain text.
List<InlineSpan>? highlightCode(
  String code,
  String? language, {
  required Brightness brightness,
}) {
  if (!_isSafeToHighlight(code)) return null;
  final lang = _normalizeLanguage(language);
  if (lang == null) return null;

  final theme = brightness == Brightness.dark ? AppCodeTheme.dark : AppCodeTheme.light;
  final fg = brightness == Brightness.dark ? AppCodeTheme.darkFg : AppCodeTheme.lightFg;
  final key = '$brightness|$lang|${code.length}|$code';
  final cached = _cache[key];
  if (cached != null) {
    _cache.remove(key);
    _cache[key] = cached;
    return cached.spans;
  }

  final hljs.Result parsed;
  try {
    parsed = _highlighter.parse(code, language: lang);
  } catch (_) {
    return null;
  }
  final spans = _spansOf(parsed.nodes, theme, fg);
  final entryChars = code.length;
  while (_cache.isNotEmpty && (_cache.length >= _cacheLimit || _cacheChars + entryChars > _cacheCharBudget)) {
    final removed = _cache.remove(_cache.keys.first);
    if (removed != null) _cacheChars -= removed.chars;
  }
  _cache[key] = (spans: spans, chars: entryChars);
  _cacheChars += entryChars;
  return spans;
}

/// Tokenizes [code] once as a whole document, then splits into per-line span
/// lists so multi-line strings and block comments retain accurate coloring.
List<List<InlineSpan>>? highlightCodeLines(
  String code,
  String? language, {
  required Brightness brightness,
}) {
  if (!_isSafeToHighlight(code)) return null;
  final lang = _normalizeLanguage(language);
  if (lang == null) return null;

  final normalized = code.contains('\r') ? code.replaceAll('\r\n', '\n').replaceAll('\r', '\n') : code;
  final theme = brightness == Brightness.dark ? AppCodeTheme.dark : AppCodeTheme.light;
  final fg = brightness == Brightness.dark ? AppCodeTheme.darkFg : AppCodeTheme.lightFg;
  final key = '$brightness|$lang|${normalized.length}|$normalized';
  final cached = _linesCache[key];
  if (cached != null) {
    _linesCache.remove(key);
    _linesCache[key] = cached;
    return cached.lines;
  }

  final hljs.Result parsed;
  try {
    parsed = _highlighter.parse(normalized, language: lang);
  } catch (_) {
    return null;
  }

  final lines = <List<InlineSpan>>[<InlineSpan>[]];
  void emit(String text, Color color) {
    var rest = text;
    while (true) {
      final nl = rest.indexOf('\n');
      if (nl < 0) {
        if (rest.isNotEmpty) {
          lines.last.add(TextSpan(text: rest, style: TextStyle(color: color)));
        }
        return;
      }
      if (nl > 0) {
        lines.last.add(TextSpan(text: rest.substring(0, nl), style: TextStyle(color: color)));
      }
      lines.add(<InlineSpan>[]);
      rest = rest.substring(nl + 1);
    }
  }

  void walk(List<hljs.Node>? nodes, String? inheritedClass) {
    if (nodes == null) return;
    for (final node in nodes) {
      if (node.value != null) {
        emit(node.value!, _colorOf(node.className ?? inheritedClass, theme, fg));
      } else {
        walk(node.children, node.className ?? inheritedClass);
      }
    }
  }

  walk(parsed.nodes, null);
  final entryChars = normalized.length;
  while (_linesCache.isNotEmpty &&
      (_linesCache.length >= _cacheLimit || _linesCacheChars + entryChars > _cacheCharBudget)) {
    final removed = _linesCache.remove(_linesCache.keys.first);
    if (removed != null) _linesCacheChars -= removed.chars;
  }
  _linesCache[key] = (lines: lines, chars: entryChars);
  _linesCacheChars += entryChars;
  return lines;
}

enum DiffLineKind { add, del, context, hunk }

@immutable
class DiffLineView {
  const DiffLineView(this.kind, this.text, this.spans);

  final DiffLineKind kind;
  final String text;
  final List<InlineSpan>? spans;
}

@immutable
class UnifiedDiffResult {
  const UnifiedDiffResult({
    required this.lines,
    required this.additions,
    required this.deletions,
  });

  final List<String> lines;
  final int additions;
  final int deletions;
}

List<String> _splitLines(String? text) {
  if (text == null || text.isEmpty) return const [];
  return text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
}

/// Computes unified diff lines (`+`, `-`, ` `) from [oldText] and [newText].
/// Uses exact LCS when `oldLines * newLines <= _maxLcsMatrixCells`, and falls
/// back to a bounded prefix/suffix diff for huge files so UI frames never jank.
UnifiedDiffResult computeUnifiedDiff(String? oldText, String newText) {
  final oldLines = _splitLines(oldText);
  final newLines = _splitLines(newText);

  if (oldLines.isEmpty) {
    return UnifiedDiffResult(
      lines: [for (final l in newLines) '+$l'],
      additions: newLines.length,
      deletions: 0,
    );
  }
  if (newLines.isEmpty) {
    return UnifiedDiffResult(
      lines: [for (final l in oldLines) '-$l'],
      additions: 0,
      deletions: oldLines.length,
    );
  }

  // Trim identical prefix & suffix first so edits in large files stay tiny for LCS
  var prefix = 0;
  final minLen = math.min(oldLines.length, newLines.length);
  while (prefix < minLen && oldLines[prefix] == newLines[prefix]) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < (minLen - prefix) &&
      oldLines[oldLines.length - 1 - suffix] == newLines[newLines.length - 1 - suffix]) {
    suffix++;
  }

  final midOld = oldLines.sublist(prefix, oldLines.length - suffix);
  final midNew = newLines.sublist(prefix, newLines.length - suffix);

  if (midOld.isEmpty && midNew.isEmpty) {
    return const UnifiedDiffResult(lines: [], additions: 0, deletions: 0);
  }

  final out = <String>[];
  var additions = 0;
  var deletions = 0;

  // Include up to 2 context lines around edits
  final ctxBeforeStart = math.max(0, prefix - 2);
  if (prefix > 0 && ctxBeforeStart > 0) {
    out.add('@@ -${ctxBeforeStart + 1} +${ctxBeforeStart + 1} @@');
  }
  for (var i = ctxBeforeStart; i < prefix; i++) {
    out.add(' ${oldLines[i]}');
  }

  if (midOld.length * midNew.length <= _maxLcsMatrixCells) {
    final m = midOld.length;
    final n = midNew.length;
    final dp = List<List<int>>.generate(m + 1, (_) => List<int>.filled(n + 1, 0));
    for (var i = m - 1; i >= 0; i--) {
      for (var j = n - 1; j >= 0; j--) {
        if (midOld[i] == midNew[j]) {
          dp[i][j] = dp[i + 1][j + 1] + 1;
        } else {
          dp[i][j] = math.max(dp[i + 1][j], dp[i][j + 1]);
        }
      }
    }
    var i = 0;
    var j = 0;
    while (i < m && j < n) {
      if (midOld[i] == midNew[j]) {
        out.add(' ${midOld[i]}');
        i++;
        j++;
      } else if (dp[i + 1][j] >= dp[i][j + 1]) {
        out.add('-${midOld[i]}');
        deletions++;
        i++;
      } else {
        out.add('+${midNew[j]}');
        additions++;
        j++;
      }
    }
    while (i < m) {
      out.add('-${midOld[i]}');
      deletions++;
      i++;
    }
    while (j < n) {
      out.add('+${midNew[j]}');
      additions++;
      j++;
    }
  } else {
    for (final l in midOld) {
      out.add('-$l');
      deletions++;
    }
    for (final l in midNew) {
      out.add('+$l');
      additions++;
    }
  }

  final ctxAfterCount = math.min(2, suffix);
  for (var k = 0; k < ctxAfterCount; k++) {
    out.add(' ${oldLines[oldLines.length - suffix + k]}');
  }

  return UnifiedDiffResult(lines: out, additions: additions, deletions: deletions);
}

/// Syntax-highlights unified diff lines, stripping `+/-`/` ` markers so diff
/// styling is conveyed via row tint and a crisp left accent bar.
List<DiffLineView> highlightDiffLines(
  List<String> lines,
  String? language, {
  required Brightness brightness,
}) {
  final codeLines = <String>[];
  final kinds = <DiffLineKind>[];
  String stripCr(String raw) => raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;

  for (final raw in lines) {
    final line = stripCr(raw);
    if (line.startsWith('@@')) {
      kinds.add(DiffLineKind.hunk);
      codeLines.add('');
    } else if (line.startsWith('+')) {
      kinds.add(DiffLineKind.add);
      codeLines.add(line.substring(1));
    } else if (line.startsWith('-')) {
      kinds.add(DiffLineKind.del);
      codeLines.add(line.substring(1));
    } else {
      kinds.add(DiffLineKind.context);
      codeLines.add(line.startsWith(' ') ? line.substring(1) : line);
    }
  }

  final spans = highlightCodeLines(codeLines.join('\n'), language, brightness: brightness);
  return [
    for (var i = 0; i < lines.length; i++)
      DiffLineView(
        kinds[i],
        kinds[i] == DiffLineKind.hunk ? stripCr(lines[i]) : codeLines[i],
        (spans == null || i >= spans.length) ? null : spans[i],
      ),
  ];
}

void debugClearHighlightCache() {
  _cache.clear();
  _cacheChars = 0;
  _linesCache.clear();
  _linesCacheChars = 0;
}
