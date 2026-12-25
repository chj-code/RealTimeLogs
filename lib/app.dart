import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/app_identity.dart';
import 'shared/note_actions.dart' show NoteActions;
import 'notes/note_capture.dart';
import 'net_tools/core/net_system.dart' show NetSystem;
import 'home/relay_home_page.dart';
import 'ui/app_toast.dart';
import 'ui/shell_theme.dart';
import 'webview/app_web_view_environment.dart';
import 'webview/web_view_runtime_gate.dart';

class ClampScrollBehavior extends MaterialScrollBehavior {
  const ClampScrollBehavior();

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const ClampingScrollPhysics();

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

class FlutterAppConsoleApp extends StatefulWidget {
  const FlutterAppConsoleApp({
    super.key,
    required this.light,
    required this.accent,
  });

  final bool light;
  final Color accent;

  @override
  State<FlutterAppConsoleApp> createState() => _FlutterAppConsoleAppState();
}

class _FlutterAppConsoleAppState extends State<FlutterAppConsoleApp> {
  static const _windowChannel = MethodChannel('flutter_app_console/window');

  late ThemeMode _mode = widget.light ? ThemeMode.light : ThemeMode.dark;
  late bool _savedLight = widget.light;
  late Color _accent = widget.accent;

  @override
  void initState() {
    super.initState();
    _windowChannel.setMethodCallHandler(_handleWindowCall);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncWindowChrome(_mode == ThemeMode.light);
    });
  }

  @override
  void dispose() {
    _windowChannel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<void> _handleWindowCall(MethodCall call) async {
    if (call.method != 'restoreTextInput') throw MissingPluginException();
    final node = FocusManager.instance.primaryFocus;
    final editor = node?.context?.findAncestorStateOfType<EditableTextState>();
    if (editor == null ||
        editor.widget.focusNode != node ||
        editor.widget.readOnly ||
        ModalRoute.isCurrentOf(editor.context) == false) {
      return;
    }
    editor.requestKeyboard();
  }

  void _setLight(bool light) {
    final next = light ? ThemeMode.light : ThemeMode.dark;
    if (next != _mode) setState(() => _mode = next);
    if (light != _savedLight) {
      _savedLight = light;
      ThemeStore.save(light: light, accent: _accent);
    }
    _syncWindowChrome(light);
  }

  void _setAccent(Color accent) {
    if (accent.toARGB32() == _accent.toARGB32()) return;
    setState(() => _accent = accent);
    ThemeStore.save(light: _savedLight, accent: accent);
  }

  /// 让 macOS 窗口标题栏跟着当前深浅色走。
  void _syncWindowChrome(bool light) {
    _windowChannel
        .invokeMethod<void>('setBrightness', light ? 'light' : 'dark')
        .catchError((_) {});
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: appDisplayName,
      debugShowCheckedModeBanner: false,
      builder: (context, child) => NoteActions(
        capture: captureNote,
        openUrl: NetSystem.openUrl,
        child: AppToast.builder(context, child),
      ),
      theme: ShellTheme.light(_accent),
      darkTheme: ShellTheme.dark(_accent),
      themeMode: _mode,
      themeAnimationDuration: const Duration(milliseconds: 180),
      scrollBehavior: const ClampScrollBehavior(),
      home: WebViewRuntimeGate(
        initialError: AppWebViewEnvironment.initializationError,
        retry: () async {
          await AppWebViewEnvironment.ensureInitialized();
          return AppWebViewEnvironment.initializationError;
        },
        builder: (_) => RelayHomePage(
          light: _mode == ThemeMode.light,
          accent: _accent,
          onThemeChanged: _setLight,
          onAccentChanged: _setAccent,
        ),
      ),
    );
  }
}
