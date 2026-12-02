import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FontFeature, lerpDouble;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'relay/relay_server.dart';

void main() {
  runApp(BiQuLogsApp(light: _ThemeStore.loadLight()));
}

/// 记住上次的深浅色。沙盒里这份文件和窗口标题栏读的是同一处。
class _ThemeStore {
  static File get _file {
    final home = Platform.environment['HOME'] ?? '';
    return File('$home/Library/Application Support/biqu_logs/theme');
  }

  static bool loadLight() {
    try {
      return _file.readAsStringSync().trim() == 'light';
    } catch (_) {
      return false;
    }
  }

  static void saveLight(bool light) {
    try {
      final file = _file;
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(light ? 'light' : 'dark', flush: true);
    } catch (_) {}
  }
}

/// 与分析器网页同一套配色。深色是默认主题。
class _ShellTheme {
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

class _ClampScrollBehavior extends MaterialScrollBehavior {
  const _ClampScrollBehavior();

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

class BiQuLogsApp extends StatefulWidget {
  const BiQuLogsApp({super.key, required this.light});

  final bool light;

  @override
  State<BiQuLogsApp> createState() => _BiQuLogsAppState();
}

class _BiQuLogsAppState extends State<BiQuLogsApp> {
  static const _windowChannel = MethodChannel('biqu_logs/window');

  late ThemeMode _mode = widget.light ? ThemeMode.light : ThemeMode.dark;
  late bool _savedLight = widget.light;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncWindowChrome(_mode == ThemeMode.light);
    });
  }

  void _setLight(bool light) {
    final next = light ? ThemeMode.light : ThemeMode.dark;
    if (next != _mode) setState(() => _mode = next);
    if (light != _savedLight) {
      _savedLight = light;
      _ThemeStore.saveLight(light);
    }
    _syncWindowChrome(light);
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
      title: 'BiQu 日志',
      debugShowCheckedModeBanner: false,
      theme: _ShellTheme.light(),
      darkTheme: _ShellTheme.dark(),
      themeMode: _mode,
      themeAnimationDuration: const Duration(milliseconds: 180),
      scrollBehavior: const _ClampScrollBehavior(),
      home: RelayHomePage(
        light: _mode == ThemeMode.light,
        onThemeChanged: _setLight,
      ),
    );
  }
}

class RelayHomePage extends StatefulWidget {
  const RelayHomePage({
    super.key,
    required this.light,
    required this.onThemeChanged,
  });

  final bool light;
  final ValueChanged<bool> onThemeChanged;

  @override
  State<RelayHomePage> createState() => _RelayHomePageState();
}

class _RelayHomePageState extends State<RelayHomePage>
    with SingleTickerProviderStateMixin {
  static const _defaultPort = 8787;
  static const _viewerAsset = 'assets/viewer/index.html';
  static const _railWidth = 68.0;

  /// 展开后的默认宽度。
  static const _panelDefaultWidth = 260.0;

  /// 拖到最窄。再窄时端口和状态就排不开了。
  static const _panelMinWidth = 200.0;

  /// 拖到最宽。再宽只是把说明文字拉稀。
  static const _panelMaxWidth = 350.0;

  /// 右侧日志区至少留这么宽，避免三栏分析器被侧栏吃掉。
  static const _viewerMinWidth = 560.0;

  final _panelWidth = ValueNotifier<double>(_panelDefaultWidth);

  /// 在样式表生效前先铺上背景，避免深色模式下 WebView 先闪一帧白。
  static const _bootBackgroundJs = r'''
(function () {
  var light = false;
  try {
    light = JSON.parse(localStorage.getItem('biqu-log-analyzer-ui-v2') || '{}').theme === 'light';
  } catch (e) {}
  var bg = light ? '#f5f6f8' : '#14161a';
  var scheme = light ? 'light' : 'dark';
  var root = document.documentElement;
  if (!root) return;
  root.dataset.theme = scheme;
  root.style.colorScheme = scheme;
  var style = document.getElementById('boot-bg');
  if (!style) {
    style = document.createElement('style');
    style.id = 'boot-bg';
    root.appendChild(style);
  }
  style.textContent = 'html,body{background:' + bg + '!important}';
})();
''';

  final _portController = TextEditingController(text: '$_defaultPort');
  late final AnimationController _panelCtrl;
  List<String> _lanAddresses = const [];

  /// 第一次开始监听时创建，暂停后保留，已收到的日志不会丢。
  RelayServer? _server;
  StreamSubscription<void>? _serverSub;

  /// 分析器页面当前使用的端口；为空表示还没开始过监听。
  int? _viewerPort;
  InAppWebViewController? _webController;

  /// 内嵌网页是否还能后退。网页进入第二页后，侧栏的返回按钮据此可用。
  bool _canGoBack = false;

  /// 分析器页面当前保留的日志字节数；还没读到时用中转缓存的大小。
  int? _viewerBytes;
  Timer? _uiTimer;
  String? _error;
  bool _panelExpanded = true;
  bool _showExpanded = true;
  int _panelGen = 0;

  /// 分析器页面已经画出内容的端口。未就绪时藏起 WebView，只露出同色底。
  int? _readyPort;

  bool get _listening => _server?.isRunning ?? false;

  /// 成功监听过至少一次（暂停后仍为 true）。
  bool get _started => _server?.lastPort != null;

  Future<void>? _serverReady;

  @override
  void initState() {
    super.initState();
    _panelCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 1,
    );
    _refreshAddresses();
    _serverReady = _ensureServer();
  }

  /// 启动就拉起本机分析器页面，没开始监听也能导入、查看外部日志。
  Future<void> _ensureServer() async {
    final server = RelayServer(
      loadViewer: () => rootBundle.loadString(_viewerAsset),
    );
    _server = server;
    _serverSub = server.changes.listen((_) => _scheduleUi());
    try {
      final port = await server.startViewer();
      if (!mounted) return;
      setState(() => _viewerPort = port);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '分析器页面启动失败：$e');
    }
  }

  @override
  void didUpdateWidget(covariant RelayHomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.light != widget.light) {
      _webController?.setSettings(settings: _webSettings());
    }
  }

  @override
  void dispose() {
    _panelWidth.dispose();
    _panelCtrl.dispose();
    _uiTimer?.cancel();
    _wheelTimer?.cancel();
    _serverSub?.cancel();
    _server?.dispose();
    _portController.dispose();
    super.dispose();
  }

  /// 侧栏不能挤过内容，也不能把右侧日志区压得打不开。
  double _clampPanel(double width, double total) {
    var upper = _panelMaxWidth;
    final room = total - _viewerMinWidth;
    if (room < upper) upper = room;
    if (upper < _panelMinWidth) upper = _panelMinWidth;
    if (width < _panelMinWidth) return _panelMinWidth;
    if (width > upper) return upper;
    return width;
  }

  void _resizePanel(DragUpdateDetails details) {
    final total = MediaQuery.sizeOf(context).width;
    _panelWidth.value = _clampPanel(
      _panelWidth.value + details.delta.dx,
      total,
    );
  }

  void _resetPanelWidth() {
    final total = MediaQuery.sizeOf(context).width;
    _panelWidth.value = _clampPanel(_panelDefaultWidth, total);
  }

  void _togglePanel() {
    final next = !_panelExpanded;
    final gen = ++_panelGen;
    setState(() {
      _panelExpanded = next;
      if (next) _showExpanded = true;
    });
    final anim = next ? _panelCtrl.forward() : _panelCtrl.reverse();
    if (!next) {
      anim.then((_) {
        if (mounted && gen == _panelGen && !_panelExpanded) {
          setState(() => _showExpanded = false);
        }
      }, onError: (_) {});
    }
  }

  InAppWebViewSettings _webSettings() {
    return InAppWebViewSettings(
      isInspectable: kDebugMode,
      disallowOverScroll: true,
      alwaysBounceVertical: false,
      alwaysBounceHorizontal: false,
      // 页面还没提交时，WebView 底下露出 Flutter 的同色底，而不是系统白底。
      transparentBackground: true,
      underPageBackgroundColor: widget.light
          ? _ShellTheme.lightBg
          : _ShellTheme.darkBg,
    );
  }

  void _markViewerReady(int port, WebUri? url) {
    final scheme = url?.scheme;
    if (scheme == null || scheme == 'about') return;
    if (!mounted || _viewerPort != port || _readyPort == port) return;
    setState(() => _readyPort = port);
  }

  bool? _parseLight(Object? value) {
    if (value == null) return null;
    var raw = value.toString().trim().toLowerCase();
    if (raw.length >= 2 &&
        ((raw.startsWith('"') && raw.endsWith('"')) ||
            (raw.startsWith("'") && raw.endsWith("'")))) {
      raw = raw.substring(1, raw.length - 1);
    }
    switch (raw) {
      case 'light':
        return true;
      case 'dark':
        return false;
      default:
        return null;
    }
  }

  void _applyWebTheme(Object? value) {
    final light = _parseLight(value);
    if (light == null || light == widget.light) return;
    widget.onThemeChanged(light);
  }

  Future<void> _refreshAddresses() async {
    final addresses = await RelayServer.lanAddresses();
    if (!mounted) return;
    setState(() => _lanAddresses = addresses);
  }

  int? get _port {
    final port = int.tryParse(_portController.text.trim());
    if (port == null || port < 1024 || port > 65535) return null;
    return port;
  }

  Future<void> _start() async {
    final port = _port;
    if (port == null) {
      setState(() => _error = '端口需在 1024–65535 之间');
      return;
    }
    await _serverReady;
    final server = _server;
    if (server == null) return;
    try {
      await server.start(port: port);
    } on SocketException catch (e) {
      setState(
        () => _error =
            '启动失败，端口 $port 可能已被占用，请换一个端口。（${e.osError?.message ?? e.message}）',
      );
      return;
    }
    // 分析器页面地址固定，开始 / 暂停 / 换端口都不会重新加载，已导入的日志保留。
    if (mounted) setState(() => _error = null);
    await _pushLiveState();
  }

  /// 把“是否在监听”交给网页：监听中它才连接中转，暂停后断开且不再重试。
  Future<void> _pushLiveState() async {
    final web = _webController;
    if (web == null) return;
    try {
      await web.evaluateJavascript(
        source: "window.liveSet && window.liveSet($_listening)",
      );
    } catch (_) {}
  }

  /// 暂停监听：断开手机，已收到的日志仍留在页面里。
  Future<void> _pause() async {
    // 先停手机再让网页断开：网页的连接还开着时，手机最后发来的日志也能收齐。
    await _server?.stop();
    await _pushLiveState();
    if (mounted) setState(() {});
  }

  /// 监听中改端口：先暂停，再用新端口继续，日志保留。
  Future<void> _changePort() async {
    await _pause();
    await _start();
  }

  /// 连接数和计数变化很频繁，合并成每 200ms 刷新一次界面。
  void _scheduleUi() {
    if (_uiTimer != null) return;
    _uiTimer = Timer(const Duration(milliseconds: 200), () async {
      _uiTimer = null;
      await _pullLogBytes();
      if (mounted) setState(() {});
    });
  }

  Future<void> _pullLogBytes() async {
    final web = _webController;
    if (web == null || _viewerPort == null) return;
    try {
      final value = await web.evaluateJavascript(
        source: 'window.__logBytes||0',
      );
      final bytes = _asInt(value);
      if (bytes != null) _viewerBytes = bytes;
    } catch (_) {}
  }

  int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is double) return value.round();
    if (value is String) return int.tryParse(value.replaceAll('"', '').trim());
    return null;
  }

  Future<void> _syncBackState() async {
    final web = _webController;
    if (web == null) return;
    try {
      final can = await web.canGoBack();
      if (mounted && can != _canGoBack) setState(() => _canGoBack = can);
    } catch (_) {}
  }

  Future<void> _goBack() async {
    final web = _webController;
    if (web == null) return;
    try {
      await web.goBack();
    } catch (_) {}
    await _syncBackState();
  }

  /// 网页导出的筛选日志：弹出系统保存对话框，按原格式写到用户选的位置。
  Future<Map<String, Object?>> _saveExport(List<dynamic> args) async {
    try {
      final name = args.isNotEmpty ? '${args[0]}' : 'logs.jsonl';
      final text = args.length > 1 ? '${args[1]}' : '';
      final mime = args.length > 2 ? '${args[2]}' : 'application/octet-stream';
      final uri = await FilePicker.saveFile(
        fileName: name,
        bytes: Uint8List.fromList(utf8.encode(text)),
        mimeType: mime,
        dialogTitle: '保存筛选日志',
      );
      if (uri == null) return {'canceled': true};
      String path;
      try {
        path = uri.scheme == 'file' ? uri.toFilePath() : uri.toString();
      } catch (_) {
        path = uri.toString();
      }
      return {'ok': true, 'path': path};
    } catch (e) {
      return {'ok': false, 'error': '$e'};
    }
  }

  Future<void> _importFiles() async {
    final web = _webController;
    if (web == null) return;
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['jsonl', 'json', 'log', 'txt'],
    );
    for (final file in files) {
      final path = file.path;
      if (path == null) continue;
      final text = await File(path).readAsString();
      await web.evaluateJavascript(
        source:
            'window.__loadText(${jsonEncode(file.name)}, ${jsonEncode(text)});',
      );
    }
    await _pullLogBytes();
    if (mounted) setState(() {});
  }

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        children: [
          _buildPanelShell(),
          _PanelResizeHandle(
            enabled: _panelExpanded,
            onDrag: _resizePanel,
            onReset: _resetPanelWidth,
          ),
          Expanded(
            child: _viewerPort != null ? _buildViewer() : _buildPlaceholder(),
          ),
        ],
      ),
    );
  }

  Widget _buildPanelShell() {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: _panelWidth,
      builder: (context, _) {
        final total = MediaQuery.sizeOf(context).width;
        final target = _clampPanel(_panelWidth.value, total);
        final layoutWidth = _showExpanded ? target : _railWidth;
        return AnimatedBuilder(
          animation: _panelCtrl,
          builder: (context, child) {
            final t = Curves.easeInOutCubic.transform(_panelCtrl.value);
            final width = lerpDouble(_railWidth, target, t)!;
            return SizedBox(
              width: width,
              child: DecoratedBox(
                decoration: BoxDecoration(color: scheme.surface),
                child: ClipRect(child: child),
              ),
            );
          },
          child: OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: layoutWidth,
            maxWidth: layoutWidth,
            child: _showExpanded ? _buildExpanded() : _buildCollapsed(),
          ),
        );
      },
    );
  }

  Widget _buildExpanded() {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final server = _server;
    final listening = _listening;
    final started = _started;
    final canImport = _viewerPort != null;
    final typed = _port;
    final portChanged = listening && typed != null && typed != server!.port;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 8, 4),
          child: Row(
            children: [
              _logo(),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'BiQu 日志',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        height: 1.15,
                      ),
                    ),
                    Text(
                      '本地中转',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              _iconBtn(
                tooltip: '折叠侧栏',
                icon: Icons.keyboard_double_arrow_left_rounded,
                onPressed: _togglePanel,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
          child: _statusPill(listening, started),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
            children: [
              _card(
                title: '监听',
                children: [
                  TextField(
                    controller: _portController,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(5),
                    ],
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) {
                      if (portChanged) _changePort();
                    },
                    decoration: InputDecoration(
                      labelText: '端口',
                      helperText: listening ? '当前监听 ${server!.port}' : null,
                      errorText: typed == null ? '请输入 1024–65535' : null,
                    ),
                  ),
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    onPressed: listening ? _pause : _start,
                    icon: Icon(
                      listening
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      size: 18,
                    ),
                    label: Text(
                      listening ? '暂停监听' : (started ? '继续监听' : '开始监听'),
                    ),
                  ),
                  if (portChanged) ...[
                    const SizedBox(height: 8),
                    FilledButton.tonal(
                      onPressed: _changePort,
                      child: Text('改用端口 $typed'),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.error.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: scheme.error,
                          fontSize: 12,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              _card(
                title: '连接',
                trailing: server?.lastPort != null
                    ? IconButton(
                        tooltip: '刷新电脑 IP',
                        visualDensity: VisualDensity.compact,
                        onPressed: _refreshAddresses,
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                      )
                    : null,
                children: server?.lastPort != null
                    ? _buildConnectInfo(server!)
                    : [_buildIdleHint(started)],
              ),
              _card(
                title: '运行状态',
                children: [
                  _logSizeMeter(server),
                  const SizedBox(height: 10),
                  _statGrid(server),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              OutlinedButton.icon(
                onPressed: _canGoBack ? _goBack : null,
                icon: const Icon(Icons.arrow_back_rounded, size: 18),
                label: const Text('返回上一页'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: canImport ? _importFiles : null,
                icon: const Icon(Icons.file_open_outlined, size: 18),
                label: const Text('导入日志文件'),
              ),
              const SizedBox(height: 6),
              Text(
                '每份导入单独打开，不和实时日志混在一起。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildCollapsed() {
    final listening = _listening;
    final started = _started;
    final canImport = _viewerPort != null;
    return SizedBox(
      width: _railWidth,
      child: Column(
        children: [
          const SizedBox(height: 14),
          _logo(),
          const SizedBox(height: 10),
          _iconBtn(
            tooltip: '展开侧栏',
            icon: Icons.keyboard_double_arrow_right_rounded,
            onPressed: _togglePanel,
          ),
          const SizedBox(height: 16),
          _statusDot(listening, started),
          const Spacer(),
          _iconBtn(
            tooltip: listening ? '暂停监听' : (started ? '继续监听' : '开始监听'),
            icon: listening ? Icons.pause_rounded : Icons.play_arrow_rounded,
            onPressed: listening ? _pause : _start,
            filled: !listening,
          ),
          const SizedBox(height: 8),
          _iconBtn(
            tooltip: '返回上一页',
            icon: Icons.arrow_back_rounded,
            onPressed: _canGoBack ? _goBack : null,
          ),
          const SizedBox(height: 8),
          _iconBtn(
            tooltip: '导入日志文件',
            icon: Icons.file_open_outlined,
            onPressed: canImport ? _importFiles : null,
          ),
          const SizedBox(height: 14),
        ],
      ),
    );
  }

  Widget _logo() {
    final primary = Theme.of(context).colorScheme.primary;
    return Container(
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            primary,
            Color.lerp(primary, const Color(0xFF8AB4FF), 0.55)!,
          ],
        ),
        borderRadius: BorderRadius.circular(10),
      ),
      child: const Text(
        'BQ',
        style: TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w800,
          fontSize: 13,
          letterSpacing: 0.4,
        ),
      ),
    );
  }

  Widget _iconBtn({
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
    bool filled = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onPressed != null;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: filled && enabled ? scheme.primary : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onPressed,
          child: SizedBox(
            width: 36,
            height: 36,
            child: Icon(
              icon,
              size: 20,
              color: !enabled
                  ? scheme.onSurface.withValues(alpha: 0.28)
                  : (filled ? scheme.onPrimary : scheme.onSurfaceVariant),
            ),
          ),
        ),
      ),
    );
  }

  Widget _statusPill(bool listening, bool started) {
    final theme = Theme.of(context);
    final color = _statusColor(listening, started);
    final text = _statusText(listening, started);
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 7),
            Text(
              text,
              style: theme.textTheme.labelMedium?.copyWith(
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _statusDot(bool listening, bool started) {
    final color = _statusColor(listening, started);
    return Tooltip(
      message: _statusText(listening, started),
      child: Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: color.withValues(alpha: listening ? 0.55 : 0),
              blurRadius: 8,
            ),
          ],
        ),
      ),
    );
  }

  Color _statusColor(bool listening, bool started) {
    if (listening) return _ShellTheme.listening;
    if (started) return _ShellTheme.paused;
    return Theme.of(context).colorScheme.outline;
  }

  String _statusText(bool listening, bool started) {
    if (listening) return '监听中';
    if (started) return '已暂停';
    return '未监听';
  }

  Widget _card({
    required String title,
    Widget? trailing,
    required List<Widget> children,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline.withValues(alpha: 0.85)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(title, style: _kicker(theme))),
              ?trailing,
            ],
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }

  TextStyle _kicker(ThemeData theme) {
    return theme.textTheme.labelSmall!.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.6,
    );
  }

  Widget _buildIdleHint(bool started) {
    final theme = Theme.of(context);
    return Text(
      started
          ? '已暂停，日志仍保留在右侧。点击「继续监听」后，手机会重新连接。'
          : '点击「开始监听」后，这里会显示电脑的 IP、端口和 App 连接方式。不监听也可以直接导入外部日志查看。',
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
        height: 1.45,
      ),
    );
  }

  /// 开始监听后一直保留：电脑 IP、端口和 App 连接方式。暂停时也不收起。
  List<Widget> _buildConnectInfo(RelayServer server) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final listening = server.isRunning;
    final phones = server.phoneCount;
    final port = server.lastPort!;
    return [
      if (_lanAddresses.isEmpty)
        Text(
          '未检测到局域网 IP，请确认电脑已连接 Wi-Fi 或网线。',
          style: theme.textTheme.bodySmall?.copyWith(height: 1.45),
        )
      else ...[
        for (final ip in _lanAddresses) _buildValueRow('IP', ip),
        _buildValueRow('端口', '$port'),
        if (_lanAddresses.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 4),
            child: Text(
              '检测到多个 IP，请选择与手机在同一网络的那一个。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ),
      ],
      const SizedBox(height: 10),
      Text('App 连接方式', style: _kicker(theme)),
      const SizedBox(height: 6),
      Text(
        '1. 手机和电脑连接同一个 Wi-Fi\n'
        '2. 在 App 的实时日志设置中填写上面的 IP 和端口\n'
        '3. 连接成功后，日志会实时显示在右侧',
        style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
      ),
      if (_lanAddresses.isNotEmpty) ...[
        const SizedBox(height: 8),
        for (final ip in _lanAddresses) _buildUrlRow('ws://$ip:$port/ingest'),
      ],
      const SizedBox(height: 8),
      Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: listening && phones > 0
                  ? _ShellTheme.listening
                  : scheme.outline,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              !listening
                  ? '已暂停，继续监听后手机会重新连接'
                  : (phones > 0 ? 'App 已连接：$phones 台' : '等待 App 连接'),
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      Text(
        '首次监听时 macOS 可能弹出防火墙提示，请选择允许。',
        style: theme.textTheme.bodySmall?.copyWith(
          color: scheme.onSurfaceVariant,
          height: 1.4,
        ),
      ),
    ];
  }

  Widget _buildValueRow(String label, String value) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surface,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 2, 6),
          child: Row(
            children: [
              SizedBox(
                width: 32,
                child: Text(
                  label,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              Expanded(
                child: SelectableText(
                  value,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              IconButton(
                tooltip: '复制$label',
                visualDensity: VisualDensity.compact,
                onPressed: () => _copy(value),
                icon: Icon(
                  Icons.copy_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildUrlRow(String url) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: SelectableText(
              url,
              style: TextStyle(
                fontSize: 12,
                height: 1.35,
                color: scheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          IconButton(
            tooltip: '复制连接地址',
            visualDensity: VisualDensity.compact,
            onPressed: () => _copy(url),
            icon: Icon(
              Icons.copy_rounded,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _logSizeMeter(RelayServer? server) {
    final used = _viewerBytes ?? server?.bufferBytes ?? 0;
    final cap = server?.maxBufferBytes ?? RelayServer.defaultMaxBufferBytes;
    final ratio = cap == 0 ? 0.0 : (used / cap).clamp(0.0, 1.0);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hot = ratio >= 0.9;
    final bar = hot ? scheme.error : scheme.primary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '日志大小',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            Text(
              '${_formatBytes(used)} / ${_formatBytes(cap)}',
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: hot ? scheme.error : scheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(99),
          child: LinearProgressIndicator(
            value: ratio,
            minHeight: 6,
            backgroundColor: scheme.surface,
            color: bar,
          ),
        ),
      ],
    );
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${_trimNum(kb)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${_trimNum(mb)} MB';
    return '${_trimNum(mb / 1024)} GB';
  }

  String _trimNum(double value) {
    final text = value >= 100
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);
    return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
  }

  Widget _statGrid(RelayServer? server) {
    final items = [
      ('网页已连接', '${server?.viewerCount ?? 0}'),
      ('已收到批次', '${server?.frameCount ?? 0}'),
      ('已收到日志', '${server?.entryCount ?? 0}'),
      ('丢弃无效帧', '${server?.rejectedCount ?? 0}'),
    ];
    return Column(
      children: [
        for (var i = 0; i < items.length; i += 2)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
            child: Row(
              children: [
                Expanded(child: _statTile(items[i].$1, items[i].$2)),
                const SizedBox(width: 8),
                Expanded(child: _statTile(items[i + 1].$1, items[i + 1].$2)),
              ],
            ),
          ),
      ],
    );
  }

  Widget _statTile(String label, String value) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              value,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildViewer() {
    final port = _viewerPort!;
    final bg = widget.light ? _ShellTheme.lightBg : _ShellTheme.darkBg;
    final ready = _readyPort == port;
    return ColoredBox(
      color: bg,
      child: Opacity(
        opacity: ready ? 1 : 0,
        child: _wrapWindowsWheel(
          InAppWebView(
            key: ValueKey(port),
            initialUrlRequest: URLRequest(
              url: WebUri('http://127.0.0.1:$port/'),
            ),
            initialSettings: _webSettings(),
            initialUserScripts: UnmodifiableListView<UserScript>([
              UserScript(
                source: _bootBackgroundJs,
                injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
              ),
              // 告诉页面“我在桌面端里”：是否连接中转由 App 通过 liveSet() 控制。
              UserScript(
                source: 'window.__biquHost = true;',
                injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
              ),
            ]),
            onWebViewCreated: (controller) {
              _webController = controller;
              _canGoBack = false;
              controller.addJavaScriptHandler(
                handlerName: 'biquTheme',
                callback: (args) {
                  _applyWebTheme(args.isEmpty ? null : args.first);
                },
              );
              controller.addJavaScriptHandler(
                handlerName: 'biquSave',
                callback: _saveExport,
              );
              // 页面点“清空”：连同中转的回放缓存一起清，否则下次监听会把旧日志放回来。
              controller.addJavaScriptHandler(
                handlerName: 'biquClear',
                callback: (args) {
                  _server?.clearData();
                },
              );
            },
            onUpdateVisitedHistory: (controller, url, isReload) {
              _syncBackState();
            },
            onLoadStop: (controller, url) async {
              _markViewerReady(port, url);
              _syncBackState();
              // 页面（重新）加载后告诉它当前是否在监听，监听中才会连接。
              unawaited(_pushLiveState());
              final theme = await controller.evaluateJavascript(
                source: "document.documentElement.dataset.theme || 'dark'",
              );
              _applyWebTheme(theme);
            },
            onReceivedError: (controller, request, error) {
              if (request.isForMainFrame == true) {
                _markViewerReady(port, request.url);
              }
            },
            onJsAlert: (controller, request) async {
              await _showMessage(request.message ?? '');
              return JsAlertResponse(
                handledByClient: true,
                action: JsAlertResponseAction.CONFIRM,
              );
            },
            // 分析器页面的“清空”用 confirm 确认，必须由桌面端弹窗，否则会被直接当作取消。
            onJsConfirm: (controller, request) async {
              final ok = await _showMessage(
                request.message ?? '',
                confirm: true,
              );
              return JsConfirmResponse(
                handledByClient: true,
                action: ok
                    ? JsConfirmResponseAction.CONFIRM
                    : JsConfirmResponseAction.CANCEL,
              );
            },
          ),
        ),
      ),
    );
  }

  // Windows 上插件自带的滚轮转发（WebView2 SendMouseInput）和键盘快捷键在本应用里不可靠：
  // 1) 滚轮事件直接交给页面的 __biquWheel（页面侧会检测原生滚轮是否已生效，避免双倍滚动）。
  // 2) Ctrl+C/V/X/A 通过 Flutter 剪贴板与页面 __biquEdit 桥接；Focus 只包住 WebView 子树，
  //    不影响外部端口输入框等 Flutter 控件。macOS 由 MainFlutterWindow.swift 原生处理。
  Widget _wrapWindowsWheel(Widget web) {
    if (defaultTargetPlatform != TargetPlatform.windows) return web;
    return Focus(
      skipTraversal: true,
      onKeyEvent: _onWindowsWebKey,
      child: Listener(
        onPointerSignal: (signal) {
          if (signal is PointerScrollEvent) {
            _queueWheel(signal.localPosition, signal.scrollDelta);
          }
        },
        child: web,
      ),
    );
  }

  KeyEventResult _onWindowsWebKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final kb = HardwareKeyboard.instance;
    if (!kb.isControlPressed || kb.isAltPressed || kb.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.keyC) {
      unawaited(_webEditCopy(cut: false));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyX) {
      unawaited(_webEditCopy(cut: true));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyV) {
      unawaited(_webEditPaste());
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyA) {
      final web = _webController;
      if (web != null) {
        unawaited(
          web
              .evaluateJavascript(
                source: "window.__biquEdit&&window.__biquEdit('selectAll')",
              )
              .catchError((_) {}),
        );
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _webEditCopy({required bool cut}) async {
    final web = _webController;
    if (web == null) return;
    final cmd = cut ? 'cut' : 'copy';
    try {
      final res = await web.evaluateJavascript(
        source: "window.__biquEdit&&window.__biquEdit('$cmd')",
      );
      if (res is String && res.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: res));
      }
    } catch (_) {}
  }

  Future<void> _webEditPaste() async {
    final web = _webController;
    if (web == null) return;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null || text.isEmpty) return;
      await web.evaluateJavascript(
        source:
            "window.__biquEdit&&window.__biquEdit('paste',${jsonEncode(text)})",
      );
    } catch (_) {}
  }

  // 滚轮按 16ms 合并后再发给页面，避免每个滚轮事件都做一次 JS 调用。
  Offset? _wheelPos;
  Offset _wheelDelta = Offset.zero;
  Timer? _wheelTimer;

  void _queueWheel(Offset pos, Offset delta) {
    _wheelPos = pos;
    _wheelDelta += delta;
    _wheelTimer ??= Timer(const Duration(milliseconds: 16), _flushWheel);
  }

  void _flushWheel() {
    _wheelTimer = null;
    final web = _webController;
    final pos = _wheelPos;
    final d = _wheelDelta;
    _wheelDelta = Offset.zero;
    if (web == null || pos == null || (d.dx == 0 && d.dy == 0)) return;
    // Flutter 的 scrollDelta 正值表示向下滚动，与 DOM scrollBy 方向一致。
    unawaited(
      web
          .evaluateJavascript(
            source:
                'window.__biquWheel&&window.__biquWheel(${pos.dx},${pos.dy},${d.dx},${d.dy})',
          )
          .catchError((_) {}),
    );
  }

  Future<bool> _showMessage(String message, {bool confirm = false}) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(message),
        actions: [
          if (confirm)
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(confirm ? '确定' : '知道了'),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  /// 本机分析器服务启动前的极短空档，只铺同色底，不显示文字。
  Widget _buildPlaceholder() {
    return ColoredBox(
      color: widget.light ? _ShellTheme.lightBg : _ShellTheme.darkBg,
      child: const SizedBox.expand(),
    );
  }
}

/// 原生侧栏右缘：左右拖动改宽度，双击回到默认。收起时只留分隔线。
class _PanelResizeHandle extends StatefulWidget {
  const _PanelResizeHandle({
    required this.enabled,
    required this.onDrag,
    required this.onReset,
  });

  final bool enabled;
  final GestureDragUpdateCallback onDrag;
  final VoidCallback onReset;

  @override
  State<_PanelResizeHandle> createState() => _PanelResizeHandleState();
}

class _PanelResizeHandleState extends State<_PanelResizeHandle> {
  bool _active = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final grip = ColoredBox(
      color: scheme.surface,
      child: SizedBox(
        width: 8,
        child: Center(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            width: _active ? 3 : 1,
            color: _active ? scheme.primary : scheme.outline,
          ),
        ),
      ),
    );
    if (!widget.enabled) return grip;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _active = true),
      onExit: (_) {
        if (mounted) setState(() => _active = false);
      },
      child: Tooltip(
        message: '拖动调整宽度，双击恢复默认',
        waitDuration: const Duration(milliseconds: 400),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (details) {
            if (!_active) setState(() => _active = true);
            widget.onDrag(details);
          },
          onHorizontalDragEnd: (_) => setState(() => _active = false),
          onHorizontalDragCancel: () => setState(() => _active = false),
          onDoubleTap: widget.onReset,
          child: grip,
        ),
      ),
    );
  }
}
