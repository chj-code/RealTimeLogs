import 'dart:async';
import '../notes/note_capture.dart';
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

import '../analytics/analytics_document_store.dart';
import '../core/app_features.dart';
import '../core/app_identity.dart';
import '../core/app_process_registry.dart';
import '../core/app_support_paths.dart';
import '../core/build_metadata.dart';
import '../core/logging/console_log.dart';
import '../core/python_environment.dart';
import '../device_log/device_log_page.dart';
import '../net_tools/net_tools_page.dart';
import '../notes/note_page.dart';
import '../packaging/packaging_page.dart';
import '../protocol_tools/protocol_tools_page.dart';
import '../relay/peer_client.dart';
import '../relay/relay_server.dart';
import '../relay/ui/device_panel.dart';
import '../relay/ui/lan_address_button.dart';
import '../replay/replay_settings_dialog.dart';
import '../replay/replay_window.dart';
import '../shared/diagnostics/report_book.dart';
import '../shared/lan_address.dart';
import '../tools/tools_page.dart';
import '../translation/translation_collaborator_window.dart';
import '../translation_maintenance/dart_translation_collaboration.dart';
import '../translation_maintenance/dart_translation_collaboration_page.dart';
import '../translation_maintenance/translation_maintenance_page.dart';
import '../ui/app_help.dart';
import '../ui/app_toast.dart';
import '../ui/python_environment_button.dart';
import '../ui/shell_theme.dart';
import '../webview/app_web_view_environment.dart';
import '../webview/windows_web_input.dart';
import 'console_log_settings.dart';
import 'panel_window.dart';
import 'panel_workspace.dart';

class RelayHomePage extends StatefulWidget {
  const RelayHomePage({
    super.key,
    required this.light,
    required this.accent,
    required this.onThemeChanged,
    required this.onAccentChanged,
    this.collaboration,
    this.openPanelWindow,
  });

  final DartTranslationCollaboration? collaboration;
  final Future<bool> Function(ConsolePanel)? openPanelWindow;
  final bool light;
  final Color accent;
  final ValueChanged<bool> onThemeChanged;
  final ValueChanged<Color> onAccentChanged;

  @override
  State<RelayHomePage> createState() => _RelayHomePageState();
}

class _RelayHomePageState extends State<RelayHomePage>
    with SingleTickerProviderStateMixin, WindowListener {
  static Directory get _receivedLogsDir =>
      AppSupportPaths.directory('received_logs');

  static const _defaultPort = 8787;
  static const _viewerAsset = 'assets/viewer/index.html';

  /// 折叠后只剩一列 36px 图标按钮，左右各留 8px。
  static const _railWidth = 52.0;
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
  static const _bootBackgroundJs = r"""
(function () {
  var light = false;
  try {
    light = JSON.parse(localStorage.getItem('flutter-app-console-ui') || '{}').theme === 'light';
  } catch (e) {}
  var bg = light ? '#f4f7fb' : '#12161d';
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
""";

  final _portController = TextEditingController(text: '$_defaultPort');
  late final AnimationController _panelCtrl;
  List<LanAddress> _lanAddresses = const [];
  String _hostname = '';
  Future<void>? _addressRead;

  /// 第一次开始监听时创建，暂停后保留，已收到的日志不会丢。
  RelayServer? _server;
  StreamSubscription<void>? _serverSub;

  /// 分析器页面当前使用的端口；为空表示还没开始过监听。
  int? _viewerPort;
  InAppWebViewController? _webController;
  List<String> _logModels = const [];
  Set<String> _selectedLogModels = const {};
  String? _lastLogSessions;
  late final ReplayWindow _replayWindow = ReplayWindow(
    onOpenSettings: () => _openReplaySettings(fromReplayWindow: true),
    latestToken: _latestTokenFromViewer,
    theme: () => (
      light: widget.light,
      accentHex: ThemeStore.hex(
        widget.light ? widget.accent : ShellTheme.accentForDark(widget.accent),
      ),
    ),
  );

  /// 内嵌网页是否还能后退。网页进入第二页后，侧栏的返回按钮据此可用。
  bool _canGoBack = false;

  /// 分析器页面当前保留的日志字节数；还没读到时用中转缓存的大小。
  int? _viewerBytes;
  Timer? _uiTimer;
  String? _error;
  bool _panelExpanded = true;
  bool _keepSidebarOpen = false;
  bool _showExpanded = true;
  int _panelGen = 0;

  /// 分析器页面已经画出内容的端口。未就绪时藏起 WebView，只露出同色底。
  int? _readyPort;

  bool get _listening => _server?.isRunning ?? false;

  /// 成功监听过至少一次（暂停后仍为 true）。
  bool get _started => _server?.lastPort != null;

  Future<void>? _serverReady;
  late final _dartCollaboration =
      widget.collaboration ??
      DartTranslationCollaboration(
        AppSupportPaths.file(
          TranslationCollaboratorWindow.enabled
              ? 'collaborator_test/${TranslationCollaboratorWindow.session}/dart_translation_collaboration.json'
              : 'dart_translation_collaboration.json',
        ),
      );

  /// 独立协作入口，与本地工程工具的可用性分离。
  static const _translationNavVisible = true;
  final _solo = PanelWindows.shared.current;
  late ConsolePanel _tab = _solo ?? ConsolePanel.logs;
  late ConsolePanel _first = _tab;
  ConsolePanel? _second;
  // 每个功能最多启动一次。仅在原面板仍在分屏中时，才在窗口就绪后移出。
  final _detachOnReady = <ConsolePanel, bool>{};
  Axis _axis = Axis.horizontal;

  bool _visible(ConsolePanel panel) => panel == _first || panel == _second;

  void _select(ConsolePanel panel, {ConsolePanel? replace}) {
    if (_solo != null && panel != _solo) return;
    if (replace != null && (!_visible(replace) || _visible(panel))) return;
    if (!_visible(panel)) {
      final previous = replace ?? _tab;
      if (_detachOnReady.containsKey(previous)) {
        _detachOnReady[previous] = false;
      }
      if (previous == _second) {
        _second = panel;
      } else {
        _first = panel;
      }
    }
    _tab = panel;
  }

  void _split(Axis axis, {ConsolePanel? withPanel}) {
    if (withPanel != null && (_second != null || _visible(withPanel))) return;
    setState(() {
      _axis = axis;
      if (_second != null) return;
      _second =
          withPanel ??
          (_first == ConsolePanel.logs
              ? ConsolePanel.device
              : ConsolePanel.logs);
      _tab = _second!;
    });
  }

  void _closePane(ConsolePanel panel) => setState(() {
    if (panel == _first) _first = _second!;
    _second = null;
    _keepSidebarOpen = false;
    _tab = _first;
    // 后续新建的分屏不属于这次窗口请求。
    _detachOnReady.updateAll((_, _) => false);
  });

  Future<void> _openWindow(ConsolePanel panel) async {
    if (_detachOnReady.containsKey(panel)) return;
    _detachOnReady[panel] = _second != null && _visible(panel);
    try {
      if (panel == ConsolePanel.notes && !await _saveNotes()) return;
      final open = widget.openPanelWindow ?? PanelWindows.shared.open;
      final ready = await open(panel);
      if (mounted && ready && _detachOnReady[panel] == true) {
        _closePane(panel);
      }
    } catch (e) {
      if (mounted) _notify('无法打开${panel.label}窗口 · $e');
    } finally {
      _detachOnReady.remove(panel);
    }
  }

  final _toolsKey = GlobalKey<ToolsPageState>();
  final _notesKey = GlobalKey<NotePageState>();
  final _deviceLogKey = GlobalKey<DeviceLogPageState>();
  final _reports = AppFeatures.netTools ? NetworkReports() : null;
  final _netToolsKey = GlobalKey<NetToolsPageState>();
  final _protocolKey = GlobalKey<ProtocolToolsPageState>();
  void _sendExcerpt(String id, String text) {
    if (id != 'http' && id != 'mqtt') {
      _toolsKey.currentState?.receiveNote(id, text);
      return;
    }
    final target = id == 'http' ? ConsolePanel.network : ConsolePanel.protocols;
    if (_solo != null || _reports == null) {
      _notify('请在主窗口中使用网络或协议调试');
      return;
    }
    final raw = text.trim();
    if (id == 'http') {
      final address = InternetAddress.tryParse(raw);
      final uri = address == null
          ? Uri.tryParse(raw)
          : Uri(scheme: 'http', host: address.address);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty) {
        _notify('请选中一条 HTTP 地址或 IP');
        return;
      }
      _openTab(target);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final page = _netToolsKey.currentState;
        if (page == null) {
          if (mounted) _notify('请在主窗口中打开网络工具');
          return;
        }
        page.openHttp({'method': 'GET', 'url': uri.toString()});
      });
    } else {
      _openTab(target);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final page = _protocolKey.currentState;
        if (page == null) {
          if (mounted) _notify('请在主窗口中打开协议调试');
          return;
        }
        page.openTopic(raw);
      });
    }
  }

  Future<Map> _parseNetworkCurl(String text) async {
    final web = _webController;
    final port = _viewerPort;
    if (web == null ||
        port == null ||
        (await web.getUrl())?.toString() != 'http://127.0.0.1:$port/') {
      throw const FormatException('请等待 App 端日志加载完成后再解析 cURL');
    }
    final result = await web.callAsyncJavaScript(
      functionBody: '''
        if (location.origin !== expectedOrigin) return null;
        try { return JSON.stringify(parseCurl(command)); }
        catch (e) { return JSON.stringify({error: e.message}); }
      ''',
      arguments: {'command': text, 'expectedOrigin': 'http://127.0.0.1:$port'},
    );
    final value = result?.value;
    if (value is! String) throw const FormatException('无法解析 cURL');
    final parsed = jsonDecode(value);
    if (parsed is! Map) throw const FormatException('cURL 格式错误');
    if (parsed['error'] != null) {
      throw FormatException(parsed['error'].toString());
    }
    return parsed;
  }

  void _openTab(ConsolePanel tab) => setState(() => _select(tab));

  bool _showCollaboratorTest = false;
  int _translationTitleTaps = 0;
  DateTime? _lastTranslationTitleTap;

  void _openTranslation() {
    if (!AppFeatures.collaboration) return;
    final now = DateTime.now();
    setState(() {
      _select(ConsolePanel.translation);
      if (_showCollaboratorTest || TranslationCollaboratorWindow.enabled) {
        return;
      }
      if (_lastTranslationTitleTap == null ||
          now.difference(_lastTranslationTitleTap!) >
              const Duration(seconds: 2)) {
        _translationTitleTaps = 0;
      }
      _lastTranslationTitleTap = now;
      if (++_translationTitleTaps >= 8) _showCollaboratorTest = true;
    });
  }

  void _openLogs() {
    setState(() {
      _select(ConsolePanel.logs);
      _translationTitleTaps = 0;
      _lastTranslationTitleTap = null;
    });
  }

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
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      // 所有桌面平台都监听窗口事件：需要拦截关闭以统一回收子进程。
      windowManager.addListener(this);
      // 阻止默认关闭，改由 onWindowClose 先清理再 destroy，避免子进程残留。
      unawaited(windowManager.setPreventClose(true));
      if (Platform.isWindows || Platform.isLinux) {
        windowManager.isMaximized().then((value) {
          if (mounted) setState(() => _isMaximized = value);
        });
      }
    }
    if (AppFeatures.workspaceTools && TranslationCollaboratorWindow.enabled) {
      _select(ConsolePanel.translation);
    }
    _loadAppVersion();
    if (_solo == ConsolePanel.notes ||
        _solo == ConsolePanel.device ||
        _solo == ConsolePanel.protocols ||
        _solo == ConsolePanel.packaging) {
      return;
    }
    if (AppFeatures.collaboration) {
      _dartCollaboration.onNotice = _notify;
      _dartCollaboration.onInvite = (offer) async {
        if (!mounted) return false;
        final accepted =
            await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('翻译协作邀请'),
                content: SizedBox(
                  width: 360,
                  child: Text(
                    '来自：${offer['name']} (${offer['address']})\n'
                    '项目：${offer['projectName']}\n分支：${offer['branch']}\n\n'
                    '${offer['editable'] == true ? '可编辑翻译并提交主端审核' : '仅可查看翻译及搜索引用'}\n'
                    '接受后将进入翻译协作面板。'
                    '${offer['willArchiveLocalWork'] == true ? '\n\n当前有未处理草稿'
                              '${(offer['localDraftCount'] as int?) != null && (offer['localDraftCount'] as int) > 0 ? ' ${offer['localDraftCount']} 条' : ''}'
                              '${offer['hasPendingSubmission'] == true ? '，以及待确认提交' : ''}。'
                              '接受将把它们归档到本机，可稍后在原项目中恢复。' : ''}',
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('拒绝'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: Text(
                      offer['willArchiveLocalWork'] == true ? '归档并接受' : '接受',
                    ),
                  ),
                ],
              ),
            ) ??
            false;
        if (accepted && mounted) {
          _openTab(ConsolePanel.translation);
          unawaited(
            windowManager
                .show()
                .then((_) => windowManager.focus())
                .catchError((Object _) {}),
          );
        }
        return accepted;
      };
    }
    if (!TranslationCollaboratorWindow.enabled) _refreshAddresses();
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
  void onWindowFocus() {
    unawaited(PythonEnvironment.shared.refresh());
  }

  Future<bool> _saveNotes() async {
    if (await _toolsKey.currentState?.flush() == false) return false;
    final page = _notesKey.currentState;
    if (page == null || await page.flush()) return true;
    if (mounted) {
      _openTab(ConsolePanel.notes);
      _notify('笔记尚未保存，请重试或复制正文后再关闭窗口');
    }
    return false;
  }

  Future<bool> _lockNotes() async {
    if (await _toolsKey.currentState?.flush() == false) return false;
    final page = _notesKey.currentState;
    if (page == null || await page.flushAndLock()) return true;
    if (mounted) {
      _openTab(ConsolePanel.notes);
      _notify('笔记尚未保存，请重试或复制正文后再关闭窗口');
    }
    return false;
  }

  bool _closingWindow = false;
  @override
  void onWindowClose() async {
    if (_closingWindow) return;
    _closingWindow = true;
    if (!await _lockNotes()) {
      _closingWindow = false;
      return;
    }
    // 退出前同步强杀所有登记的子进程（串口采集 / 烧录 / pip 安装 / MCP），
    // 否则 Process.start 拉起的独立进程会在引擎退出后残留并占用串口。
    AppProcessRegistry.instance.killAllSync();
    // 解除拦截后真正关闭；destroy 比 close 更彻底，确保进程随之退出。
    unawaited(() async {
      try {
        try {
          await _deviceLogKey.currentState?.flushOnClose();
        } catch (error) {
          ConsoleLog.w('device-log', '退出时保存串口设置失败', data: error);
        }
        final notes = _notesKey.currentState;
        if (notes != null && !await notes.flush()) {
          throw StateError('笔记尚未保存');
        }
        if (AppFeatures.netTools) await ProtocolToolsPage.flushLogs();
        await windowManager.setPreventClose(false);
        await windowManager.destroy();
      } catch (error) {
        ConsoleLog.w('window', '关闭窗口失败', data: error);
        _notesKey.currentState?.unlock();
        _closingWindow = false;
        if (mounted) _notify('关闭窗口失败，请重试');
        try {
          await windowManager.setPreventClose(true);
        } catch (_) {}
      }
    }());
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
      loadViewer: () async {
        final page = await rootBundle.loadString(_viewerAsset);
        final docs = await rootBundle.loadString(
          'assets/viewer/analytics_document.js',
        );
        return page.replaceFirst('/* ANALYTICS_DOCUMENT */', docs);
      },
    );
    if (AppFeatures.collaboration) {
      try {
        await _dartCollaboration.restore();
        server.onDartTranslationRequest = _dartCollaboration.accept;
      } catch (e) {
        _notify('协作草稿恢复失败：$e');
      }
    }
    if (!mounted) {
      await server.dispose();
      return;
    }
    if (!TranslationCollaboratorWindow.enabled) {
      server.onShareOffer = _confirmShareOffer;
      server.onShareFileReceived = _onShareFileReceived;
      server.onMirrorOffer = _confirmMirrorOffer;
      server.onMirrorGap = _notify;
      server.onMirrorStarted = _onMirrorStarted;
      server.onMirrorEntries = _onMirrorEntries;
      server.onMirrorClosed = _onMirrorClosed;
      server.onApiViewerLogs = _apiViewerLogs;
    }
    _server = server;
    _serverSub = server.changes.listen((_) => _scheduleUi());
    try {
      if (TranslationCollaboratorWindow.enabled) {
        await server.start(port: 0, address: InternetAddress.loopbackIPv4);
        if (mounted) setState(() => _portController.text = '${server.port}');
        return;
      }
      final port = await server.startViewer();
      if (!mounted) return;
      setState(() => _viewerPort = port);
    } catch (e) {
      ConsoleLog.e('relay', '服务启动失败', data: e);
      if (!mounted) return;
      setState(() => _error = '服务启动失败：$e');
      if (TranslationCollaboratorWindow.enabled) _notify('协作服务启动失败：$e');
    }
  }

  @override
  void didUpdateWidget(covariant RelayHomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.light != widget.light) {
      // 顶部深浅色：壳层 Material 主题 + 日志 WebView + 各工具页（经 Theme.brightness → WebView）。
      _webController?.setSettings(settings: _webSettings());
      unawaited(_pushThemeToWeb(widget.light));
      // 深浅切换后强调色提亮规则也会变，需同步推到日志页。
      unawaited(_pushAccentToWeb(widget.accent));
      unawaited(_replayWindow.pushTheme());
    } else if (oldWidget.accent.toARGB32() != widget.accent.toARGB32()) {
      unawaited(_pushAccentToWeb(widget.accent));
      unawaited(_replayWindow.pushTheme());
    }
  }

  Future<void> _pushThemeToWeb(bool light) async {
    final web = _webController;
    if (web == null) return;
    final theme = light ? 'light' : 'dark';
    try {
      await web.evaluateJavascript(
        source: "window.__facSetTheme&&window.__facSetTheme('$theme')",
      );
    } catch (_) {}
  }

  Future<void> _pushAccentToWeb(Color accent) async {
    final web = _webController;
    if (web == null) return;
    // 深色与壳层 Material primary 一致，使用提亮后的强调色。
    final effective = widget.light ? accent : ShellTheme.accentForDark(accent);
    final hex = ThemeStore.hex(effective);
    try {
      await web.evaluateJavascript(
        source: "window.__facSetAccent&&window.__facSetAccent('$hex')",
      );
    } catch (_) {}
  }

  void _toggleShellTheme() {
    widget.onThemeChanged(!widget.light);
  }

  @override
  void dispose() {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      windowManager.removeListener(this);
    }
    // 兜底：若退出未经窗口关闭回调（如引擎回收），这里再同步清理一次。
    AppProcessRegistry.instance.killAllSync();
    if (AppFeatures.collaboration) _dartCollaboration.dispose();
    unawaited(_mirrorClient.dispose());
    unawaited(_replayWindow.close());
    _reports?.dispose();
    _panelWidth.dispose();
    _panelCtrl.dispose();
    _uiTimer?.cancel();
    _wheelTimer?.cancel();
    _serverSub?.cancel();
    unawaited(_disposeServerAfterStart());
    _portController.dispose();
    super.dispose();
  }

  Future<void> _disposeServerAfterStart() async {
    try {
      await _serverReady;
    } catch (_) {
      /* Startup reports its own error. */
    }
    await _server?.dispose();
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

  void _resizePanel(DragUpdateDetails details, double total) {
    _panelWidth.value = _clampPanel(
      _panelWidth.value + details.delta.dx,
      total,
    );
  }

  void _resetPanelWidth(double total) {
    _panelWidth.value = _clampPanel(_panelDefaultWidth, total);
  }

  void _togglePanel() {
    final next = !_panelExpanded;
    final gen = ++_panelGen;
    setState(() {
      _panelExpanded = next;
      _keepSidebarOpen = next && _second != null;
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
      // 本地分析器页面，关掉 HTTP 磁盘缓存，减轻低磁盘机器写盘。
      cacheEnabled: false,
      // 页面还没提交时，WebView 底下露出 Flutter 的同色底，而不是系统白底。
      transparentBackground: true,
      underPageBackgroundColor: widget.light
          ? ShellTheme.lightBg
          : ShellTheme.darkBg,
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

  Future<void> _refreshAddresses() =>
      _addressRead ??= _readAddresses().whenComplete(() => _addressRead = null);

  Future<void> _readAddresses() async {
    var hostname = '';
    try {
      hostname = Platform.localHostname;
    } on OSError catch (error) {
      ConsoleLog.w('relay', '读取主机名失败', data: error);
    }
    try {
      final addresses = await RelayServer.lanAddresses();
      if (!mounted) return;
      setState(() {
        _lanAddresses = addresses;
        _hostname = hostname;
      });
    } catch (error) {
      ConsoleLog.w('relay', '读取电脑 IP 失败', data: error);
      if (mounted) _notify('读取电脑 IP 失败，请重试');
    }
  }

  int? get _port {
    final port = int.tryParse(_portController.text.trim());
    if (port == null || port < 1024 || port > 65535) return null;
    return port;
  }

  Future<List<String>> _prepareCollaborationReceiver() async {
    await _serverReady;
    if (!_listening) await _start();
    if (!_listening) throw StateError(_error ?? '连接服务尚未准备好，请重试');
    if (TranslationCollaboratorWindow.enabled) {
      return ['127.0.0.1:${_server!.port}'];
    }
    await _refreshAddresses();
    if (_lanAddresses.isEmpty) {
      throw StateError('未找到局域网地址，请连接网络后重试');
    }
    return _lanAddresses
        .map((address) => address.endpoint(_server!.port))
        .toList();
  }

  Future<void> _start() async {
    final port =
        _solo == ConsolePanel.translation || _solo == ConsolePanel.maintenance
        ? 0
        : _port;
    if (port == null) {
      setState(() => _error = '端口需在 1024–65535 之间');
      return;
    }
    await _serverReady;
    final server = _server;
    if (server == null) return;
    try {
      await server.start(port: port);
      ConsoleLog.i('relay', '开始监听', data: 'port=$port');
    } on SocketException catch (e) {
      ConsoleLog.e('relay', '监听启动失败', data: 'port=$port $e');
      setState(
        () => _error =
            '启动失败，端口 $port 可能已被占用，请换一个端口。（${e.osError?.message ?? e.message}）',
      );
      return;
    }
    // 分析器页面地址固定，开始 / 暂停 / 换端口都不会重新加载，已导入的日志保留。
    if (mounted) setState(() => _error = null);
    await _pushLiveState();
    await _refreshAddresses();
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
    _lastLogSessions = null;
    await _pushLiveDevices();
  }

  /// 日志回放也需要历史会话的型号。仅在会话信息变化时通知分析页。
  Future<void> _pushLiveDevices() async {
    final web = _webController;
    if (web == null) return;
    final payload = jsonEncode(_server?.logSessions ?? const []);
    if (payload == _lastLogSessions) return;
    try {
      await web.evaluateJavascript(
        source: 'window.liveDevices && window.liveDevices($payload)',
      );
      _lastLogSessions = payload;
    } catch (_) {}
  }

  Future<void> _toggleLogModel(String? model) async {
    try {
      await _webController?.evaluateJavascript(
        source:
            'window.toggleLogModel && window.toggleLogModel(${jsonEncode(model)})',
      );
    } catch (_) {
      if (mounted) _notify('暂时无法筛选设备型号，请稍后重试');
    }
  }

  /// 暂停监听：断开手机，已收到的日志仍留在页面里。
  Future<void> _pause() async {
    ConsoleLog.i('relay', '暂停监听');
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
      await _pushLiveDevices();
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

  /// 工作台「共享当前日志」：弹目标地址后按 peer 协议发送。
  Future<Map<String, Object?>> _shareFromViewer(List<dynamic> args) async {
    try {
      final fileName = args.isNotEmpty ? '${args[0]}' : 'shared.jsonl';
      final text = args.length > 1 ? '${args[1]}' : '';
      if (text.isEmpty) return {'ok': false, 'error': '没有可共享的内容'};
      if (!mounted) return {'canceled': true};
      final target = await showPeerTargetDialog(
        context,
        title: '共享当前日志',
        actionLabel: '开始共享',
        subtitle: '文件：$fileName，对方确认后开始接收。',
      );
      if (target == null) return {'canceled': true};
      final bytes = Uint8List.fromList(utf8.encode(text));
      await PeerShareClient.shareFile(
        target: target,
        fromName: Platform.localHostname,
        deviceName: '工作台',
        fileName: fileName,
        bytes: bytes,
      );
      return {'ok': true, 'target': target.display};
    } catch (e) {
      return {'ok': false, 'error': '$e'};
    }
  }

  /// 本机 AI API 读取工作台当前来源 / 筛选结果。
  Future<String?> _apiViewerLogs(String mode) async {
    final web = _webController;
    if (web == null) return null;
    try {
      final opened = await web.callAsyncJavaScript(
        functionBody:
            'if (!window.__exportApiLogs) return ""; return window.__exportApiLogs(mode);',
        arguments: {'mode': mode},
      );
      final value = opened?.value;
      return value is String ? value : null;
    } catch (_) {
      return null;
    }
  }

  late final _analyticsDocuments = AnalyticsDocumentStore(
    AppSupportPaths.file('analytics_document.json'),
  );

  Future<Map<String, Object?>> _handleAnalyticsDocument(
    List<dynamic> args,
  ) async {
    try {
      final request = args.first as Map;
      switch (request['action']) {
        case 'load':
          return {'document': await _analyticsDocuments.load()};
        case 'clear':
          await _analyticsDocuments.clear();
          return {'ok': true};
        case 'save':
          await _analyticsDocuments.save(request['document']);
          return {'ok': true};
        case 'import':
          final files = await FilePicker.pickFiles(
            type: FileType.custom,
            allowedExtensions: const ['xlsx'],
            dialogTitle: '导入项目埋点表',
          );
          if (files.isEmpty) return {'canceled': true};
          final selected = files.first;
          final path = selected.path;
          if (path == null) throw const FormatException('无法读取所选文件路径');
          final file = File(path);
          if (await file.length() > 16 * 1024 * 1024) {
            throw const FormatException('请选择不超过 16 MB 的 XLSX 文件');
          }
          final bytes = await file.readAsBytes();
          return {
            'name': selected.name,
            'files': await compute(extractAnalyticsWorkbook, bytes),
          };
        default:
          throw const FormatException('未知埋点文档操作');
      }
    } catch (error) {
      return {'error': '$error'};
    }
  }

  Future<void> _importFiles() async {
    final web = _webController;
    if (web == null) return;
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['jsonl', 'json', 'log', 'txt'],
      );
      const maxImportBytes = 64 * 1024 * 1024;
      for (final file in files) {
        final path = file.path;
        if (path == null) continue;
        final io = File(path);
        final size = await io.length();
        if (size > maxImportBytes) {
          _notify('已跳过 ${file.name}：超过 ${maxImportBytes ~/ (1024 * 1024)} MB');
          continue;
        }
        final text = await io.readAsString();
        await web.evaluateJavascript(
          source:
              'window.__loadText(${jsonEncode(file.name)}, ${jsonEncode(text)});',
        );
      }
      await _pullLogBytes();
      if (mounted) setState(() {});
    } catch (error) {
      ConsoleLog.e('viewer', '导入日志失败', data: error);
      _notify('导入日志失败：$error');
    }
  }

  Future<void> _openSettings() async {
    if (!mounted) return;
    await showConsoleSettingsDialog(
      context: context,
      accent: widget.accent,
      onAccentChanged: widget.onAccentChanged,
      openLogText: _openLogText,
      onNotify: _notify,
      onReplayConfigSaved: _reloadReplayConfigInWeb,
    );
    _reloadReplayConfigInWeb();
  }

  Future<void> _openReplaySettings({bool fromReplayWindow = false}) async {
    if (!mounted) return;
    if (fromReplayWindow) {
      // 设置弹窗在主窗口里，先把主窗口带到前面。
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
      if (!mounted) return;
    }
    await showReplaySettingsDialog(
      context: context,
      onNotify: _notify,
      onSaved: _reloadReplayConfigInWeb,
    );
    _reloadReplayConfigInWeb();
  }

  void _reloadReplayConfigInWeb() {
    unawaited(_replayWindow.reloadConfig());
    final web = _webController;
    if (web == null) return;
    unawaited(
      web
          .evaluateJavascript(
            source:
                'window.__facReloadReplayConfig&&window.__facReloadReplayConfig()',
          )
          .catchError((_) {}),
    );
  }

  Future<bool> _openReplayWindow(Object? draft) async {
    final port = _viewerPort ?? _server?.viewerPort;
    if (port == null) {
      _notify('分析器服务尚未就绪');
      return false;
    }
    try {
      await _replayWindow.open(port: port, draft: draft);
      return true;
    } catch (error) {
      _notify('打开接口调试窗口失败：$error');
      return false;
    }
  }

  /// 接口调试窗口里「使用同设备最新 Token」：日志都在日志页里，到那边查。
  Future<Object?> _latestTokenFromViewer(Object? query) async {
    final web = _webController;
    if (web == null) return null;
    try {
      final result = await web.callAsyncJavaScript(
        functionBody:
            'return window.__facLatestToken ? window.__facLatestToken(q) : null;',
        arguments: {'q': query},
      );
      return result?.value;
    } catch (_) {
      return null;
    }
  }

  void _notify(String message) {
    if (mounted) AppToast.show(context, message);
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
      useRootNavigator: true,
      builder: (dialogContext) => AlertDialog(
        title: const Text('收到本地日志共享请求', style: TextStyle(fontSize: 15)),
        content: Text(
          '来自：${offer.fromIp}'
          '${offer.deviceName.isNotEmpty ? '（${offer.deviceName}）' : ''}\n'
          '文件：${offer.fileName}（$sizeText）\n\n'
          '接受后将在独立的日志标签页中打开，不会混入当前实时日志。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('接受'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _onShareFileReceived(
    IncomingShareOffer offer,
    Uint8List bytes,
  ) async {
    final text = utf8.decode(bytes, allowMalformed: true);
    final label = offer.deviceName.isNotEmpty
        ? '共享 · ${offer.deviceName} · ${offer.fileName}'
        : '共享 · ${offer.fileName}';
    final entry = await _ReceivedLogIndex.save(
      bytes: bytes,
      fileName: offer.fileName,
      fromName: offer.fromName,
      deviceName: offer.deviceName,
      fromIp: offer.fromIp,
    );
    // 先落盘并返回，让协议层立刻回 share_ack；打开分析器放到后台，
    // 避免 WebView 解析卡住时阻塞二次共享。
    unawaited(_openReceivedShareLog(label, text, entry.fileName));
  }

  Future<void> _openReceivedShareLog(
    String label,
    String text,
    String fileName,
  ) async {
    try {
      await _openLogText(label, text).timeout(const Duration(seconds: 30));
      ConsoleLog.i('peer', '接收共享日志', data: fileName);
      _notify('已接收并打开共享日志：$fileName');
    } catch (error) {
      ConsoleLog.e('peer', '共享日志打开失败', data: error);
      _notify('共享日志已保存，打开失败，可从“已接收日志”重试：$error');
    }
  }

  Future<void> _receivedLogs() async {
    var entries = await _ReceivedLogIndex.list();
    if (!mounted) return;
    final selected = await showDialog<_ReceivedLogEntry>(
      context: context,
      builder: (c) {
        return StatefulBuilder(
          builder: (context, setLocal) {
            return AlertDialog(
              title: const Text('已接收日志'),
              content: SizedBox(
                width: 560,
                height: 400,
                child: entries.isEmpty
                    ? const Center(child: Text('暂无已接收日志'))
                    : ListView.separated(
                        itemCount: entries.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (_, i) {
                          final e = entries[i];
                          final size = e.bytes < 1024
                              ? '${e.bytes} B'
                              : e.bytes < 1024 * 1024
                              ? '${(e.bytes / 1024).toStringAsFixed(1)} KB'
                              : '${(e.bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
                          final from = [
                            if (e.fromName.isNotEmpty) e.fromName,
                            if (e.deviceName.isNotEmpty) e.deviceName,
                            if (e.fromIp.isNotEmpty) e.fromIp,
                          ].join(' · ');
                          return ListTile(
                            title: Text(
                              e.fileName,
                              style: const TextStyle(fontSize: 13),
                            ),
                            subtitle: Text(
                              [
                                size,
                                if (from.isNotEmpty) from,
                                e.receivedAt,
                              ].join(' · '),
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            onTap: () => Navigator.pop(c, e),
                            trailing: IconButton(
                              tooltip: '删除',
                              icon: const Icon(Icons.delete_outline, size: 18),
                              onPressed: () async {
                                await _ReceivedLogIndex.delete(e);
                                entries = await _ReceivedLogIndex.list();
                                setLocal(() {});
                              },
                            ),
                          );
                        },
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: const Text('关闭'),
                ),
              ],
            );
          },
        );
      },
    );
    if (selected == null) return;
    try {
      final text = await selected.file.readAsString();
      await _openLogText('共享 · ${selected.fileName}', text);
    } catch (error) {
      _notify('打开失败，文件仍保留：$error');
    }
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

  Future<void> _onMirrorStarted(ActiveInboundMirror mirror) async {
    final web = _webController;
    if (web == null) {
      ConsoleLog.w('mirror', '镜像已接入但分析器未就绪', data: mirror.mirrorId);
      _notify('实时镜像已接入，但分析器尚未就绪，后续日志到达后会再尝试显示');
      return;
    }
    try {
      final result = await web.callAsyncJavaScript(
        functionBody: 'window.__openMirrorTab(id, label); return true;',
        arguments: {'id': mirror.mirrorId, 'label': mirror.displayLabel},
      );
      if (result?.value != true || result?.error != null) {
        ConsoleLog.e('mirror', '无法打开镜像标签页', data: result?.error);
        _notify('无法打开镜像标签页，连接将保持，请稍后重试查看');
        return;
      }
      ConsoleLog.i('mirror', '实时镜像已建立', data: mirror.fromIp);
      _notify('实时镜像已建立（来自 ${mirror.fromIp}）');
    } catch (error) {
      ConsoleLog.e('mirror', '打开镜像标签失败', data: error);
      _notify('打开镜像标签失败：$error');
    }
  }

  Future<void> _onMirrorEntries(
    String mirrorId,
    String session,
    List<dynamic> entries,
  ) async {
    final web = _webController;
    if (web == null) throw StateError('镜像分析器尚未就绪');
    final mirror = _server?.inboundMirrors
        .where((m) => m.mirrorId == mirrorId)
        .firstOrNull;
    if (mirror == null) throw StateError('镜像已关闭');
    final result = await web.callAsyncJavaScript(
      functionBody:
          'if (!window.__ensureMirrorTab(id, label)) return false; return window.__appendMirrorEntries(id, session, entries);',
      arguments: {
        'id': mirrorId,
        'label': mirror.displayLabel,
        'session': session,
        'entries': entries,
      },
    );
    if (result?.value != true || result?.error != null) {
      throw StateError('镜像日志未写入分析器：${result?.error ?? "分析器未就绪"}');
    }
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
      _notify('请先开启连接服务，再开启实时镜像');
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
      history: server.mirrorHistory(),
    );
  }

  Future<void> _openLogText(String fileName, String text) async {
    final web = _webController;
    if (web == null) throw StateError('日志分析器尚未就绪');
    final opened = await web.callAsyncJavaScript(
      functionBody:
          'if (!window.__loadText) throw new Error("日志分析器未就绪"); await window.__loadText(name, text); return true;',
      arguments: {'name': fileName, 'text': text},
    );
    if (opened == null || opened.error != null || opened.value != true) {
      throw StateError('日志分析器打开失败：${opened?.error ?? "未完成"}');
    }
    if (mounted && _tab != ConsolePanel.logs) {
      _openLogs();
    }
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
      body: Column(
        children: [
          _buildTitleBar(),
          Expanded(
            child:
                AppFeatures.workspaceTools &&
                    TranslationCollaboratorWindow.enabled
                ? DartTranslationCollaborationPage(
                    prepareReceiver: _prepareCollaborationReceiver,
                    collaboration: _dartCollaboration,
                  )
                : _buildPages(),
          ),
        ],
      ),
    );
  }

  Widget _buildPages() {
    // 排版时保持每个功能页的元素身份稳定，独立窗口只挂载所选功能。
    final pages = <ConsolePanel, Widget>{
      ConsolePanel.logs: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final rail =
              _second != null &&
              (width < _viewerMinWidth + _panelMinWidth ||
                  constraints.maxHeight < 480) &&
              !_keepSidebarOpen &&
              _panelExpanded;
          return Row(
            children: [
              SingleChildScrollView(
                primary: false,
                child: SizedBox(
                  height: constraints.maxHeight.clamp(
                    rail || !_showExpanded ? 345.0 : 540.0,
                    double.infinity,
                  ),
                  child: rail
                      ? _buildCollapsed(
                          onExpand: () =>
                              setState(() => _keepSidebarOpen = true),
                        )
                      : _buildPanelShell(width),
                ),
              ),
              _PanelResizeHandle(
                enabled: !rail && _panelExpanded,
                onDrag: (details) => _resizePanel(details, width),
                onReset: () => _resetPanelWidth(width),
              ),
              Expanded(
                child: _viewerPort != null
                    ? _buildViewer()
                    : _buildPlaceholder(),
              ),
            ],
          );
        },
      ),
      if (AppFeatures.collaboration)
        ConsolePanel.translation: DartTranslationCollaborationPage(
          prepareReceiver: _prepareCollaborationReceiver,
          collaboration: _dartCollaboration,
        ),
      if (AppFeatures.workspaceTools) ...{
        ConsolePanel.maintenance: TranslationMaintenancePage(
          accent: widget.accent,
          collaboration: _dartCollaboration,
        ),
        ConsolePanel.packaging: PackagingPage(accent: widget.accent),
      },
      if (AppFeatures.deviceLog)
        ConsolePanel.device: DeviceLogPage(
          key: _deviceLogKey,
          accent: widget.accent,
          active: _visible(ConsolePanel.device),
        ),
      if (!AppFeatures.logsOnly)
        ConsolePanel.notes: ToolsPage(
          key: _toolsKey,
          active: _visible(ConsolePanel.notes),
          notes: (active) =>
              NotePage(key: _notesKey, active: active, onSend: _sendExcerpt),
        ),
      if (_reports case final reports?) ...{
        ConsolePanel.network: NetToolsPage(
          key: _netToolsKey,
          active: _visible(ConsolePanel.network),
          parseCurl: _parseNetworkCurl,
          reports: reports,
        ),
        ConsolePanel.protocols: ProtocolToolsPage(
          key: _protocolKey,
          book: reports.book,
        ),
      },
    };
    if (_solo != null) {
      // 网络工具复用日志分析器中的 cURL 解析器，仅此窗口需要后台加载它。
      if (_solo == ConsolePanel.network) {
        return IndexedStack(
          index: 0,
          children: [pages[_solo]!, pages[ConsolePanel.logs]!],
        );
      }
      return pages[_solo]!;
    }
    return PanelWorkspace(
      pages: {
        for (final tab in ConsolePanel.values)
          if (pages.containsKey(tab)) tab: pages[tab]!,
      },
      active: _tab,
      first: _first,
      second: _second,
      axis: _axis,
      onSelect: _openTab,
      onReplace: (current, next) =>
          setState(() => _select(next, replace: current)),
      onOpen: _openWindow,
      onClose: _closePane,
    );
  }

  Widget _pageTab(ConsolePanel tab, {VoidCallback? onPressed}) {
    Widget button([MenuController? menu]) => _titleNavTab(
      label: tab.label,
      selected: _tab == tab,
      onPressed: () {
        // 锚点自身的点击不会触发菜单的外部点击关闭逻辑。
        if (menu != null && menu.isOpen) menu.close();
        (onPressed ?? () => _openTab(tab))();
      },
    );
    if (_solo != null ||
        TranslationCollaboratorWindow.enabled ||
        AppFeatures.logsOnly) {
      return button();
    }
    final canSplit = _second == null && tab != _tab;
    return MenuAnchor(
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.vertical_split_outlined, size: 17),
          onPressed: canSplit
              ? () => _split(Axis.horizontal, withPanel: tab)
              : null,
          child: const Text('左右分屏'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.horizontal_split_outlined, size: 17),
          onPressed: canSplit
              ? () => _split(Axis.vertical, withPanel: tab)
              : null,
          child: const Text('上下分屏'),
        ),
        const Divider(height: 1),
        MenuItemButton(
          leadingIcon: const Icon(Icons.open_in_new, size: 17),
          onPressed: () => _openWindow(tab),
          child: const Text('独立窗口打开'),
        ),
      ],
      builder: (context, controller, child) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: (details) =>
            controller.open(position: details.localPosition),
        child: button(controller),
      ),
    );
  }

  Widget _titleNavTab({
    required String label,
    required bool selected,
    required VoidCallback onPressed,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final color = selected
        ? scheme.primary
        : scheme.onSurface.withValues(alpha: 0.42);
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: color,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        // 标签覆盖整行，避免桌面紧凑密度将文字上下的点击区缩掉。
        minimumSize: const Size(0, _titleBarHeight),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
        shape: const RoundedRectangleBorder(),
      ),
      child: Text(
        selected ? '● $label' : label,
        style: TextStyle(
          fontSize: 13,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          color: color,
        ),
      ),
    );
  }

  Widget _buildTitleBar() {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final isMac = Platform.isMacOS;
    final showWinButtons = Platform.isWindows || Platform.isLinux;
    // 窄窗口将页签独立成行，右侧工具和窗口控制按钮不再挤占导航空间。
    final compact =
        _solo == null &&
        !TranslationCollaboratorWindow.enabled &&
        !AppFeatures.logsOnly &&
        MediaQuery.sizeOf(context).width < (showWinButtons ? 1400 : 1320);
    final tabs = <Widget>[
      if (!TranslationCollaboratorWindow.enabled) ...[
        _pageTab(ConsolePanel.logs, onPressed: _openLogs),
        if (AppFeatures.deviceLog) _pageTab(ConsolePanel.device),
        if (AppFeatures.netTools) _pageTab(ConsolePanel.protocols),
        if (AppFeatures.workspaceTools) ...[
          ListenableBuilder(
            listenable: _dartCollaboration,
            builder: (context, child) => Badge(
              isLabelVisible: _dartCollaboration.pendingCount > 0,
              child: _pageTab(ConsolePanel.maintenance),
            ),
          ),
          _pageTab(ConsolePanel.packaging),
        ],
        if (AppFeatures.netTools) _pageTab(ConsolePanel.network),
      ],
      if (AppFeatures.collaboration && _translationNavVisible)
        _pageTab(ConsolePanel.translation, onPressed: _openTranslation),
      if (!TranslationCollaboratorWindow.enabled && !AppFeatures.logsOnly)
        _pageTab(ConsolePanel.notes),
      if (AppFeatures.collaboration &&
          _translationNavVisible &&
          _tab == ConsolePanel.translation &&
          !TranslationCollaboratorWindow.enabled)
        Tooltip(
          message: '翻译协作与日志共用监听端口；点击配置。关闭监听后无法接收新邀请。',
          child: TextButton.icon(
            onPressed: _openLogs,
            icon: const Icon(Icons.settings_ethernet, size: 14),
            label: Text(
              _server?.isRunning == true
                  ? '协作端口 ${_server!.port} · 配置'
                  : '协作未监听 · 配置',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ),
      if (TranslationCollaboratorWindow.enabled)
        TextButton.icon(
          onPressed: _server?.isRunning == true
              ? () => _copy('127.0.0.1:${_server!.port}')
              : null,
          icon: const Icon(Icons.copy, size: 14),
          label: Text(
            _server?.isRunning == true
                ? '协作者 · 127.0.0.1:${_server!.port}'
                : '协作者 · 启动中…',
            style: const TextStyle(fontSize: 12),
          ),
        )
      else if (_showCollaboratorTest)
        _titleNavTab(
          label: '协作者测试',
          selected: false,
          onPressed: () async {
            try {
              await TranslationCollaboratorWindow.open();
              _notify('协作者窗口已打开；复制其顶部地址，在本窗口“邀请协作”中输入');
            } catch (e) {
              _notify('打开协作者窗口失败：$e');
            }
          },
        ),
    ];
    final title = Container(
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
          Expanded(
            flex: 8,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!TranslationCollaboratorWindow.enabled &&
                      (_solo == null || _solo == ConsolePanel.logs)) ...[
                    _statusMenu(),
                    const SizedBox(width: 12),
                  ],
                  if (_solo case final panel?)
                    Text(
                      panel.label,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    )
                  else if (!compact)
                    ...tabs,
                ],
              ),
            ),
          ),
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
          if (_solo == null && !TranslationCollaboratorWindow.enabled) ...[
            if (!AppFeatures.logsOnly)
              PopupMenuButton<String>(
                tooltip: '分屏布局',
                popUpAnimationStyle: AnimationStyle.noAnimation,
                icon: Icon(
                  _second == null || _axis == Axis.horizontal
                      ? Icons.vertical_split_outlined
                      : Icons.horizontal_split_outlined,
                  size: 19,
                ),
                onSelected: (choice) {
                  switch (choice) {
                    case 'left':
                      _split(Axis.horizontal);
                    case 'top':
                      _split(Axis.vertical);
                    case 'swap':
                      setState(() {
                        final other = _second!;
                        _second = _first;
                        _first = other;
                      });
                    case 'close':
                      _closePane(_tab == _first ? _second! : _first);
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'left', child: Text('左右分屏')),
                  const PopupMenuItem(value: 'top', child: Text('上下分屏')),
                  if (_second != null) ...[
                    const PopupMenuItem(value: 'swap', child: Text('交换位置')),
                    const PopupMenuItem(value: 'close', child: Text('退出分屏')),
                  ],
                ],
              ),
            IconButton(
              tooltip: '独立窗口打开当前功能',
              icon: const Icon(Icons.open_in_new, size: 17),
              visualDensity: VisualDensity.compact,
              onPressed: () => _openWindow(_tab),
            ),
          ],
          if (!AppFeatures.logsOnly)
            PythonEnvironmentButton(environment: PythonEnvironment.shared),
          AppHelpButton(
            section: TranslationCollaboratorWindow.enabled
                ? ConsolePanel.translation.label
                : _tab.label,
          ),
          IconButton(
            tooltip: compact && _appVersionLabel != null
                ? '设置 · v$_appVersionLabel · ${DesktopBuildMetadata.buildTime}'
                : '设置',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 30),
            onPressed: _openSettings,
            icon: Icon(
              Icons.settings_outlined,
              size: 16,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          IconButton(
            tooltip: widget.light ? '切换深色' : '切换浅色',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 30),
            onPressed: _toggleShellTheme,
            icon: Icon(
              widget.light
                  ? Icons.dark_mode_outlined
                  : Icons.light_mode_outlined,
              size: 16,
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (_appVersionLabel != null && !compact)
            Padding(
              padding: EdgeInsets.only(
                left: 10,
                right: showWinButtons ? 8 : 14,
              ),
              child: Tooltip(
                message:
                    'App 版本 ${_appVersionLabel!} · 构建 ${DesktopBuildMetadata.buildTime}',
                child: Text(
                  'v${_appVersionLabel!} · ${DesktopBuildMetadata.buildTime}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            )
          else if (!showWinButtons)
            const SizedBox(width: 12),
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
    if (!compact) return title;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        title,
        Material(
          color: scheme.surface,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(children: tabs),
          ),
        ),
      ],
    );
  }

  Widget _buildPanelShell(double total) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: _panelWidth,
      builder: (context, _) {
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  ConsolePanel.logs.label,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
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
                  ListenableBuilder(
                    listenable: _portController,
                    builder: (context, _) => Row(
                      children: [
                        Expanded(
                          child: LanAddressButton(
                            addresses: _lanAddresses,
                            port: _addressPort,
                            onCopy: _copy,
                          ),
                        ),
                        IconButton(
                          tooltip: '刷新电脑 IP',
                          onPressed: _refreshAddresses,
                          icon: const Icon(Icons.refresh_rounded, size: 17),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 28,
                            height: 28,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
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
                            listening ? '关闭' : '开启',
                            style: const TextStyle(fontSize: 12.5),
                          ),
                        ),
                      ),
                    ],
                  ),
                  ListenableBuilder(
                    listenable: _portController,
                    builder: (context, _) {
                      if (_port != null) return const SizedBox.shrink();
                      return Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          '端口需在 1024–65535 之间',
                          style: TextStyle(color: scheme.error, fontSize: 11.5),
                        ),
                      );
                    },
                  ),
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
              if (_logModels.isNotEmpty)
                _card(
                  title: '设备型号',
                  children: [
                    Wrap(
                      spacing: 5,
                      runSpacing: 4,
                      children: [
                        _modelChip(null),
                        for (final model in _logModels) _modelChip(model),
                      ],
                    ),
                  ],
                ),
              _card(
                title: '连接服务',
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
                onPressed: canImport ? _receivedLogs : null,
                icon: const Icon(Icons.inbox_outlined, size: 18),
                label: const Text('已接收日志'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: canImport ? _showLocalApiHelp : null,
                icon: const Icon(Icons.hub_outlined, size: 18),
                label: const Text('本机 AI 接口'),
              ),
              const SizedBox(height: 6),
              Text(
                '导入与共享接收的日志各自单独打开，不和实时日志混在一起。本机 AI 可通过 HTTP 读取实时缓存。顶部设置可查看本应用控制台日志与主题色。',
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
      ..writeln('$appDisplayName 本机 AI HTTP API（仅 127.0.0.1）')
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

  Widget _buildCollapsed({VoidCallback? onExpand}) {
    final listening = _listening;
    final canImport = _viewerPort != null;
    return SizedBox(
      width: _railWidth,
      child: Column(
        children: [
          const SizedBox(height: 14),
          _iconBtn(
            tooltip: '展开侧栏',
            icon: Icons.keyboard_double_arrow_right_rounded,
            onPressed: onExpand ?? _togglePanel,
          ),
          const SizedBox(height: 9),
          _statusMenu(compact: true),
          const SizedBox(height: 1),
          _iconBtn(
            tooltip: listening ? '关闭连接服务' : '开启连接服务',
            icon: listening ? Icons.pause_rounded : Icons.play_arrow_rounded,
            onPressed: listening ? _pause : _start,
            filled: !listening,
          ),
          const Spacer(),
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
            tooltip: '已接收日志',
            icon: Icons.inbox_outlined,
            onPressed: canImport ? _receivedLogs : null,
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

  int? get _addressPort => _listening ? _server!.port : _port;

  Widget _statusMenu({bool compact = false}) => ListenableBuilder(
    listenable: _portController,
    builder: (context, child) => LanAddressMenu(
      addresses: _lanAddresses,
      hostname: _hostname,
      port: _addressPort,
      onCopy: _copy,
      onRefresh: _refreshAddresses,
      child: child!,
    ),
    child: compact
        ? Padding(
            padding: const EdgeInsets.all(7),
            child: _statusDot(_listening, _started),
          )
        : _statusPill(_listening, _started),
  );

  Widget _statusPill(bool listening, bool started) {
    final theme = Theme.of(context);
    final color = _statusColor(listening, started);
    final text = _statusText(listening, started);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: listening
            ? color.withValues(alpha: 0.14)
            : scheme.surfaceContainerHighest,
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
              color: listening ? color : scheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 3),
          Icon(
            Icons.expand_more_rounded,
            size: 15,
            color: listening ? color : scheme.onSurfaceVariant,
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
    if (listening) return ShellTheme.listening;
    if (started) return ShellTheme.paused;
    return Theme.of(context).colorScheme.onSurfaceVariant;
  }

  String _statusText(bool listening, bool started) {
    if (listening) {
      final devices = _server?.phoneCount ?? 0;
      return devices == 0 ? '日志服务已开启 · 等待连接' : '日志服务已开启 · $devices 台设备';
    }
    return '日志服务已关闭';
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
          : '开启连接服务后等待 App 连接。服务关闭时仍可导入和查看日志。',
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
                            ? ShellTheme.listening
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
                      m.deviceName.isNotEmpty
                          ? '镜像已连接 · ${m.deviceName}'
                          : '镜像已连接',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: ShellTheme.listening,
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

  Widget _modelChip(String? model) {
    final selected = model == null
        ? _selectedLogModels.isEmpty
        : _selectedLogModels.contains(model);
    return FilterChip(
      label: Text(model ?? '全部', overflow: TextOverflow.ellipsis, maxLines: 1),
      labelStyle: const TextStyle(fontSize: 12),
      tooltip: model ?? '查看所有型号的实时日志',
      selected: selected,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      onSelected: (_) => _toggleLogModel(model),
    );
  }

  /// 连接状态与在线设备列表。
  List<Widget> _buildConnectInfo(RelayServer server) {
    final theme = Theme.of(context);
    final listening = server.isRunning;
    final phones = server.phoneCount;
    return [
      Text(
        !listening
            ? '已暂停，点击「开始」后手机端需重连'
            : (phones > 0 ? '已连接设备：$phones 台' : '等待 App 连接…'),
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w600,
        ),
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

  Future<void> _checkViewerScript(InAppWebViewController controller) async {
    try {
      final ready = await controller.evaluateJavascript(
        source: "typeof window.liveSet === 'function'",
      );
      if (ready == true || ready == 'true') {
        ConsoleLog.i('viewer', '日志页面加载完成');
      } else {
        ConsoleLog.w('viewer', '日志页面脚本未就绪');
      }
    } on Exception catch (error) {
      // 页面在加载结束时可能已被关闭，检测失败不影响主题和监听状态同步。
      ConsoleLog.w('viewer', '无法检测日志页面脚本', data: error);
    }
  }

  Widget _buildViewer() {
    final port = _viewerPort!;
    final bg = widget.light ? ShellTheme.lightBg : ShellTheme.darkBg;
    final ready = _readyPort == port;
    return ColoredBox(
      color: bg,
      child: Opacity(
        opacity: ready ? 1 : 0,
        child: _wrapWindowsWheel(
          InAppWebView(
            key: ValueKey(port),
            webViewEnvironment: AppWebViewEnvironment.instance,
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
                source:
                    'window.__facHost = true; window.__facNetTools = ${AppFeatures.netTools};',
                injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
              ),
            ]),
            onWebViewCreated: (controller) {
              _webController = controller;
              AppToast.bindWebView(context, controller);
              _canGoBack = false;
              controller.addJavaScriptHandler(
                handlerName: 'analyticsDocument',
                callback: _handleAnalyticsDocument,
              );
              controller.addJavaScriptHandler(
                handlerName: 'facTheme',
                callback: (args) {
                  _applyWebTheme(args.isEmpty ? null : args.first);
                },
              );
              controller.addJavaScriptHandler(
                handlerName: 'facNote',
                callback: (args) async {
                  if (mounted && args.length == 1 && args.first is String) {
                    await captureNote(context, 'App 日志', args.first as String);
                  }
                },
              );
              controller.addJavaScriptHandler(
                handlerName: 'facSave',
                callback: _saveExport,
              );
              controller.addJavaScriptHandler(
                handlerName: 'facShare',
                callback: _shareFromViewer,
              );
              controller.addJavaScriptHandler(
                handlerName: 'facLogModels',
                callback: (args) {
                  if (!mounted ||
                      args.length != 2 ||
                      args[0] is! List ||
                      args[1] is! List) {
                    return;
                  }
                  setState(() {
                    _logModels = (args[0] as List).whereType<String>().toList();
                    _selectedLogModels = (args[1] as List)
                        .whereType<String>()
                        .toSet();
                  });
                },
              );
              // 页面点“清空”：连同中转的回放缓存一起清，否则下次监听会把旧日志放回来。
              controller.addJavaScriptHandler(
                handlerName: 'facClear',
                callback: (args) {
                  _server?.clearData();
                },
              );
              // 关闭镜像标签页时，同步向对端下发 mirror_stop 断开镜像连接。
              controller.addJavaScriptHandler(
                handlerName: 'facCloseMirror',
                callback: (args) {
                  final id = args.isNotEmpty ? '${args.first}' : '';
                  if (id.isNotEmpty) {
                    unawaited(_server?.stopInboundMirror(id));
                  }
                },
              );
              controller.addJavaScriptHandler(
                handlerName: 'facOpenReplaySettings',
                callback: (_) async {
                  await _openReplaySettings();
                  return true;
                },
              );
              if (AppFeatures.netTools) {
                controller.addJavaScriptHandler(
                  handlerName: 'facTraceHttp',
                  callback: (args) {
                    final draft = args.firstOrNull;
                    if (!mounted || draft is! Map) return false;
                    if (_solo == ConsolePanel.logs) {
                      unawaited(
                        showLogHttpTrace(
                          context,
                          draft,
                          _reports!.book,
                          _parseNetworkCurl,
                        ),
                      );
                      return true;
                    }
                    final tools = _netToolsKey.currentState;
                    if (tools == null) return false;
                    _openTab(ConsolePanel.network);
                    tools.openHttp(draft);
                    return true;
                  },
                );
              }
              controller.addJavaScriptHandler(
                handlerName: 'facOpenReplayWindow',
                callback: (args) =>
                    _openReplayWindow(args.isEmpty ? null : args.first),
              );
            },
            onUpdateVisitedHistory: (controller, url, isReload) {
              _syncBackState();
            },
            onLoadStop: (controller, url) async {
              if (!mounted || _viewerPort != port) return;
              unawaited(_checkViewerScript(controller));
              _syncBackState();
              // 页面（重新）加载后告诉它当前是否在监听，监听中才会连接。
              unawaited(_pushLiveState());
              unawaited(_pushAccentToWeb(widget.accent));
              // 网页缓存的主题可能来自上次运行，先与当前窗口同步再显示。
              await _pushThemeToWeb(widget.light);
              _markViewerReady(port, url);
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
  // 1) 滚轮事件直接交给页面的 __facWheel（页面侧会检测原生滚轮是否已生效，避免双倍滚动）。
  // 2) Ctrl+C/V/X/A 通过 Flutter 剪贴板与页面 __facEdit 桥接；Focus 只包住 WebView 子树，
  //    不影响外部端口输入框等 Flutter 控件。macOS 由 MainFlutterWindow.swift 原生处理。
  Widget _wrapWindowsWheel(Widget web) {
    if (defaultTargetPlatform != TargetPlatform.windows) return web;
    return WindowsWebInput(
      controller: () => _webController,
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
                'window.__facWheel&&window.__facWheel(${pos.dx},${pos.dy},${d.dx},${d.dy})',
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
      color: widget.light ? ShellTheme.lightBg : ShellTheme.darkBg,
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

class _ReceivedLogEntry {
  const _ReceivedLogEntry({
    required this.id,
    required this.storageName,
    required this.fileName,
    required this.fromName,
    required this.deviceName,
    required this.fromIp,
    required this.bytes,
    required this.receivedAt,
  });

  final String id;
  final String storageName;
  final String fileName;
  final String fromName;
  final String deviceName;
  final String fromIp;
  final int bytes;
  final String receivedAt;

  File get file =>
      File('${_RelayHomePageState._receivedLogsDir.path}/$storageName');

  Map<String, Object?> toJson() => {
    'id': id,
    'storageName': storageName,
    'fileName': fileName,
    'fromName': fromName,
    'deviceName': deviceName,
    'fromIp': fromIp,
    'bytes': bytes,
    'receivedAt': receivedAt,
  };

  static _ReceivedLogEntry? fromJson(Map<String, Object?> raw) {
    final storage = raw['storageName']?.toString() ?? '';
    if (storage.isEmpty) return null;
    return _ReceivedLogEntry(
      id: raw['id']?.toString() ?? storage,
      storageName: storage,
      fileName: raw['fileName']?.toString() ?? storage,
      fromName: raw['fromName']?.toString() ?? '',
      deviceName: raw['deviceName']?.toString() ?? '',
      fromIp: raw['fromIp']?.toString() ?? '',
      bytes: int.tryParse('${raw['bytes']}') ?? 0,
      receivedAt: raw['receivedAt']?.toString() ?? '',
    );
  }
}

class _ReceivedLogIndex {
  static File get _indexFile =>
      File('${_RelayHomePageState._receivedLogsDir.path}/index.json');

  static Future<List<_ReceivedLogEntry>> list() async {
    final dir = _RelayHomePageState._receivedLogsDir;
    if (!await dir.exists()) return const [];
    final indexed = <_ReceivedLogEntry>[];
    try {
      if (await _indexFile.exists()) {
        final raw = jsonDecode(await _indexFile.readAsString());
        if (raw is List) {
          for (final item in raw) {
            if (item is! Map) continue;
            final entry = _ReceivedLogEntry.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v)),
            );
            if (entry != null && await entry.file.exists()) indexed.add(entry);
          }
        }
      }
    } catch (_) {}
    final known = {for (final e in indexed) e.storageName};
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.endsWith('.jsonl')) continue;
      final name = entity.uri.pathSegments.last;
      if (known.contains(name)) continue;
      final stat = await entity.stat();
      indexed.add(
        _ReceivedLogEntry(
          id: name,
          storageName: name,
          fileName: name,
          fromName: '',
          deviceName: '',
          fromIp: '',
          bytes: stat.size,
          receivedAt: stat.modified.toLocal().toIso8601String(),
        ),
      );
    }
    indexed.sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
    return indexed;
  }

  static Future<_ReceivedLogEntry> save({
    required List<int> bytes,
    required String fileName,
    required String fromName,
    required String deviceName,
    required String fromIp,
  }) async {
    final dir = _RelayHomePageState._receivedLogsDir;
    await dir.create(recursive: true);
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    final storageName = '$id.jsonl';
    final file = File('${dir.path}/$storageName');
    await file.writeAsBytes(bytes, flush: true);
    final entry = _ReceivedLogEntry(
      id: id,
      storageName: storageName,
      fileName: fileName.trim().isEmpty ? storageName : fileName.trim(),
      fromName: fromName,
      deviceName: deviceName,
      fromIp: fromIp,
      bytes: bytes.length,
      receivedAt: DateTime.now().toIso8601String(),
    );
    final existing = [
      for (final e in await list())
        if (e.storageName != storageName && e.id != id) e,
    ];
    final next = [entry, ...existing];
    await _indexFile.writeAsString(
      jsonEncode([for (final e in next) e.toJson()]),
      flush: true,
    );
    return entry;
  }

  static Future<void> delete(_ReceivedLogEntry entry) async {
    try {
      if (await entry.file.exists()) await entry.file.delete();
    } catch (_) {}
    final next = [
      for (final e in await list())
        if (e.id != entry.id && e.storageName != entry.storageName) e.toJson(),
    ];
    await _RelayHomePageState._receivedLogsDir.create(recursive: true);
    await _indexFile.writeAsString(jsonEncode(next), flush: true);
  }
}
