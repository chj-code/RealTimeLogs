import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/app_support_paths.dart';

/// 记住深浅色与主题强调色。与 macOS 原生标题栏读同一路径。
class ThemeStore {
  static File get file => AppSupportPaths.file('theme');

  /// 默认天蓝。
  static const Color defaultAccent = Color(0xFF2F7CF6);

  static const List<Color> presetAccents = [
    Color(0xFF2F7CF6), // 天蓝
    Color(0xFF0EA5E9), // 晴空
    Color(0xFF2563EB), // 靛蓝
    Color(0xFF14B8A6), // 青绿
    Color(0xFF22C55E), // 翠绿
    Color(0xFFF59E0B), // 琥珀
    Color(0xFFEF4444), // 珊瑚
    Color(0xFFEC4899), // 玫红
    Color(0xFF8B5CF6), // 紫罗兰
    Color(0xFF64748B), // 石板
  ];

  static bool loadLight() => load().light;

  static Color loadAccent() => load().accent;

  static ({bool light, Color accent}) load() {
    try {
      final text = file.readAsStringSync().trim();
      if (text == 'light' || text == 'dark') {
        return (light: text == 'light', accent: defaultAccent);
      }
      if (text.isEmpty) {
        return (light: false, accent: defaultAccent);
      }
      final data = jsonDecode(text) as Map;
      return (
        light: data['mode'] != 'dark',
        accent: parseHex(data['accent']?.toString()) ?? defaultAccent,
      );
    } catch (_) {
      return (light: false, accent: defaultAccent);
    }
  }

  static void saveLight(bool light) {
    save(light: light, accent: loadAccent());
  }

  static void saveAccent(Color accent) {
    save(light: loadLight(), accent: accent);
  }

  static void save({required bool light, required Color accent}) {
    try {
      final target = file;
      target.parent.createSync(recursive: true);
      target.writeAsStringSync(
        jsonEncode({
          'mode': light ? 'light' : 'dark',
          'accent': hex(accent),
        }),
        flush: true,
      );
    } catch (_) {}
  }

  static String hex(Color color) {
    final value = color.toARGB32() & 0xFFFFFF;
    return '#${value.toRadixString(16).padLeft(6, '0').toUpperCase()}';
  }

  static Color? parseHex(String? raw) {
    if (raw == null) return null;
    var text = raw.trim();
    if (text.startsWith('#')) text = text.substring(1);
    if (text.length == 3) {
      text = text.split('').map((c) => '$c$c').join();
    }
    if (text.length != 6) return null;
    final value = int.tryParse(text, radix: 16);
    if (value == null) return null;
    return Color(0xFF000000 | value);
  }
}

/// 与日志 / 翻译 / 打包网页同一套天蓝配色；强调色可在设置中更换。
class ShellTheme {
  static const darkBg = Color(0xFF12161D);
  static const darkPanel = Color(0xFF1A2029);
  static const darkPanel2 = Color(0xFF222A35);
  static const darkText = Color(0xFFE6EBF2);
  static const darkMuted = Color(0xFF93A0B2);
  static const darkLine = Color(0xFF2E3744);

  static const lightBg = Color(0xFFF4F7FB);
  static const lightPanel = Color(0xFFFFFFFF);
  static const lightPanel2 = Color(0xFFEEF3F9);
  static const lightText = Color(0xFF1C2430);
  static const lightMuted = Color(0xFF6B7685);
  static const lightLine = Color(0xFFD9E0EA);

  static const listening = Color(0xFF3DDC97);
  static const paused = Color(0xFFD4890A);

  /// 深色模式下把强调色略提亮，保证按钮可读。
  static Color accentForDark(Color accent) {
    final hsl = HSLColor.fromColor(accent);
    return hsl
        .withLightness(hsl.lightness.clamp(0.52, 0.72))
        .withSaturation((hsl.saturation * 0.92).clamp(0.35, 1.0))
        .toColor();
  }

  static ThemeData light([Color accent = ThemeStore.defaultAccent]) =>
      _build(Brightness.light, accent);

  static ThemeData dark([Color accent = ThemeStore.defaultAccent]) =>
      _build(Brightness.dark, accentForDark(accent));

  static ThemeData _build(Brightness brightness, Color accent) {
    final dark = brightness == Brightness.dark;
    final scheme =
        ColorScheme.fromSeed(
          seedColor: accent,
          brightness: brightness,
        ).copyWith(
          primary: accent,
          onPrimary: Colors.white,
          surface: dark ? darkPanel : lightPanel,
          onSurface: dark ? darkText : lightText,
          onSurfaceVariant: dark ? darkMuted : lightMuted,
          surfaceContainerHighest: dark ? darkPanel2 : lightPanel2,
          outline: dark ? darkLine : lightLine,
          outlineVariant: dark ? darkLine : lightLine,
          error: dark ? const Color(0xFFFF6B6F) : const Color(0xFFE5484D),
        );
    final radius = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(10),
    );
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: dark ? darkBg : lightBg,
      dividerColor: scheme.outline,
      cardTheme: CardThemeData(
        color: scheme.surface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: scheme.outline.withValues(alpha: 0.7)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: scheme.outline.withValues(alpha: 0.55)),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: dark ? darkPanel2 : lightText,
        contentTextStyle: TextStyle(color: dark ? darkText : Colors.white),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: dark ? darkBg : lightBg,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 12,
        ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: scheme.outline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: scheme.primary, width: 1.4),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: scheme.error),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: scheme.error, width: 1.4),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size.fromHeight(40),
          shape: radius,
          textStyle: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.fromHeight(40),
          shape: radius,
          textStyle: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}
