import 'dart:io';

import 'package:flutter/material.dart';

import '../app_support_paths.dart';

/// 记住上次的深浅色。与 macOS 原生标题栏读同一路径。
class ThemeStore {
  static File get file => AppSupportPaths.file('theme');

  static bool loadLight() {
    try {
      return file.readAsStringSync().trim() == 'light';
    } catch (_) {
      return false;
    }
  }

  static void saveLight(bool light) {
    try {
      final target = file;
      target.parent.createSync(recursive: true);
      target.writeAsStringSync(light ? 'light' : 'dark', flush: true);
    } catch (_) {}
  }
}

/// 与分析器网页同一套配色。深色是默认主题。
class ShellTheme {
  static const darkBg = Color(0xFF14161A);
  static const darkPanel = Color(0xFF1C1F24);
  static const darkPanel2 = Color(0xFF262A31);
  static const darkText = Color(0xFFE6E8EB);
  static const darkMuted = Color(0xFF9AA3AF);
  static const darkLine = Color(0xFF30353D);
  static const darkSend = Color(0xFF3566D8);

  static const lightBg = Color(0xFFF5F6F8);
  static const lightPanel = Color(0xFFFFFFFF);
  static const lightPanel2 = Color(0xFFF0F2F5);
  static const lightText = Color(0xFF1F2329);
  static const lightMuted = Color(0xFF6B7380);
  static const lightLine = Color(0xFFE1E4E8);
  static const lightSend = Color(0xFF2F6DF6);

  static const listening = Color(0xFF3DDC97);
  static const paused = Color(0xFFF0A020);

  static ThemeData light() => _build(Brightness.light);
  static ThemeData dark() => _build(Brightness.dark);

  static ThemeData _build(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    final scheme =
        ColorScheme.fromSeed(
          seedColor: dark ? darkSend : lightSend,
          brightness: brightness,
        ).copyWith(
          primary: dark ? darkSend : lightSend,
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
