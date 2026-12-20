import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/ui_prefs.dart';
import 'wide_layout_widgets.dart';

final RegExp _localLinkRe = RegExp(r'\[([^\[\]\n]+)\]\(([A-Za-z]:[\\/][^)\n]*|/[^\s)][^)\n]*)\)');
final RegExp _fenceOpenRe = RegExp(r'^[ \t]*(`{3,}|~{3,})(.*)$');
final RegExp _fenceCloseRe = RegExp(r'^[ \t]*(`{3,}|~{3,})[ \t]*$');
final RegExp _localPathCheck = RegExp(r'^[A-Za-z]:[\\/]');
final RegExp _workItemLinkRe = RegExp(r'^item:([1-9]\d{0,9})$');
final RegExp _controlCharsRe = RegExp(r'[\x00-\x1F\x7F]');
final RegExp _safeAssetPathRe = RegExp(r'^assets/[A-Za-z0-9_./-]+$');

const int _kMaxMarkdownChars = 80000;
const int _kMaxConsecutiveMarkdownDelims = 128;
const int _kMaxParagraphBrackets = 512;
const int _kMaxParagraphEmphasis = 1000;
const int _kMaxParagraphAngles = 512;
const int _kMaxDecodedDataImageBytes = 512 * 1024;
const int _kMaxDataImageUriChars = 720 * 1024;
const Set<String> _kSafeDataImageMimes = {
  'image/png',
  'image/jpeg',
  'image/jpg',
  'image/webp',
  'image/gif',
};

String _sanitizeDisplayText(String raw, {int maxLen = 160}) {
  final clean = raw.replaceAll(_controlCharsRe, ' ').trim();
  if (clean.length <= maxLen) return clean;
  return '${clean.substring(0, maxLen - 1)}…';
}

String _sanitizeSnackBarPreview(String raw) => _sanitizeDisplayText(raw, maxLen: 160);

/// Single-pass O(N) guard against pathological Markdown inputs (e.g., thousands
/// of unmatched `[` / `*` / `_` / `<` delimiters in one paragraph) that trigger
/// quadratic parsing in `package:markdown`.
bool _isPathologicalMarkdown(String text) {
  if (text.length > _kMaxMarkdownChars) return true;
  var prevCu = -1;
  var consecutiveSame = 0;
  var paragraphBrackets = 0;
  var paragraphEmphasis = 0;
  var paragraphAngles = 0;
  var lineHasNonSpace = false;

  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (cu == 0x0A /* \n */) {
      if (!lineHasNonSpace) {
        paragraphBrackets = 0;
        paragraphEmphasis = 0;
        paragraphAngles = 0;
      }
      lineHasNonSpace = false;
      prevCu = -1;
      consecutiveSame = 0;
      continue;
    }
    if (cu != 0x20 && cu != 0x09 && cu != 0x0D) {
      lineHasNonSpace = true;
    }

    final isTrackedDelim = cu == 0x5B /* [ */ ||
        cu == 0x5D /* ] */ ||
        cu == 0x2A /* * */ ||
        cu == 0x5F /* _ */ ||
        cu == 0x3C /* < */ ||
        cu == 0x3E /* > */ ||
        cu == 0x7E /* ~ */ ||
        cu == 0x60 /* ` */ ||
        cu == 0x21 /* ! */;

    if (isTrackedDelim) {
      consecutiveSame = (cu == prevCu) ? consecutiveSame + 1 : 1;
      prevCu = cu;
      if (consecutiveSame > _kMaxConsecutiveMarkdownDelims) return true;
    } else {
      prevCu = -1;
      consecutiveSame = 0;
    }

    if (cu == 0x5B /* [ */) {
      paragraphBrackets++;
      if (paragraphBrackets > _kMaxParagraphBrackets) return true;
    } else if (cu == 0x2A /* * */ || cu == 0x5F /* _ */ || cu == 0x7E /* ~ */) {
      paragraphEmphasis++;
      if (paragraphEmphasis > _kMaxParagraphEmphasis) return true;
    } else if (cu == 0x3C /* < */) {
      paragraphAngles++;
      if (paragraphAngles > _kMaxParagraphAngles) return true;
    }
  }
  return false;
}

String? _safeBundledAssetPath(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'resource' && scheme.isNotEmpty) return null;
  if (uri.hasAuthority || uri.hasQuery || uri.hasFragment) return null;
  var path = uri.path;
  if (scheme == 'resource' && path.startsWith('/')) {
    path = path.substring(1);
  }
  if (!path.startsWith('assets/')) return null;
  if (path.contains('..') || path.contains('\\') || path.contains('//')) {
    return null;
  }
  if (!_safeAssetPathRe.hasMatch(path)) return null;
  return path;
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

final RegExp _refLinkDefRe = RegExp(r'^\s{0,3}\[[^\]\n]+\]:', multiLine: true);
final RegExp _unsafeBlockSplitLineRe =
    RegExp(r'^(?: {0,3}(?:[-*+]|\d+[.)])\s| {0,3}>| {4}|\t|\|| {0,3}(?:=+|-+)\s*$)');

/// Splits long Markdown text into immutable completed prefix blocks and a
/// trailing active block, strictly outside open fenced code blocks and unsafe
/// multi-line constructs (lists, blockquotes, tables, indented blocks).
@visibleForTesting
({List<String> completed, String trailing}) splitCompletedMarkdownBlocks(
  String data, {
  int minChunkChars = 480,
  int maxCompletedChunks = 24,
}) {
  if (data.length < minChunkChars || _refLinkDefRe.hasMatch(data)) {
    return (completed: const <String>[], trailing: data);
  }
  final completed = <String>[];
  var chunkStart = 0;
  String? openChar;
  var openLen = 0;
  String? prevNonBlank;
  var pos = 0;

  while (pos < data.length && completed.length < maxCompletedChunks) {
    final nl = data.indexOf('\n', pos);
    final lineEnd = nl >= 0 ? nl : data.length;
    final rawLine = data.substring(pos, lineEnd);
    final trimmedCr =
        rawLine.endsWith('\r') ? rawLine.substring(0, rawLine.length - 1) : rawLine;

    if (openChar == null) {
      final m = _fenceOpenRe.firstMatch(trimmedCr);
      if (m != null) {
        final fence = m.group(1)!;
        final rest = m.group(2)!;
        final ch = fence[0];
        if (ch == '~' || !rest.contains('`')) {
          openChar = ch;
          openLen = fence.length;
          prevNonBlank = trimmedCr;
          pos = lineEnd + 1;
          continue;
        }
      }
      if (trimmedCr.trim().isEmpty) {
        final nextPos = nl >= 0 ? nl + 1 : data.length;
        if (nextPos < data.length &&
            pos - chunkStart >= minChunkChars &&
            prevNonBlank != null &&
            !_unsafeBlockSplitLineRe.hasMatch(prevNonBlank)) {
          var scan = nextPos;
          String? nextNonBlank;
          while (scan < data.length) {
            final nnl = data.indexOf('\n', scan);
            final nEnd = nnl >= 0 ? nnl : data.length;
            final nLine = data.substring(scan, nEnd);
            final nTrimmedCr = nLine.endsWith('\r')
                ? nLine.substring(0, nLine.length - 1)
                : nLine;
            if (nTrimmedCr.trim().isNotEmpty) {
              nextNonBlank = nTrimmedCr;
              break;
            }
            if (nnl < 0) break;
            scan = nnl + 1;
          }
          if (nextNonBlank != null &&
              !_unsafeBlockSplitLineRe.hasMatch(nextNonBlank)) {
            final slice = data.substring(chunkStart, pos).trimRight();
            if (slice.isNotEmpty) {
              completed.add(slice);
              chunkStart = scan;
              pos = scan;
              prevNonBlank = null;
              continue;
            }
          }
        }
      } else {
        prevNonBlank = trimmedCr;
      }
    } else {
      final closeMatch = _fenceCloseRe.firstMatch(trimmedCr);
      if (closeMatch != null) {
        final fence = closeMatch.group(1)!;
        if (fence[0] == openChar && fence.length >= openLen) {
          openChar = null;
          openLen = 0;
        }
      }
      if (trimmedCr.trim().isNotEmpty) {
        prevNonBlank = trimmedCr;
      }
    }

    if (nl < 0) break;
    pos = nl + 1;
  }

  if (completed.isEmpty) {
    return (completed: const <String>[], trailing: data);
  }
  return (completed: completed, trailing: data.substring(chunkStart));
}

/// Rich Markdown renderer for assistant replies with:
/// - Syntax-highlighted fenced code blocks (skipped while streaming to keep frames smooth)
/// - Language label + one-tap raw code copy button
/// - Horizontally scrollable wide tables
/// - Local workspace file path link styling (distinct from copyable web URLs)
/// - Streaming block splitting so long streaming responses only re-parse the active tail
class KiteonMarkdownView extends StatefulWidget {
  const KiteonMarkdownView({
    super.key,
    required this.data,
    required this.strings,
    this.streaming = false,
    this.codeHighlightEnabled = true,
    this.autoLoadRemoteImages,
    this.onOpenWorkItem,
  });

  final String data;
  final KiteonStrings strings;
  final bool streaming;
  final bool codeHighlightEnabled;
  final void Function(String itemNumber)? onOpenWorkItem;

  /// Optional explicit override for auto-loading remote HTTPS Markdown images.
  /// When `null`, inherits [UiPrefsController.autoLoadRemoteImages] from
  /// [KiteonUiPrefsScope] (defaulting to `false`). Cleartext `http://`, local
  /// `file://`, and unsafe schemes never auto-load.
  final bool? autoLoadRemoteImages;

  @override
  State<KiteonMarkdownView> createState() => _KiteonMarkdownViewState();
}

class _KiteonMarkdownViewState extends State<KiteonMarkdownView> {
  final Map<String, String> _encodedChunkCache = {};
  String? _cachedFullRaw;
  String? _cachedFullEncoded;

  String _encodeCachedFull(String displayData) {
    if (_cachedFullRaw == displayData && _cachedFullEncoded != null) {
      return _cachedFullEncoded!;
    }
    final encoded = encodeMarkdownLocalLinks(displayData);
    _cachedFullRaw = displayData;
    _cachedFullEncoded = encoded;
    return encoded;
  }

  String _encodeCachedChunk(String chunk) {
    final hit = _encodedChunkCache[chunk];
    if (hit != null) return hit;
    if (_encodedChunkCache.length >= 48) {
      _encodedChunkCache.remove(_encodedChunkCache.keys.first);
    }
    final encoded = encodeMarkdownLocalLinks(chunk);
    _encodedChunkCache[chunk] = encoded;
    return encoded;
  }

  @override
  void didUpdateWidget(covariant KiteonMarkdownView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.streaming && oldWidget.streaming) {
      _encodedChunkCache.clear();
    }
  }

  void _handleLinkTap(BuildContext context, String? href) {
    if (href == null || href.isEmpty) return;
    String decoded;
    try {
      decoded = Uri.decodeFull(href);
    } catch (_) {
      decoded = href;
    }
    final itemMatch = _workItemLinkRe.firstMatch(decoded.trim());
    if (itemMatch != null && widget.onOpenWorkItem != null) {
      HapticFeedback.selectionClick().catchError((Object _) {});
      widget.onOpenWorkItem!(itemMatch.group(1)!);
      return;
    }
    final preview = _sanitizeSnackBarPreview(decoded);
    if (_localPathCheck.hasMatch(decoded) || decoded.startsWith('/')) {
      HapticFeedback.selectionClick().catchError((Object _) {});
      Clipboard.setData(ClipboardData(text: decoded)).catchError((Object _) {});
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(widget.strings.pathCopied(preview), maxLines: 2, overflow: TextOverflow.ellipsis),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }
    Clipboard.setData(ClipboardData(text: decoded)).catchError((Object _) {});
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(widget.strings.linkCopied(preview), maxLines: 2, overflow: TextOverflow.ellipsis),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final brightness = Theme.of(context).brightness;
    final base = MarkdownStyleSheet.fromTheme(Theme.of(context));
    final styleSheet = _buildStyleSheet(c, base);
    final highlightOn = widget.codeHighlightEnabled && !widget.streaming;
    final codeBaseStyle = styleSheet.code ??
        TextStyle(fontFamily: 'monospace', fontSize: AppType.uiCaption, color: c.foreground);

    final trimmedRight = widget.data.trimRight();
    final endsWithFence = trimmedRight.endsWith('```') || trimmedRight.endsWith('~~~');
    final displayData =
        widget.streaming ? (endsWithFence ? '${widget.data}\n▍' : '${widget.data} ▍') : widget.data;

    if (_isPathologicalMarkdown(displayData)) {
      final fallbackStyle = styleSheet.p ??
          TextStyle(fontSize: AppType.uiBase, color: c.foreground, height: 1.7);
      return widget.streaming
          ? Text(displayData, style: fallbackStyle)
          : SelectableText(displayData, style: fallbackStyle);
    }

    if (widget.streaming && widget.data.length >= 600) {
      final split = splitCompletedMarkdownBlocks(widget.data);
      if (split.completed.isNotEmpty) {
        final tailTrimmed = split.trailing.trimRight();
        final tailEndsWithFence =
            tailTrimmed.endsWith('```') || tailTrimmed.endsWith('~~~');
        final tailDisplay = tailEndsWithFence
            ? '${split.trailing}\n▍'
            : '${split.trailing} ▍';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < split.completed.length; i++) ...[
              _CompletedMarkdownBlock(
                key: ValueKey('md_chunk_${i}_${split.completed[i].hashCode}'),
                encodedData: _encodeCachedChunk(split.completed[i]),
                brightness: brightness,
                isZh: widget.strings.isZh,
                highlightEnabled: highlightOn,
                autoLoadRemoteImages: widget.autoLoadRemoteImages,
                codeBaseStyle: codeBaseStyle,
                styleSheet: styleSheet,
                strings: widget.strings,
                imageBuilder: (uri, title, alt) => _buildSafeImage(
                  context,
                  uri: uri,
                  title: title,
                  alt: alt,
                  autoLoadOverride: widget.autoLoadRemoteImages,
                ),
                onTapLink: (_, href, __) => _handleLinkTap(context, href),
              ),
              const SizedBox(height: 10),
            ],
            MarkdownBody(
              key: const ValueKey('md_streaming_tail'),
              data: encodeMarkdownLocalLinks(tailDisplay),
              selectable: false,
              imageBuilder: (uri, title, alt) => _buildSafeImage(
                context,
                uri: uri,
                title: title,
                alt: alt,
                autoLoadOverride: widget.autoLoadRemoteImages,
              ),
              builders: {
                'pre': _CodeBlockBuilder(
                  brightness: brightness,
                  enabled: highlightOn,
                  streaming: widget.streaming,
                  baseStyle: codeBaseStyle,
                  strings: widget.strings,
                ),
              },
              onTapLink: (_, href, __) => _handleLinkTap(context, href),
              styleSheet: styleSheet,
            ),
          ],
        );
      }
    }

    return MarkdownBody(
      data: _encodeCachedFull(displayData),
      selectable: !widget.streaming,
      imageBuilder: (uri, title, alt) => _buildSafeImage(
        context,
        uri: uri,
        title: title,
        alt: alt,
        autoLoadOverride: widget.autoLoadRemoteImages,
      ),
      builders: {
        'pre': _CodeBlockBuilder(
          brightness: brightness,
          enabled: highlightOn,
          streaming: widget.streaming,
          baseStyle: codeBaseStyle,
          strings: widget.strings,
        ),
      },
      onTapLink: (_, href, __) => _handleLinkTap(context, href),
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
          color: widget.onOpenWorkItem != null ? c.brandAccentBright : c.success,
          decoration: TextDecoration.none,
          fontWeight: FontWeight.w500,
        ),
      );

  Widget _buildSafeImage(
    BuildContext context, {
    required Uri uri,
    String? title,
    String? alt,
    required bool? autoLoadOverride,
  }) {
    final scheme = uri.scheme.toLowerCase();

    if (scheme == 'data') {
      final raw = uri.toString();
      if (raw.length <= _kMaxDataImageUriChars) {
        try {
          final uriData = uri.data;
          if (uriData != null &&
              _kSafeDataImageMimes.contains(uriData.mimeType.toLowerCase())) {
            final bytes = uriData.contentAsBytes();
            if (bytes.isNotEmpty && bytes.length <= _kMaxDecodedDataImageBytes) {
              return ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: Image.memory(
                  bytes,
                  fit: BoxFit.contain,
                  errorBuilder: (_, __, ___) => _BlockedMarkdownImageCard(
                    uriText: 'data:${uriData.mimeType}',
                    alt: alt,
                    strings: widget.strings,
                  ),
                ),
              );
            }
          }
        } catch (_) {
          // Malformed data URI falls through to blocked placeholder card.
        }
      }
      return _BlockedMarkdownImageCard(
        uriText: 'data:...',
        alt: alt,
        strings: widget.strings,
      );
    }

    final assetPath = _safeBundledAssetPath(uri);
    if (assetPath != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Image.asset(
          assetPath,
          fit: BoxFit.contain,
          errorBuilder: (_, __, ___) => _BlockedMarkdownImageCard(
            uriText: assetPath,
            alt: alt,
            strings: widget.strings,
          ),
        ),
      );
    }

    if ((scheme == 'http' || scheme == 'https') && uri.host.trim().isNotEmpty) {
      return _RemoteMarkdownImageCard(
        key: ValueKey('remote_md_img_${uri.toString()}'),
        uri: uri,
        alt: alt,
        title: title,
        strings: widget.strings,
        autoLoadOverride: autoLoadOverride,
      );
    }

    return _BlockedMarkdownImageCard(
      uriText: uri.toString(),
      alt: alt,
      strings: widget.strings,
    );
  }
}

class _CompletedMarkdownBlock extends StatefulWidget {
  const _CompletedMarkdownBlock({
    super.key,
    required this.encodedData,
    required this.brightness,
    required this.isZh,
    required this.highlightEnabled,
    required this.autoLoadRemoteImages,
    required this.codeBaseStyle,
    required this.styleSheet,
    required this.strings,
    required this.imageBuilder,
    required this.onTapLink,
  });

  final String encodedData;
  final Brightness brightness;
  final bool isZh;
  final bool highlightEnabled;
  final bool? autoLoadRemoteImages;
  final TextStyle codeBaseStyle;
  final MarkdownStyleSheet styleSheet;
  final KiteonStrings strings;
  final MarkdownImageBuilder imageBuilder;
  final MarkdownTapLinkCallback onTapLink;

  @override
  State<_CompletedMarkdownBlock> createState() => _CompletedMarkdownBlockState();
}

class _CompletedMarkdownBlockState extends State<_CompletedMarkdownBlock> {
  Widget? _cachedBody;

  @override
  void didUpdateWidget(covariant _CompletedMarkdownBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.encodedData != widget.encodedData ||
        oldWidget.brightness != widget.brightness ||
        oldWidget.isZh != widget.isZh ||
        oldWidget.highlightEnabled != widget.highlightEnabled ||
        oldWidget.autoLoadRemoteImages != widget.autoLoadRemoteImages ||
        oldWidget.codeBaseStyle != widget.codeBaseStyle) {
      _cachedBody = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return _cachedBody ??= MarkdownBody(
      data: widget.encodedData,
      selectable: false,
      imageBuilder: widget.imageBuilder,
      builders: {
        'pre': _CodeBlockBuilder(
          brightness: widget.brightness,
          enabled: widget.highlightEnabled,
          streaming: true,
          baseStyle: widget.codeBaseStyle,
          strings: widget.strings,
        ),
      },
      onTapLink: widget.onTapLink,
      styleSheet: widget.styleSheet,
    );
  }
}

class _RemoteMarkdownImageCard extends StatefulWidget {
  const _RemoteMarkdownImageCard({
    super.key,
    required this.uri,
    required this.alt,
    required this.title,
    required this.strings,
    required this.autoLoadOverride,
  });

  final Uri uri;
  final String? alt;
  final String? title;
  final KiteonStrings strings;
  final bool? autoLoadOverride;

  @override
  State<_RemoteMarkdownImageCard> createState() =>
      _RemoteMarkdownImageCardState();
}

class _RemoteMarkdownImageCardState extends State<_RemoteMarkdownImageCard> {
  bool _loaded = false;
  int _retryEpoch = 0;

  void _loadNow() {
    if (!mounted) return;
    setState(() {
      _loaded = true;
      _retryEpoch++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final scheme = widget.uri.scheme.toLowerCase();
    final allowAutoLoad = widget.autoLoadOverride ??
        KiteonUiPrefsScope.maybeOf(context)?.autoLoadRemoteImages ??
        false;
    final effectiveAutoLoad = scheme == 'https' && allowAutoLoad;
    final cleanHost = _sanitizeDisplayText(widget.uri.host, maxLen: 80);
    final hostDisplay = scheme == 'http' ? 'http://$cleanHost' : cleanHost;
    final cleanAlt =
        widget.alt != null ? _sanitizeDisplayText(widget.alt!, maxLen: 80) : '';
    final label =
        cleanAlt.isNotEmpty ? '$cleanAlt ($hostDisplay)' : hostDisplay;

    if (effectiveAutoLoad || _loaded) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Image.network(
          widget.uri.toString(),
          key: ValueKey('remote_md_net_${widget.uri}_$_retryEpoch'),
          fit: BoxFit.contain,
          errorBuilder: (_, __, ___) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Material(
              color: c.surface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                side: BorderSide(color: c.border),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const Key('remote_image_error_card'),
                onTap: _loadNow,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.broken_image_outlined,
                          size: 16, color: c.foregroundSubtle),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          '${widget.strings.remoteImageLoadFailed} · $label',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtle,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          side: BorderSide(color: c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const Key('remote_image_placeholder_card'),
          onTap: _loadNow,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.image_outlined, size: 16, color: c.foregroundSubtle),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      color: c.foregroundSubtle,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  key: const Key('load_external_image_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: _loadNow,
                  child: Text(
                    widget.strings.loadExternalImage,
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
      ),
    );
  }
}

class _BlockedMarkdownImageCard extends StatelessWidget {
  const _BlockedMarkdownImageCard({
    required this.uriText,
    required this.alt,
    required this.strings,
  });

  final String uriText;
  final String? alt;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final cleanAlt = alt != null ? _sanitizeDisplayText(alt!, maxLen: 60) : '';
    final cleanPath = _sanitizeDisplayText(uriText, maxLen: 100);
    final subtitle = cleanAlt.isNotEmpty ? '$cleanAlt · $cleanPath' : cleanPath;

    return Container(
      key: const Key('blocked_image_placeholder_card'),
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: c.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.hide_image_outlined, size: 16, color: c.foregroundSubtlest),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  strings.blockedImageLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontWeight: FontWeight.w600,
                    color: c.foregroundSubtle,
                  ),
                ),
                if (subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontFamily: 'monospace',
                      color: c.foregroundSubtlest,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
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
  final Map<String, int> _seenCounts = {};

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
    final baseKey = 'code_block_${language ?? ''}_${source.hashCode}';
    final occ = _seenCounts[baseKey] ?? 0;
    _seenCounts[baseKey] = occ + 1;
    final keyStr = occ == 0 ? baseKey : '$baseKey#$occ';
    return _CollapsibleCodeBlock(
      key: ValueKey(keyStr),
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
  Brightness? _cachedBrightness;
  List<InlineSpan>? _spans;

  void _recomputeLineSlices() {
    final lines = widget.source.split('\n');
    _totalLines = lines.length;
    _collapsedSlice = _totalLines > kMaxCollapsedCodeLines
        ? lines.take(kMaxCollapsedCodeLines).join('\n')
        : widget.source;
  }

  void _recomputeSpans(Brightness brightness) {
    _cachedBrightness = brightness;
    final collapsible = !widget.streaming && _totalLines > kMaxCollapsedCodeLines;
    final showCollapsed = collapsible && !_expanded;
    final displayedSource = showCollapsed ? _collapsedSlice : widget.source;
    _spans = (widget.highlightEnabled && widget.language != null && displayedSource.isNotEmpty)
        ? highlightCode(displayedSource, widget.language!, brightness: brightness)
        : null;
  }

  @override
  void initState() {
    super.initState();
    _recomputeLineSlices();
    _recomputeSpans(widget.brightness);
  }

  @override
  void didUpdateWidget(covariant _CollapsibleCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sourceChanged = oldWidget.source != widget.source;
    if (sourceChanged) {
      _recomputeLineSlices();
    }
    if (sourceChanged ||
        oldWidget.language != widget.language ||
        oldWidget.highlightEnabled != widget.highlightEnabled ||
        oldWidget.streaming != widget.streaming ||
        oldWidget.brightness != widget.brightness) {
      _recomputeSpans(widget.brightness);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final totalLines = _totalLines;
    final collapsible = !widget.streaming && totalLines > kMaxCollapsedCodeLines;
    final showCollapsed = collapsible && !_expanded;
    final displayedSource = showCollapsed ? _collapsedSlice : widget.source;

    if (_cachedBrightness != widget.brightness) {
      _recomputeSpans(widget.brightness);
    }
    final spans = _spans;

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
        WideHorizontalScrollHint(
          padding: const EdgeInsets.all(12),
          fadeColor: c.surface,
          child: spans != null
              ? Text.rich(TextSpan(style: widget.baseStyle, children: spans), softWrap: false)
              : Text(displayedSource, style: widget.baseStyle, softWrap: false),
        ),
        if (collapsible)
          InkWell(
            key: const ValueKey('code_block_toggle_btn'),
            onTap: () => setState(() {
              _expanded = !_expanded;
              _recomputeSpans(widget.brightness);
            }),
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
