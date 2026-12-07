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
import 'package:package_info_plus/package_info_plus.dart';
import 'package:window_manager/window_manager.dart';

import 'relay/peer_client.dart';
import 'relay/relay_server.dart';
import 'ui/device_panel.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(
      titleBarStyle: TitleBarStyle.hidden,
      windowButtonVisibility: true,
    );
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  }
  runApp(BiQuLogsApp(light: _ThemeStore.loadLight()));
}

/// 记住上次的深浅色。macOS 沙盒里这份文件和窗口标题栏读的是同一处。
class _ThemeStore {
  static File get _file {
    if (Platform.isMacOS) {
      final home = Platform.environment['HOME'] ?? '';
      return File('$home/Library/Application Support/biqu_logs/theme');
    }
    final base =
        Platform.environment['APPDATA'] ??
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
    final sep = Platform.pathSeparator;
    return File('$base${sep}biqu_logs${sep}theme');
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
    with SingleTickerProviderStateMixin, WindowListener {
  static const _defaultPort = 8787;
  static const _viewerAsset = 'assets/viewer/index.html';
  static const _railWidth = 68.0;
  static const _titleBarHeight = 38.0;
  static const _macTrafficLightsWidth = 76.0;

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
  Timer? _centerTipTimer;
  String? _centerTip;
  int _centerTipSeq = 0;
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
  bool _isMaximized = false;
  late final PeerMirrorClient _mirrorClient;

  /// 顶部状态栏展示用：`1.0.0+1`（version+build）。
  String? _appVersionLabel;

  @override
  void initState() {
    super.initState();
    _mirrorClient = PeerMirrorClient(
      onNotify: _notify,
      onChanged: () {
        if (mounted) setState(() {});
      },
    );
    _panelCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 1,
    );
    if (Platform.isWindows || Platform.isLinux) {
      windowManager.addListener(this);
      windowManager.isMaximized().then((value) {
        if (mounted) setState(() => _isMaximized = value);
      });
    }
    _loadAppVersion();
    _refreshAddresses();
    _serverReady = _ensureServer();
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      final version = info.version.trim();
      final build = info.buildNumber.trim();
      if (version.isEmpty) return;
      setState(() {
        _appVersionLabel = build.isEmpty ? version : '$version+$build';
      });
    } catch (_) {
      // 版本读取失败时静默忽略，不挡主流程。
    }
  }

  @override
  void onWindowMaximize() {
    if (mounted) setState(() => _isMaximized = true);
  }

  @override
  void onWindowUnmaximize() {
    if (mounted) setState(() => _isMaximized = false);
  }

  /// 启动就拉起本机分析器页面，没开始监听也能导入、查看外部日志。
  Future<void> _ensureServer() async {
    final server = RelayServer(
      loadViewer: () => rootBundle.loadString(_viewerAsset),
    );
    server.onShareOffer = _confirmShareOffer;
    server.onShareFileReceived = _onShareFileReceived;
    server.onMirrorOffer = _confirmMirrorOffer;
    server.onMirrorStarted = _onMirrorStarted;
    server.onMirrorEntries = _onMirrorEntries;
    server.onMirrorClosed = _onMirrorClosed;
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
    if (Platform.isWindows || Platform.isLinux) {
      windowManager.removeListener(this);
    }
    unawaited(_mirrorClient.dispose());
    _panelWidth.dispose();
    _panelCtrl.dispose();
    _uiTimer?.cancel();
    _centerTipTimer?.cancel();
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
    if (_mirrorClient.isActive) {
      await _mirrorClient.stop(notifyPeer: true, silent: true);
    }
    // 先停手机再让网页断开：网页的连接还开着时，手机最后发来的日志也能收齐。
    await _server?.stop();
    await _pushLiveState();
    if (mounted) setState(() {});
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

  /// 窗口居中提示：新消息直接替换旧消息，永远只显示最新一条。
  void _notify(String msg) {
    if (!mounted) return;
    final text = msg.trim();
    if (text.isEmpty) return;
    _centerTipTimer?.cancel();
    final seq = ++_centerTipSeq;
    setState(() => _centerTip = text);
    _centerTipTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || seq != _centerTipSeq) return;
      setState(() => _centerTip = null);
    });
  }

  Widget _buildCenterTip() {
    final tip = _centerTip;
    if (tip == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return IgnorePointer(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Material(
            color: Colors.transparent,
            child: AnimatedOpacity(
              opacity: 1,
              duration: const Duration(milliseconds: 120),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: scheme.inverseSurface.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(10),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.22),
                      blurRadius: 18,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: Text(
                    tip,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: scheme.onInverseSurface,
                      fontSize: 13.5,
                      height: 1.35,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<bool> _confirmShareOffer(IncomingShareOffer offer) async {
    if (!mounted) return false;
    final sizeText = offer.bytes < 1024 * 1024
        ? '${(offer.bytes / 1024).toStringAsFixed(1)} KB'
        : '${(offer.bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black26,
      builder: (_) => AlertDialog(
        title: const Text('收到本地日志共享请求', style: TextStyle(fontSize: 15)),
        content: Text(
          '来自：${offer.fromIp}'
          '${offer.deviceName.isNotEmpty ? '（${offer.deviceName}）' : ''}\n'
          '文件：${offer.fileName}（$sizeText）\n\n'
          '接受后将在独立的日志标签页中打开，不会混入当前实时日志。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('接受'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  void _onShareFileReceived(IncomingShareOffer offer, Uint8List bytes) {
    final text = utf8.decode(bytes, allowMalformed: true);
    final label = offer.deviceName.isNotEmpty
        ? '共享 · ${offer.deviceName} · ${offer.fileName}'
        : '共享 · ${offer.fileName}';
    unawaited(_openLogText(label, text));
    _notify('已接收共享日志：${offer.fileName}');
  }

  Future<bool> _confirmMirrorOffer(IncomingMirrorOffer offer) async {
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black26,
      builder: (_) => AlertDialog(
        title: const Text('收到实时日志镜像请求', style: TextStyle(fontSize: 15)),
        content: Text(
          '来自：${offer.fromIp}'
          '${offer.deviceName.isNotEmpty ? '（${offer.deviceName}）' : ''}\n\n'
          '接受后将新建独立的「镜像」标签页实时接收对方推送的日志，双方随时可主动断开。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('接受'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  void _onMirrorStarted(ActiveInboundMirror mirror) {
    final web = _webController;
    if (web == null) return;
    unawaited(
      web.evaluateJavascript(
        source:
            'window.__openMirrorTab(${jsonEncode(mirror.mirrorId)}, ${jsonEncode(mirror.displayLabel)});',
      ),
    );
    _notify('实时镜像已建立（来自 ${mirror.fromIp}）');
  }

  void _onMirrorEntries(
    String mirrorId,
    String session,
    List<dynamic> entries,
  ) {
    final web = _webController;
    if (web == null) return;
    unawaited(
      web.evaluateJavascript(
        source:
            'window.__appendMirrorEntries(${jsonEncode(mirrorId)}, ${jsonEncode(session)}, ${jsonEncode(entries)});',
      ),
    );
  }

  void _onMirrorClosed(String mirrorId, String reason) {
    if (reason == 'peer_closed') {
      _notify('对方已关闭实时镜像');
    } else if (reason == 'local_closed') {
      _notify('已断开入站实时镜像');
    } else if (reason == 'disconnected') {
      _notify('入站实时镜像连接已断开');
    }
    if (mounted) setState(() {});
  }

  Future<void> _startOutboundMirror() async {
    final server = _server;
    if (server == null) return;
    if (!server.isRunning) {
      _notify('请先点击「开始」监听后再开启实时镜像');
      return;
    }
    final target = await showPeerTargetDialog(
      context,
      title: '开启实时镜像',
      actionLabel: '发起镜像',
      subtitle: '输入对方电脑 IP，对方弹窗确认后，本机收到的手机实时日志将同步到对方的独立镜像标签页。',
    );
    if (target == null || !mounted) return;
    final devices = server.devices;
    final deviceLabel = devices.isEmpty
        ? '实时日志'
        : devices.map((d) => d.displayName).join(', ');
    await _mirrorClient.start(
      target: target,
      fromName: Platform.localHostname,
      deviceLabel: deviceLabel,
      source: server.phoneLogFrames,
    );
  }

  Future<void> _openLogText(String fileName, String text) async {
    final web = _webController;
    if (web == null) return;
    await web.evaluateJavascript(
      source:
          'window.__loadText(${jsonEncode(fileName)}, ${jsonEncode(text)});',
    );
    await _pullLogBytes();
    if (mounted) setState(() {});
  }

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    _notify('已复制');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          Column(
            children: [
              _buildTitleBar(),
              Expanded(
                child: Row(
                  children: [
                    _buildPanelShell(),
                    _PanelResizeHandle(
                      enabled: _panelExpanded,
                      onDrag: _resizePanel,
                      onReset: _resetPanelWidth,
                    ),
                    Expanded(
                      child: _viewerPort != null
                          ? _buildViewer()
                          : _buildPlaceholder(),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (_centerTip != null) _buildCenterTip(),
        ],
      ),
    );
  }

  Widget _buildTitleBar() {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final isMac = Platform.isMacOS;
    final showWinButtons = Platform.isWindows || Platform.isLinux;

    return Container(
      height: _titleBarHeight,
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(
          bottom: BorderSide(color: scheme.outline.withValues(alpha: 0.6)),
        ),
      ),
      child: Row(
        children: [
          SizedBox(width: isMac ? _macTrafficLightsWidth : 12),
          _statusRow(_listening, _started, _server),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onDoubleTap: () async {
                if (await windowManager.isMaximized()) {
                  await windowManager.unmaximize();
                } else {
                  await windowManager.maximize();
                }
              },
              child: const DragToMoveArea(child: SizedBox.expand()),
            ),
          ),
          if (_appVersionLabel != null)
            Padding(
              padding: EdgeInsets.only(right: showWinButtons ? 4 : 12),
              child: Tooltip(
                message: 'App 版本 ${_appVersionLabel!}',
                child: Text(
                  'v${_appVersionLabel!}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          if (showWinButtons) ...[
            WindowCaptionButton.minimize(
              brightness: brightness,
              onPressed: () => windowManager.minimize(),
            ),
            if (_isMaximized)
              WindowCaptionButton.unmaximize(
                brightness: brightness,
                onPressed: () => windowManager.unmaximize(),
              )
            else
              WindowCaptionButton.maximize(
                brightness: brightness,
                onPressed: () => windowManager.maximize(),
              ),
            WindowCaptionButton.close(
              brightness: brightness,
              onPressed: () => windowManager.close(),
            ),
          ],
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
        const SizedBox(height: 8),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
            children: [
              _card(
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      SizedBox(
                        height: 30,
                        child: Center(
                          child: Text(
                            '端口：',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w500,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ),
                      Expanded(
                        child: Container(
                          height: 30,
                          alignment: Alignment.center,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          decoration: BoxDecoration(
                            color: theme.inputDecorationTheme.fillColor,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: listening
                                  ? scheme.outline.withValues(alpha: 0.45)
                                  : scheme.outline,
                            ),
                          ),
                          child: TextField(
                            controller: _portController,
                            enabled: !listening,
                            maxLines: 1,
                            keyboardType: TextInputType.number,
                            style: TextStyle(
                              fontSize: 13,
                              height: 1.2,
                              color: listening
                                  ? scheme.onSurface.withValues(alpha: 0.5)
                                  : scheme.onSurface,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                            inputFormatters: [
                              FilteringTextInputFormatter.digitsOnly,
                              LengthLimitingTextInputFormatter(5),
                            ],
                            onChanged: (_) => setState(() {}),
                            onSubmitted: (_) {
                              if (!listening) _start();
                            },
                            decoration: null,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 70,
                        height: 30,
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(70, 30),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 0,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          onPressed: listening ? _pause : _start,
                          icon: Icon(
                            listening
                                ? Icons.stop_rounded
                                : Icons.play_arrow_rounded,
                            size: 16,
                          ),
                          label: Text(
                            listening ? '停止' : '开始',
                            style: const TextStyle(fontSize: 12.5),
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (typed == null) ...[
                    const SizedBox(height: 6),
                    Text(
                      '端口需在 1024–65535 之间',
                      style: TextStyle(color: scheme.error, fontSize: 11.5),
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
                children: server?.lastPort != null
                    ? _buildConnectInfo(server!)
                    : [_buildIdleHint(started)],
              ),
              _card(title: '协作镜像', children: _buildMirrorSection(server)),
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
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: canImport ? _showLocalApiHelp : null,
                icon: const Icon(Icons.hub_outlined, size: 18),
                label: const Text('本机 AI 接口'),
              ),
              const SizedBox(height: 6),
              Text(
                '每份导入单独打开，不和实时日志混在一起。本机 AI 可通过 HTTP 读取实时缓存。',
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

  Future<void> _showLocalApiHelp() async {
    final server = _server;
    final port = _viewerPort ?? server?.viewerPort;
    if (server == null || port == null) {
      _notify('分析器服务尚未就绪');
      return;
    }
    final catalog = server.apiCatalog();
    final text = _formatApiHelpText(catalog);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final endpoints =
            (catalog['endpoints'] as List?)?.cast<Map>() ?? const [];
        return AlertDialog(
          title: const Text('本机 AI 接口', style: TextStyle(fontSize: 15)),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    catalog['note']?.toString() ?? '',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                  const SizedBox(height: 10),
                  SelectableText(
                    'Base  ${catalog['base']}',
                    style: const TextStyle(
                      fontFamily: 'Menlo',
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 12),
                  for (final ep in endpoints) ...[_apiEndpointCard(scheme, ep)],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                _copy(text);
              },
              child: const Text('一键复制全部'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }

  Widget _apiEndpointCard(ColorScheme scheme, Map ep) {
    final query = ep['query'];
    final responseFields = ep['responseFields'];
    final responseExample = ep['responseExample'];
    final exampleJson = responseExample == null
        ? ''
        : (responseExample is String
              ? responseExample
              : const JsonEncoder.withIndent('  ').convert(responseExample));
    TextStyle metaStyle() => TextStyle(
      fontSize: 11.5,
      height: 1.35,
      color: scheme.onSurface.withValues(alpha: 0.72),
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(10, 8, 8, 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: scheme.outline.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${ep['method'] ?? 'GET'}  ${ep['path'] ?? ''}',
                  style: const TextStyle(
                    fontFamily: 'Menlo',
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: '复制此接口 URL',
                visualDensity: VisualDensity.compact,
                onPressed: () => _copy('${ep['example'] ?? ''}'),
                icon: const Icon(Icons.copy_rounded, size: 16),
              ),
            ],
          ),
          Text(
            '${ep['summary'] ?? ''}',
            style: TextStyle(
              fontSize: 12,
              color: scheme.onSurface.withValues(alpha: 0.75),
            ),
          ),
          const SizedBox(height: 4),
          SelectableText(
            '${ep['example'] ?? ''}',
            style: TextStyle(
              fontFamily: 'Menlo',
              fontSize: 11.5,
              color: scheme.primary,
            ),
          ),
          if (query is Map && query.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '请求参数',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface.withValues(alpha: 0.85),
              ),
            ),
            const SizedBox(height: 4),
            for (final e in query.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: SelectableText(
                  '• ${e.key}：${e.value}',
                  style: metaStyle(),
                ),
              ),
          ],
          if (responseFields is Map && responseFields.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '响应字段',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface.withValues(alpha: 0.85),
              ),
            ),
            const SizedBox(height: 4),
            for (final e in responseFields.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: SelectableText(
                  e.value is Map ? '• ${e.key}：' : '• ${e.key}：${e.value}',
                  style: metaStyle(),
                ),
              ),
            // entries[] 嵌套字段
            for (final e in responseFields.entries)
              if (e.value is Map)
                for (final nested in (e.value as Map).entries)
                  Padding(
                    padding: const EdgeInsets.only(left: 12, bottom: 2),
                    child: SelectableText(
                      '◦ ${nested.key}：${nested.value}',
                      style: metaStyle(),
                    ),
                  ),
          ],
          if (exampleJson.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '响应示例',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface.withValues(alpha: 0.85),
              ),
            ),
            const SizedBox(height: 4),
            SelectableText(
              exampleJson.trimRight(),
              style: TextStyle(
                fontFamily: 'Menlo',
                fontSize: 11,
                height: 1.35,
                color: scheme.onSurface.withValues(alpha: 0.8),
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _formatApiHelpText(Map<String, dynamic> catalog) {
    final buf = StringBuffer()
      ..writeln('BiQuLogs 本机 AI HTTP API（仅 127.0.0.1）')
      ..writeln(catalog['note'] ?? '')
      ..writeln()
      ..writeln('Base: ${catalog['base']}')
      ..writeln();
    final endpoints = (catalog['endpoints'] as List?) ?? const [];
    for (final raw in endpoints) {
      if (raw is! Map) continue;
      buf
        ..writeln('${raw['method'] ?? 'GET'} ${raw['path'] ?? ''}')
        ..writeln('  ${raw['summary'] ?? ''}')
        ..writeln('  URL: ${raw['example'] ?? ''}');
      final query = raw['query'];
      if (query is Map && query.isNotEmpty) {
        buf.writeln('  请求参数:');
        for (final e in query.entries) {
          buf.writeln('    - ${e.key}: ${e.value}');
        }
      }
      final fields = raw['responseFields'];
      if (fields is Map && fields.isNotEmpty) {
        buf.writeln('  响应字段:');
        for (final e in fields.entries) {
          if (e.value is Map) {
            buf.writeln('    - ${e.key}:');
            for (final nested in (e.value as Map).entries) {
              buf.writeln('      - ${nested.key}: ${nested.value}');
            }
          } else {
            buf.writeln('    - ${e.key}: ${e.value}');
          }
        }
      }
      final example = raw['responseExample'];
      if (example != null) {
        buf.writeln('  响应示例:');
        final text = example is String
            ? example.trimRight()
            : const JsonEncoder.withIndent('    ').convert(example);
        for (final line in text.split('\n')) {
          buf.writeln('    $line');
        }
      }
      buf.writeln();
    }
    buf
      ..writeln('curl 示例：')
      ..writeln('  curl "${catalog['base']}/api/status"')
      ..writeln('  curl "${catalog['base']}/api/logs?level=error&limit=50"');
    return buf.toString().trimRight();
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
          const SizedBox(height: 8),
          _iconBtn(
            tooltip: '本机 AI 接口',
            icon: Icons.hub_outlined,
            onPressed: canImport ? _showLocalApiHelp : null,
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

  Widget _statusRow(bool listening, bool started, RelayServer? server) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final ip = _lanAddresses.isNotEmpty ? _lanAddresses.first : null;
    final port =
        (listening ? server?.lastPort : null) ?? _port ?? server?.lastPort;
    final endpoint = ip == null ? null : (port != null ? '$ip:$port' : ip);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _statusPill(listening, started),
        const SizedBox(width: 8),
        if (endpoint != null)
          Tooltip(
            message: '点击复制 $endpoint',
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => _copy(endpoint),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      endpoint,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.copy_rounded,
                      size: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          )
        else
          Text(
            '未检测到 IP',
            style: theme.textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        const SizedBox(width: 2),
        SizedBox(
          width: 24,
          height: 24,
          child: IconButton(
            padding: EdgeInsets.zero,
            tooltip: '刷新电脑 IP',
            onPressed: _refreshAddresses,
            icon: Icon(
              Icons.refresh_rounded,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _statusPill(bool listening, bool started) {
    final theme = Theme.of(context);
    final color = _statusColor(listening, started);
    final text = _statusText(listening, started);
    return Container(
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
    if (listening) return '日志接收中';
    if (started) return '已暂停';
    return '接收关闭';
  }

  Widget _card({
    String? title,
    Widget? trailing,
    required List<Widget> children,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: title != null
          ? const EdgeInsets.fromLTRB(12, 10, 12, 12)
          : const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline.withValues(alpha: 0.85)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null) ...[
            Row(
              children: [
                Expanded(child: Text(title, style: _kicker(theme))),
                ?trailing,
              ],
            ),
            const SizedBox(height: 8),
          ],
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
          ? '已暂停，日志仍保留在右侧。点击「开始」后，手机会重新连接。'
          : '点击「开始」后等待 App 连接。不监听也可以直接导入外部日志查看。',
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
        height: 1.45,
      ),
    );
  }

  List<Widget> _buildMirrorSection(RelayServer? server) {
    final scheme = Theme.of(context).colorScheme;
    final outboundStatus = _mirrorClient.status;
    final outboundTarget = _mirrorClient.target;
    final inbounds = server?.inboundMirrors ?? const <ActiveInboundMirror>[];

    String statusLabel(OutboundMirrorStatus s) {
      switch (s) {
        case OutboundMirrorStatus.waitingConfirm:
          return '等待对方确认…';
        case OutboundMirrorStatus.active:
          return '镜像中';
        case OutboundMirrorStatus.retrying:
          return '断线重试中（1/1）…';
        case OutboundMirrorStatus.idle:
          return '';
      }
    }

    return [
      if (outboundStatus == OutboundMirrorStatus.idle)
        SizedBox(
          width: double.infinity,
          height: 34,
          child: FilledButton.tonal(
            style: FilledButton.styleFrom(
              minimumSize: const Size(double.infinity, 34),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            onPressed: server != null ? _startOutboundMirror : null,
            child: const Text('实时镜像到他人', style: TextStyle(fontSize: 12.5)),
          ),
        )
      else
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.6),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '发往 ${outboundTarget?.display ?? ''}',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      statusLabel(outboundStatus),
                      style: TextStyle(
                        fontSize: 11.5,
                        color: outboundStatus == OutboundMirrorStatus.active
                            ? _ShellTheme.listening
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: () => _mirrorClient.stop(),
                child: const Text('断开', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      for (final m in inbounds) ...[
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.6),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '来自 ${m.fromIp}',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      m.deviceName.isNotEmpty ? '接收中 · ${m.deviceName}' : '接收中',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: _ShellTheme.listening,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: () => server?.stopInboundMirror(m.mirrorId),
                child: const Text('断开', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      ],
    ];
  }

  /// 连接状态与在线设备列表。
  List<Widget> _buildConnectInfo(RelayServer server) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final listening = server.isRunning;
    final phones = server.phoneCount;
    return [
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
                  ? (server.disconnectedDevices.isEmpty
                        ? '已暂停，点击「开始」后手机端需重连'
                        : '已暂停 · 断联 ${server.disconnectedDevices.length} 台（日志仍可查看）')
                  : (phones > 0
                        ? '已连接设备：$phones 台'
                              '${server.disconnectedDevices.isEmpty ? '' : ' · 断联 ${server.disconnectedDevices.length} 台'}'
                        : (server.disconnectedDevices.isEmpty
                              ? '等待 App 连接…'
                              : '等待重连 · 断联 ${server.disconnectedDevices.length} 台')),
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      OnlineDevicesSection(
        server: server,
        onOpenLog: _openLogText,
        onNotify: _notify,
      ),
    ];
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
              // 关闭镜像标签页时，同步向对端下发 mirror_stop 断开镜像连接。
              controller.addJavaScriptHandler(
                handlerName: 'biquCloseMirror',
                callback: (args) {
                  final id = args.isNotEmpty ? '${args.first}' : '';
                  if (id.isNotEmpty) {
                    unawaited(_server?.stopInboundMirror(id));
                  }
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
