import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';

final RegExp _localLinkRe = RegExp(r'\[([^\[\]\n]+)\]\(([A-Za-z]:[\\/][^)\n]*|/[^\s)][^)\n]*)\)');
final RegExp _fenceOpenRe = RegExp(r'^[ \t]*(`{3,}|~{3,})(.*)$');
final RegExp _fenceCloseRe = RegExp(r'^[ \t]*(`{3,}|~{3,})[ \t]*$');
final RegExp _localPathCheck = RegExp(r'^[A-Za-z]:[\\/]');
final RegExp _controlCharsRe = RegExp(r'[\x00-\x1F\x7F]');

String _sanitizeSnackBarPreview(String raw) {
  final clean = raw.replaceAll(_controlCharsRe, ' ').trim();
  if (clean.length <= 160) return clean;
  return '${clean.substring(0, 159)}…';
}

String _safeEncodeFull(String raw) {
  try {
    return Uri.encodeFull(raw);
  } catch (_) {
    return raw;
  }
}

String _encodeInlineSegment(String line) {
  if (!line.contains('](')) return line;
  if (!line.contains('`')) {
    return line.replaceAllMapped(_localLinkRe, (m) => '[${m.group(1)!}](${_safeEncodeFull(m.group(2)!)})');
  }
  final buf = StringBuffer();
  var i = 0;
  var plainStart = 0;
  var backtickScans = 0;

  void flushPlain(int end) {
    if (end <= plainStart) return;
    final segment = line.substring(plainStart, end);
    buf.write(
      segment.replaceAllMapped(_localLinkRe, (m) => '[${m.group(1)!}](${_safeEncodeFull(m.group(2)!)})'),
    );
  }

  while (i < line.length) {
    if (line.codeUnitAt(i) == 0x60 /* ` */) {
      backtickScans++;
      if (backtickScans > 256) {
        // Bound worst-case backtick scan on adversarial lines to O(N).
        flushPlain(line.length);
        return buf.toString();
      }
      var tickEnd = i;
      while (tickEnd < line.length && line.codeUnitAt(tickEnd) == 0x60) {
        tickEnd++;
      }
      final tickLen = tickEnd - i;
      final delimiter = '`' * tickLen;
      var searchFrom = tickEnd;
      var closeIdx = -1;
      while (searchFrom < line.length) {
        final candidate = line.indexOf(delimiter, searchFrom);
        if (candidate == -1) break;
        final beforeIsTick = candidate > 0 && line.codeUnitAt(candidate - 1) == 0x60;
        final afterIdx = candidate + tickLen;
        final afterIsTick = afterIdx < line.length && line.codeUnitAt(afterIdx) == 0x60;
        if (!beforeIsTick && !afterIsTick) {
          closeIdx = candidate;
          break;
        }
        searchFrom = candidate + 1;
      }
      if (closeIdx != -1) {
        flushPlain(i);
        buf.write(line.substring(i, closeIdx + tickLen));
        i = closeIdx + tickLen;
        plainStart = i;
        continue;
      }
      i = tickEnd;
      continue;
    }
    i++;
  }
  flushPlain(line.length);
  return buf.toString();
}

/// Encodes spaces/special characters inside local file-path Markdown links
/// while skipping fenced code blocks (```, ````, ~~~, indented) and inline
/// code spans. Safe against malformed UTF-16 surrogates.
String encodeMarkdownLocalLinks(String data) {
  if (!data.contains('](')) return data;
  final lines = data.split('\n');
  final out = <String>[];
  String? openChar;
  int openLen = 0;

  for (final rawLine in lines) {
    final trimmedCr = rawLine.endsWith('\r') ? rawLine.substring(0, rawLine.length - 1) : rawLine;
    final hadCr = rawLine.endsWith('\r');

    if (openChar == null) {
      final m = _fenceOpenRe.firstMatch(trimmedCr);
      if (m != null) {
        final fence = m.group(1)!;
        final rest = m.group(2)!;
        final ch = fence[0];
        // CommonMark: backtick fence info strings cannot contain backticks.
        if (ch == '~' || !rest.contains('`')) {
          openChar = ch;
          openLen = fence.length;
          out.add(rawLine);
          continue;
        }
      }
      final encoded = _encodeInlineSegment(trimmedCr);
      out.add(hadCr ? '$encoded\r' : encoded);
    } else {
      final closeMatch = _fenceCloseRe.firstMatch(trimmedCr);
      if (closeMatch != null) {
        final fence = closeMatch.group(1)!;
        if (fence[0] == openChar && fence.length >= openLen) {
          openChar = null;
          openLen = 0;
        }
      }
      out.add(rawLine);
    }
  }
  return out.join('\n');
}

/// Rich Markdown renderer for assistant replies with:
/// - Syntax-highlighted fenced code blocks (skipped while streaming to keep frames smooth)
/// - Language label + one-tap raw code copy button
/// - Horizontally scrollable wide tables
/// - Local workspace file path link styling (distinct from copyable web URLs)
class KiteonMarkdownView extends StatelessWidget {
  const KiteonMarkdownView({
    super.key,
    required this.data,
    required this.strings,
    this.streaming = false,
    this.codeHighlightEnabled = true,
  });

  final String data;
  final KiteonStrings strings;
  final bool streaming;
  final bool codeHighlightEnabled;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final brightness = Theme.of(context).brightness;
    final base = MarkdownStyleSheet.fromTheme(Theme.of(context));
    final styleSheet = _buildStyleSheet(c, base);
    final highlightOn = codeHighlightEnabled && !streaming;

    final trimmedRight = data.trimRight();
    final endsWithFence = trimmedRight.endsWith('```') || trimmedRight.endsWith('~~~');
    final displayData = streaming ? (endsWithFence ? '$data\n▍' : '$data ▍') : data;

    return MarkdownBody(
      data: encodeMarkdownLocalLinks(displayData),
      selectable: !streaming,
      builders: {
        'pre': _CodeBlockBuilder(
          brightness: brightness,
          enabled: highlightOn,
          streaming: streaming,
          baseStyle: styleSheet.code ?? TextStyle(fontFamily: 'monospace', fontSize: AppType.uiCaption, color: c.foreground),
          strings: strings,
        ),
      },
      onTapLink: (text, href, title) {
        if (href == null || href.isEmpty) return;
        String decoded;
        try {
          decoded = Uri.decodeFull(href);
        } catch (_) {
          decoded = href;
        }
        final preview = _sanitizeSnackBarPreview(decoded);
        if (_localPathCheck.hasMatch(decoded) || decoded.startsWith('/')) {
          HapticFeedback.selectionClick().catchError((Object _) {});
          Clipboard.setData(ClipboardData(text: decoded)).catchError((Object _) {});
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(
              content: Text(strings.pathCopied(preview), maxLines: 2, overflow: TextOverflow.ellipsis),
              duration: const Duration(seconds: 2),
            ),
          );
          return;
        }
        Clipboard.setData(ClipboardData(text: decoded)).catchError((Object _) {});
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(strings.linkCopied(preview), maxLines: 2, overflow: TextOverflow.ellipsis),
            duration: const Duration(seconds: 2),
          ),
        );
      },
      styleSheet: styleSheet,
    );
  }

  MarkdownStyleSheet _buildStyleSheet(AppColors c, MarkdownStyleSheet base) => base.copyWith(
        p: TextStyle(fontSize: AppType.uiBase, color: c.foreground, height: 1.7, letterSpacing: 0.15),
        listBullet: TextStyle(fontSize: AppType.uiBase, color: c.foregroundSubtlest, height: 1.7),
        h1: TextStyle(fontSize: AppType.uiXl, fontWeight: FontWeight.w600, color: c.foreground),
        h2: TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w600, color: c.foreground),
        h3: TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600, color: c.foreground),
        h1Padding: const EdgeInsets.fromLTRB(0, 18, 0, 10),
        h2Padding: const EdgeInsets.fromLTRB(0, 16, 0, 8),
        h3Padding: const EdgeInsets.fromLTRB(0, 14, 0, 6),
        blockSpacing: 10,
        blockquote: TextStyle(fontSize: AppType.uiBase, color: c.foregroundSubtle, height: 1.7),
        blockquoteDecoration: BoxDecoration(border: Border(left: BorderSide(color: c.border, width: 2))),
        blockquotePadding: const EdgeInsets.only(left: 12, top: 2, bottom: 2),
        code: TextStyle(
          fontFamily: 'monospace',
          fontSize: AppType.uiCaption,
          color: c.foreground,
          backgroundColor: Colors.transparent,
        ),
        codeblockDecoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(AppRadius.block),
          border: Border.all(color: c.border),
        ),
        codeblockPadding: EdgeInsets.zero,
        tableBorder: TableBorder.all(color: c.border, borderRadius: BorderRadius.circular(AppRadius.sm)),
        tableCellsDecoration: BoxDecoration(color: c.card),
        tableHeadCellsDecoration: const BoxDecoration(),
        tableColumnWidth: const IntrinsicColumnWidth(),
        tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        a: TextStyle(
          fontSize: AppType.uiBase,
          color: c.success,
          decoration: TextDecoration.none,
          fontWeight: FontWeight.w500,
        ),
      );
}

/// Matches [InlineDiffPreview]'s 24-line default fold threshold for consistent
/// mobile reading density on long fenced code blocks.
const int kMaxCollapsedCodeLines = 24;

class _CodeBlockBuilder extends MarkdownElementBuilder {
  _CodeBlockBuilder({
    required this.brightness,
    required this.enabled,
    required this.streaming,
    required this.baseStyle,
    required this.strings,
  });

  final Brightness brightness;
  final bool enabled;
  final bool streaming;
  final TextStyle baseStyle;
  final KiteonStrings strings;
  int _blockIndex = 0;

  String? _extractLanguage(md.Element preElement) {
    final children = preElement.children;
    if (children == null) return null;
    for (final node in children) {
      if (node is md.Element && node.tag == 'code') {
        final clsAttr = node.attributes['class'] ?? '';
        for (final token in clsAttr.split(RegExp(r'\s+'))) {
          if (token.startsWith('language-') && token.length > 'language-'.length) {
            return token.substring('language-'.length).trim();
          }
        }
      }
    }
    return null;
  }

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    var source = element.textContent;
    while (source.endsWith('\n') || source.endsWith('\r')) {
      source = source.substring(0, source.length - 1);
    }
    final language = _extractLanguage(element);
    final idx = _blockIndex++;
    return _CollapsibleCodeBlock(
      key: ValueKey('code_block_$idx'),
      source: source,
      language: language,
      brightness: brightness,
      highlightEnabled: enabled,
      streaming: streaming,
      baseStyle: baseStyle,
      strings: strings,
    );
  }
}

class _CollapsibleCodeBlock extends StatefulWidget {
  const _CollapsibleCodeBlock({
    super.key,
    required this.source,
    required this.language,
    required this.brightness,
    required this.highlightEnabled,
    required this.streaming,
    required this.baseStyle,
    required this.strings,
  });

  final String source;
  final String? language;
  final Brightness brightness;
  final bool highlightEnabled;
  final bool streaming;
  final TextStyle baseStyle;
  final KiteonStrings strings;

  @override
  State<_CollapsibleCodeBlock> createState() => _CollapsibleCodeBlockState();
}

class _CollapsibleCodeBlockState extends State<_CollapsibleCodeBlock> {
  bool _expanded = false;
  late int _totalLines;
  late String _collapsedSlice;

  void _recomputeLineSlices() {
    final lines = widget.source.split('\n');
    _totalLines = lines.length;
    _collapsedSlice = _totalLines > kMaxCollapsedCodeLines
        ? lines.take(kMaxCollapsedCodeLines).join('\n')
        : widget.source;
  }

  @override
  void initState() {
    super.initState();
    _recomputeLineSlices();
  }

  @override
  void didUpdateWidget(covariant _CollapsibleCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _recomputeLineSlices();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final totalLines = _totalLines;
    final collapsible = !widget.streaming && totalLines > kMaxCollapsedCodeLines;
    final showCollapsed = collapsible && !_expanded;
    final displayedSource = showCollapsed ? _collapsedSlice : widget.source;

    final spans = (widget.highlightEnabled && widget.language != null && displayedSource.isNotEmpty)
        ? highlightCode(displayedSource, widget.language!, brightness: widget.brightness)
        : null;

    final langLabel = widget.language?.trim() ?? '';
    final headerText = collapsible
        ? (langLabel.isNotEmpty
            ? '$langLabel · ${widget.strings.codeLineCount(totalLines)}'
            : widget.strings.codeLineCount(totalLines))
        : langLabel;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.border.withValues(alpha: AppAlpha.strong))),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  headerText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontFamily: 'monospace',
                    color: c.foregroundSubtlest,
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('code_block_copy_btn'),
                style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                padding: const EdgeInsets.all(6),
                tooltip: widget.strings.copyCode,
                icon: Icon(Icons.copy_outlined, size: 15, color: c.foregroundSubtle),
                onPressed: () {
                  HapticFeedback.selectionClick().catchError((Object _) {});
                  Clipboard.setData(ClipboardData(text: widget.source)).catchError((Object _) {});
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    SnackBar(content: Text(widget.strings.codeCopied), duration: const Duration(seconds: 2)),
                  );
                },
              ),
            ],
          ),
        ),
        _HorizontalCodeScroll(
          padding: const EdgeInsets.all(12),
          child: spans != null
              ? Text.rich(TextSpan(style: widget.baseStyle, children: spans), softWrap: false)
              : Text(displayedSource, style: widget.baseStyle, softWrap: false),
        ),
        if (collapsible)
          InkWell(
            key: const ValueKey('code_block_toggle_btn'),
            onTap: () => setState(() => _expanded = !_expanded),
            borderRadius: const BorderRadius.only(
              bottomLeft: Radius.circular(AppRadius.block),
              bottomRight: Radius.circular(AppRadius.block),
            ),
            child: Container(
              constraints: const BoxConstraints(minHeight: 36),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: c.border.withValues(alpha: AppAlpha.strong))),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    showCollapsed ? Icons.unfold_more : Icons.unfold_less,
                    size: 15,
                    color: c.brandAccentBright,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      showCollapsed ? widget.strings.showAllCodeLines(totalLines) : widget.strings.collapseCode,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: c.brandAccentBright,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _HorizontalCodeScroll extends StatefulWidget {
  const _HorizontalCodeScroll({required this.padding, required this.child});

  final EdgeInsets padding;
  final Widget child;

  @override
  State<_HorizontalCodeScroll> createState() => _HorizontalCodeScrollState();
}

class _HorizontalCodeScrollState extends State<_HorizontalCodeScroll> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scrollbar(
      controller: _controller,
      child: SingleChildScrollView(
        controller: _controller,
        scrollDirection: Axis.horizontal,
        padding: widget.padding,
        child: widget.child,
      ),
    );
  }
}
