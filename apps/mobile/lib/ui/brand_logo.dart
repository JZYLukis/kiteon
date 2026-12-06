import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// Maps a model or provider identifier to a monochrome SVG brand logo asset.
/// Returns `null` when no known brand matches so callers can show a neutral
/// alignment dot or omit the icon gracefully.
///
/// `zcode` and `opencode` are multi-provider hosts rather than model brands, so
/// they only resolve to their own mark when no concrete model brand is present
/// in the hint ("Kimi Coding (ZCode)" resolves to Kimi and "opencode/claude…"
/// to Claude, never to the host mark).
String? brandLogoAsset(String modelOrEngineId) {
  final id = modelOrEngineId.toLowerCase();
  if (id.contains('glm') ||
      id.contains('zhipu') ||
      id.contains('chatglm') ||
      id.contains('codegeex') ||
      id.contains('charglm') ||
      id.contains('emohaa')) {
    return 'assets/brand_logos/zhipu.svg';
  }
  if (id.contains('claude')) return 'assets/brand_logos/claude.svg';
  if (id.contains('anthropic')) return 'assets/brand_logos/anthropic.svg';
  if (id.contains('gemini') || id == 'agy' || id.contains('antigravity')) {
    return 'assets/brand_logos/googlegemini.svg';
  }
  if (id.contains('deepseek')) return 'assets/brand_logos/deepseek.svg';
  if (id.contains('mimo') || id.contains('xiaomi')) {
    return 'assets/brand_logos/xiaomi.svg';
  }
  if (id.contains('minimax')) return 'assets/brand_logos/minimax.svg';
  if (id.contains('grok') || id.contains('x-ai')) {
    return 'assets/brand_logos/x.svg';
  }
  if (id.contains('nemotron') || id.contains('nvidia')) {
    return 'assets/brand_logos/nvidia.svg';
  }
  if (id.contains('kimi') ||
      id.contains('moonshot') ||
      RegExp(r'(^|[^a-z0-9])k[1-4]($|[^a-z0-9])').hasMatch(id)) {
    return 'assets/brand_logos/kimi.svg';
  }
  if (id.contains('qwen') || id.contains('qwq')) {
    return 'assets/brand_logos/qwen.svg';
  }
  if (id.contains('openai') ||
      id.contains('gpt') ||
      id.contains('codex') ||
      RegExp(r'(^|[^a-z0-9])o[134]($|[^a-z0-9])').hasMatch(id)) {
    return 'assets/brand_logos/openai.svg';
  }
  if (id.contains('mistral') ||
      id.contains('ministral') ||
      id.contains('codestral') ||
      id.contains('magistral') ||
      id.contains('devstral')) {
    return 'assets/brand_logos/mistralai.svg';
  }
  if (id.contains('llama')) return 'assets/brand_logos/meta.svg';
  if (id.contains('opencode')) return 'assets/brand_logos/opencode.svg';
  if (id.contains('zcode')) return 'assets/brand_logos/zhipu.svg';
  return null;
}

const Map<String, Color> _brandColors = {
  'assets/brand_logos/claude.svg': Color(0xFFD97757),
  'assets/brand_logos/anthropic.svg': Color(0xFFD97757),
  'assets/brand_logos/deepseek.svg': Color(0xFF4D6BFE),
  'assets/brand_logos/qwen.svg': Color(0xFF615CED),
  'assets/brand_logos/mistralai.svg': Color(0xFFFF7000),
  'assets/brand_logos/googlegemini.svg': Color(0xFF8E75B2),
  'assets/brand_logos/meta.svg': Color(0xFF0467DF),
  'assets/brand_logos/xiaomi.svg': Color(0xFFFF6900),
  'assets/brand_logos/minimax.svg': Color(0xFFE73562),
  'assets/brand_logos/nvidia.svg': Color(0xFF76B900),
  'assets/brand_logos/kimi.svg': Color(0xFF000000),
  'assets/brand_logos/x.svg': Color(0xFF000000),
};

/// Resolves an adaptive brand tint: preserves original brand hue in light mode,
/// lifts lightness to `0.72` in dark mode for readable contrast, and returns
/// `null` for near-black monochrome marks in dark mode so callers fall back to
/// the active foreground color.
Color? resolveBrandColor(String asset, Brightness brightness) {
  final brand = _brandColors[asset];
  if (brand == null) return null;
  if (brightness == Brightness.light) return brand;
  final hsl = HSLColor.fromColor(brand);
  if (hsl.lightness < 0.12) return null;
  if (hsl.lightness < 0.72) {
    return hsl.withLightness(0.72).toColor();
  }
  return brand;
}

/// Renders a monochrome SVG model/brand mark tinted adaptively for light/dark themes.
class BrandLogo extends StatelessWidget {
  const BrandLogo({
    super.key,
    required this.asset,
    this.size = 16,
    this.color,
  });

  final String asset;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return SvgPicture.asset(
      asset,
      width: size,
      height: size,
      colorFilter: ColorFilter.mode(
        color ??
            resolveBrandColor(asset, Theme.of(context).brightness) ??
            Theme.of(context).colorScheme.onSurface,
        BlendMode.srcIn,
      ),
    );
  }
}
