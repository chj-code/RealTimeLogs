import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_support_paths.dart';
import '../relay/peer_client.dart';
import '../relay/relay_server.dart';
import 'shell_theme.dart';
import 'device_preferences_dialog.dart';

/// 弹出输入对方 FlutterAppConsole 地址的弹窗（支持仅填 IP，默认端口 8787）。
Future<PeerTarget?> showPeerTargetDialog(
  BuildContext context, {
  required String title,
  required String actionLabel,
  String? subtitle,
}) {
  return showDialog<PeerTarget>(
    context: context,
    barrierColor: Colors.black26,
    builder: (_) => _PeerTargetDialog(
      title: title,
      actionLabel: actionLabel,
      subtitle: subtitle,
    ),
  );
}

class _PeerTargetDialog extends StatefulWidget {
  const _PeerTargetDialog({
    required this.title,
    required this.actionLabel,
    this.subtitle,
  });

  final String title;
  final String actionLabel;
  final String? subtitle;

  @override
  State<_PeerTargetDialog> createState() => _PeerTargetDialogState();
}

class _PeerTargetDialogState extends State<_PeerTargetDialog> {
  late final TextEditingController _hostController;
  late final TextEditingController _portController;
  String? _error;

  @override
  void initState() {
    super.initState();
    final saved = PeerTargetStore.load().trim();
    String host = saved;
    String port = '8787';
    final colon = saved.lastIndexOf(':');
    if (colon > 0) {
      final p = int.tryParse(saved.substring(colon + 1));
      if (p != null && p >= 1024 && p <= 65535) {
        host = saved.substring(0, colon).trim();
        port = '$p';
      }
    }
    _hostController = TextEditingController(text: host);
    _portController = TextEditingController(text: port);
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    super.dispose();
  }

  void _submit() {
    final hostText = _hostController.text.trim();
    final portText = _portController.text.trim();
    // 兼容用户在 IP 框里直接粘贴 `IP:端口`
    PeerTarget? target;
    if (hostText.contains(':')) {
      target = PeerTarget.tryParse(hostText);
    } else {
      final port = int.tryParse(portText);
      if (port == null || port < 1024 || port > 65535) {
        setState(() => _error = '端口需为 1024 ~ 65535 之间的数字');
        return;
      }
      target = PeerTarget.tryParse('$hostText:$port');
    }
    if (target == null) {
      setState(() => _error = '请输入正确的对方 IP（如 192.168.1.88）');
      return;
    }
    PeerTargetStore.save(target.display);
    Navigator.of(context).pop(target);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.title, style: const TextStyle(fontSize: 15)),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.subtitle != null) ...[
              Text(
                widget.subtitle!,
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurface.withValues(alpha: 0.7),
                ),
              ),
              const SizedBox(height: 10),
            ],
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    controller: _hostController,
                    autofocus: true,
                    onSubmitted: (_) => _submit(),
                    onChanged: (_) {
                      if (_error != null) setState(() => _error = null);
                    },
                    decoration: const InputDecoration(
                      labelText: '对方电脑 IP',
                      hintText: '例如 192.168.1.88',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 100,
                  child: TextField(
                    controller: _portController,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(5),
                    ],
                    onSubmitted: (_) => _submit(),
                    onChanged: (_) {
                      if (_error != null) setState(() => _error = null);
                    },
                    decoration: const InputDecoration(
                      labelText: '端口',
                      hintText: '8787',
                    ),
                  ),
                ),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 6),
              Text(
                _error!,
                style: TextStyle(fontSize: 12, color: scheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: Text(widget.actionLabel)),
      ],
    );
  }
}

/// 分别记住「本地日志下载」与「截屏」上次选择的保存目录。
class SaveDirStore {
  static File get _file => AppSupportPaths.file('save_dirs.json');

  static String get _homeDir =>
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';

  static String get defaultDownloadsDir {
    final home = _homeDir;
    if (home.isEmpty) return Directory.current.path;
    return '$home${Platform.pathSeparator}Downloads';
  }

  static String get defaultDesktopDir {
    final home = _homeDir;
    if (home.isEmpty) return Directory.current.path;
    return '$home${Platform.pathSeparator}Desktop';
  }

  static Map<String, String> _readAll() {
    try {
      final raw = jsonDecode(_file.readAsStringSync());
      if (raw is Map) {
        return {for (final e in raw.entries) '${e.key}': '${e.value}'};
      }
    } catch (_) {}
    return {};
  }

  static void _writeAll(Map<String, String> map) {
    try {
      final f = _file;
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(jsonEncode(map), flush: true);
    } catch (_) {}
  }

  static bool _dirExists(String path) {
    try {
      return path.isNotEmpty && Directory(path).existsSync();
    } catch (_) {
      return false;
    }
  }

  static String loadLogDir() {
    final saved = _readAll()['logDir'];
    if (saved != null && _dirExists(saved)) {
      return saved;
    }
    return defaultDownloadsDir;
  }

  static void saveLogDir(String dir) {
    final map = _readAll();
    map['logDir'] = dir;
    _writeAll(map);
  }

  static String loadScreenshotDir() {
    final saved = _readAll()['screenshotDir'];
    if (saved != null && _dirExists(saved)) {
      return saved;
    }
    return defaultDesktopDir;
  }

  static void saveScreenshotDir(String dir) {
    final map = _readAll();
    map['screenshotDir'] = dir;
    _writeAll(map);
  }

  static const Size defaultScreenshotPreviewSize = Size(560, 400);

  static Size loadScreenshotPreviewSize() {
    final map = _readAll();
    final w =
        double.tryParse(map['screenshotPreviewW'] ?? '') ??
        defaultScreenshotPreviewSize.width;
    final h =
        double.tryParse(map['screenshotPreviewH'] ?? '') ??
        defaultScreenshotPreviewSize.height;
    return Size(w.clamp(360, 1600), h.clamp(220, 1000));
  }

  static void saveScreenshotPreviewSize(Size size) {
    final map = _readAll();
    map['screenshotPreviewW'] = size.width.round().toString();
    map['screenshotPreviewH'] = size.height.round().toString();
    _writeAll(map);
  }
}

/// 截屏预览区尺寸变化时通知外层对话框同步宽度。
class _PreviewExtentNotification extends Notification {
  _PreviewExtentNotification(this.width);
  final double width;
}

/// 侧栏设备列表：在线设备可操作；断联设备仅保留信息，便于回看本轮已推送日志。
class OnlineDevicesSection extends StatelessWidget {
  const OnlineDevicesSection({
    super.key,
    required this.server,
    required this.onNotify,
    this.onOpenLog,
  });

  final RelayServer server;
  final void Function(String message) onNotify;
  final Future<void> Function(String fileName, String text)? onOpenLog;

  @override
  Widget build(BuildContext context) {
    final online = server.devices;
    final offline = server.disconnectedDevices;
    if (online.isEmpty && offline.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (online.isNotEmpty) ...[
          const SizedBox(height: 8),
          for (final device in online)
            _DeviceCard(
              device: device,
              server: server,
              onNotify: onNotify,
              onOpenLog: onOpenLog,
            ),
        ],
        if (offline.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(
            '已断联（${offline.length}）',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface.withValues(alpha: 0.7),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '仍可在右侧查看其本轮已推送的日志；远程功能已隐藏。可点 × 从列表移除。',
            style: TextStyle(
              fontSize: 11,
              color: scheme.onSurface.withValues(alpha: 0.55),
            ),
          ),
          const SizedBox(height: 6),
          for (final device in offline)
            _DeviceCard(
              device: device,
              server: server,
              onNotify: onNotify,
              onOpenLog: onOpenLog,
            ),
        ],
      ],
    );
  }
}

class _DeviceCard extends StatefulWidget {
  const _DeviceCard({
    required this.device,
    required this.server,
    required this.onNotify,
    this.onOpenLog,
  });

  final ConnectedDevice device;
  final RelayServer server;
  final void Function(String message) onNotify;
  final Future<void> Function(String fileName, String text)? onOpenLog;

  @override
  State<_DeviceCard> createState() => _DeviceCardState();
}

class _DeviceCardState extends State<_DeviceCard> {
  bool _capturing = false;
  bool _switchingTheme = false;
  bool _switchingLocale = false;

  Future<void> _openLogs() async {
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black26,
      builder: (_) => _DeviceLogsDialog(
        server: widget.server,
        device: widget.device,
        onNotify: widget.onNotify,
        onOpenLog: widget.onOpenLog,
      ),
    );
  }

  Future<void> _openPreferences() async {
    if (!widget.device.preferencesSupported) {
      widget.onNotify('当前 App 不支持 App键值，请更新 App 后重连');
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => DevicePreferencesDialog(
        server: widget.server,
        device: widget.device,
        onNotify: widget.onNotify,
      ),
    );
  }

  Future<void> _capture() async {
    if (_capturing) return;
    setState(() => _capturing = true);
    try {
      final shot = await widget.server.captureDeviceScreen(
        widget.device.connectionId,
      );
      if (!mounted) return;
      final defaultName = _screenshotFileName(widget.device, shot.capturedAt);
      final previewSize = SaveDirStore.loadScreenshotPreviewSize();
      final savedPath = await showDialog<String>(
        context: context,
        barrierColor: Colors.black26,
        barrierDismissible: false,
        builder: (_) => _SavePreviewDialog(
          title: '截屏预览 · ${widget.device.displayName}',
          fileName: defaultName,
          initialDir: SaveDirStore.loadScreenshotDir(),
          bytes: shot.bytes,
          onDirSelected: SaveDirStore.saveScreenshotDir,
          initialContentWidth: previewSize.width,
          preview: _ZoomableScreenshotPreview(bytes: shot.bytes),
        ),
      );
      if (savedPath != null && mounted) {
        widget.onNotify('截图已保存：$savedPath');
      }
    } catch (error) {
      if (mounted) widget.onNotify(_commandErrorText('截屏失败', error));
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  Future<void> _toggleTheme() async {
    if (_switchingTheme) return;
    setState(() => _switchingTheme = true);
    try {
      await widget.server.sendDebugCommand(
        widget.device.connectionId,
        'toggle_theme',
      );
      // 成功后由 debugState 回写刷新按钮文案，不弹成功提示。
    } catch (error) {
      if (mounted) widget.onNotify(_commandErrorText('切换主题失败', error));
    } finally {
      if (mounted) setState(() => _switchingTheme = false);
    }
  }

  Future<void> _toggleLocale() async {
    if (_switchingLocale) return;
    setState(() => _switchingLocale = true);
    try {
      await widget.server.sendDebugCommand(
        widget.device.connectionId,
        'toggle_locale',
      );
      // 成功后由 debugState 回写刷新按钮文案，不弹成功提示。
    } catch (error) {
      if (mounted) widget.onNotify(_commandErrorText('切换语言失败', error));
    } finally {
      if (mounted) setState(() => _switchingLocale = false);
    }
  }

  Future<void> _openDebugPanel() async {
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black26,
      builder: (_) => _DeviceDebugDialog(
        server: widget.server,
        device: widget.device,
        onNotify: widget.onNotify,
      ),
    );
  }

  Future<void> _openShortcutPanel() async {
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black26,
      builder: (_) => _DeviceShortcutDialog(
        server: widget.server,
        device: widget.device,
        onNotify: widget.onNotify,
      ),
    );
  }

  Future<void> _disconnect() async {
    await widget.server.disconnectDevice(widget.device.connectionId);
    if (mounted) {
      widget.onNotify('已主动断开：${widget.device.displayName}');
    }
  }

  void _removeDisconnected() {
    final key = widget.device.identityKey;
    if (key.isEmpty) return;
    final ok = widget.server.removeDisconnectedDevice(key);
    if (ok && mounted) {
      widget.onNotify('已从断联列表移除：${widget.device.displayName}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final d = widget.device;
    final online = d.online;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(
          alpha: online ? 0.45 : 0.28,
        ),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: online ? 0.6 : 0.4),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (online) ...[
                Container(
                  width: 8,
                  height: 8,
                  margin: const EdgeInsets.only(right: 8),
                  decoration: const BoxDecoration(
                    color: ShellTheme.listening,
                    shape: BoxShape.circle,
                  ),
                ),
              ] else ...[
                Icon(
                  Icons.smartphone_outlined,
                  size: 16,
                  color: scheme.onSurface.withValues(alpha: 0.55),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  d.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: online
                        ? null
                        : scheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
              ),
              if (!online) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '已断联',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: scheme.onSurface.withValues(alpha: 0.65),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '从列表移除',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 26,
                    minHeight: 26,
                  ),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 16,
                    color: scheme.onSurface.withValues(alpha: 0.7),
                  ),
                  onPressed: _removeDisconnected,
                ),
              ] else
                IconButton(
                  tooltip: '断开该设备',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 26,
                    minHeight: 26,
                  ),
                  icon: Icon(Icons.link_off, size: 16, color: scheme.onSurface),
                  onPressed: _disconnect,
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            'IP：${d.ip}',
            style: TextStyle(
              fontSize: 11.5,
              color: scheme.onSurface.withValues(alpha: 0.65),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            [
              d.appVersion.isEmpty ? '版本未提供' : 'v${d.appVersion}',
              if (d.appBuild.isNotEmpty) d.appBuild,
              if (d.env.isNotEmpty) d.env,
            ].join(' · '),
            style: TextStyle(
              fontSize: 11.5,
              color: scheme.onSurface.withValues(alpha: 0.65),
            ),
          ),
          const SizedBox(height: 2),
          SelectableText(
            '构建标识：${d.buildId.isEmpty ? '未提供' : d.buildId}',
            style: TextStyle(
              fontSize: 11.5,
              color: scheme.onSurface.withValues(alpha: 0.65),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '连接时间：${_formatConnectedAt(d.connectedAt)}',
            style: TextStyle(
              fontSize: 11.5,
              color: scheme.onSurface.withValues(alpha: 0.65),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 2),
          SelectableText(
            '登录账号：${d.loginAccount == null ? '未提供' : d.loginAccount!.isEmpty ? '未登录' : d.loginAccount}',
            style: TextStyle(
              fontSize: 11.5,
              color: scheme.onSurface.withValues(alpha: 0.65),
            ),
          ),
          if (!online) ...[
            const SizedBox(height: 2),
            Text(
              '断联时间：${_formatConnectedAt(d.disconnectedAt ?? d.connectedAt)}',
              style: TextStyle(
                fontSize: 11.5,
                color: scheme.onSurface.withValues(alpha: 0.65),
              ),
            ),
          ],
          if (online) ...[
            const SizedBox(height: 10),
            // 一行最多两个操作按钮；UI 调试控制单独占最后一行。
            Row(
              children: [
                Expanded(
                  child: _actionButton(label: '本地日志', onPressed: _openLogs),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _actionButton(label: 'App键值', onPressed: _openPreferences),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _actionButton(
                    label: '截屏',
                    loading: _capturing,
                    onPressed: _capturing ? null : _capture,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Tooltip(
                    message: d.debugControlSupported
                        ? '打开 App 内快捷调试页'
                        : '仅 Debug 构建的设备支持快捷页跳转',
                    child: _actionButton(
                      label: 'App 快捷页',
                      onPressed: d.debugControlSupported
                          ? _openShortcutPanel
                          : null,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _actionButton(
                    label: _themeLabel(d.debugState['themeMode']),
                    loading: _switchingTheme,
                    onPressed: _switchingTheme ? null : _toggleTheme,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _actionButton(
                    label: _localeLabel(d.debugState['locale']),
                    loading: _switchingLocale,
                    onPressed: _switchingLocale ? null : _toggleLocale,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Tooltip(
              message: d.debugControlSupported
                  ? '打开远程 UI 调试控制面板'
                  : '仅 Debug 构建的设备支持远程 UI 调试',
              child: _actionButton(
                label: 'UI 调试控制',
                onPressed: d.debugControlSupported ? _openDebugPanel : null,
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _themeLabel(Object? mode) {
    if (mode == 'dark') return '切换浅色';
    if (mode == 'light') return '切换深色';
    return '切换主题';
  }

  String _localeLabel(Object? locale) {
    if (locale == 'zh') return '切换英文';
    if (locale == 'en') return '切换中文';
    return '切换语言';
  }

  Widget _actionButton({
    required String label,
    required VoidCallback? onPressed,
    bool loading = false,
  }) {
    return SizedBox(
      width: double.infinity,
      height: 34,
      child: FilledButton.tonal(
        style: FilledButton.styleFrom(
          minimumSize: const Size(double.infinity, 34),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          textStyle: const TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
          ),
        ),
        onPressed: loading ? null : onPressed,
        child: loading
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }
}

String _commandErrorText(String prefix, Object error) {
  final raw = '$error';
  if (raw.contains('等待设备响应超时') || raw.contains('TimeoutException')) {
    return '$prefix：超时（5 秒）';
  }
  final tidy = raw
      .replaceFirst(RegExp(r'^Bad state:\s*'), '')
      .replaceFirst(RegExp(r'^Exception:\s*'), '')
      .replaceFirst(RegExp(r'^TimeoutException:\s*'), '');
  return '$prefix：$tidy';
}

class _DeviceLogsDialog extends StatefulWidget {
  const _DeviceLogsDialog({
    required this.server,
    required this.device,
    required this.onNotify,
    this.onOpenLog,
  });

  final RelayServer server;
  final ConnectedDevice device;
  final void Function(String message) onNotify;
  final Future<void> Function(String fileName, String text)? onOpenLog;

  @override
  State<_DeviceLogsDialog> createState() => _DeviceLogsDialogState();
}

class _DeviceLogsDialogState extends State<_DeviceLogsDialog> {
  List<RemoteLogFile>? _files;
  String? _error;
  bool _loading = true;
  String? _busyFile;
  String? _busyAction;
  String? _successBanner;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.server.listDeviceFiles(
        widget.device.connectionId,
      );
      if (!mounted) return;
      setState(() {
        _files = list;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  Future<void> _openInViewer(RemoteLogFile file) async {
    if (_busyFile != null || widget.onOpenLog == null) return;
    setState(() {
      _busyFile = file.name;
      _busyAction = 'open';
    });
    try {
      final bytes = await widget.server.downloadDeviceFile(
        widget.device.connectionId,
        file.name,
      );
      if (!mounted) return;
      final text = utf8.decode(bytes, allowMalformed: true);
      await widget.onOpenLog!(file.name, text);
      if (!mounted) return;
      widget.onNotify('已在日志分析器中打开：${file.name}');
      Navigator.of(context).pop();
    } catch (error) {
      if (mounted) widget.onNotify('打开失败：$error');
    } finally {
      _busyFile = null;
      _busyAction = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _shareToPeer(RemoteLogFile file) async {
    if (_busyFile != null) return;
    // 先占住 busy，避免目标地址弹窗期间重复点「共享」叠多个传输。
    setState(() {
      _busyFile = file.name;
      _busyAction = 'share';
    });
    try {
      final target = await showPeerTargetDialog(
        context,
        title: '共享本地日志',
        actionLabel: '开始共享',
        subtitle: '文件：${file.name}（${_formatBytes(file.bytes)}），对方确认后开始接收。',
      );
      if (target == null || !mounted) return;
      final bytes = await widget.server.downloadDeviceFile(
        widget.device.connectionId,
        file.name,
      );
      if (!mounted) return;
      await PeerShareClient.shareFile(
        target: target,
        fromName: Platform.localHostname,
        deviceName: widget.device.displayName,
        fileName: file.name,
        bytes: bytes,
      );
      if (!mounted) return;
      setState(() => _successBanner = '已共享 ${file.name} 至 ${target.display}');
      widget.onNotify('日志已共享给 ${target.display}');
    } catch (error) {
      if (mounted) widget.onNotify('共享失败：$error');
    } finally {
      _busyFile = null;
      _busyAction = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _download(RemoteLogFile file) async {
    if (_busyFile != null) return;
    setState(() {
      _busyFile = file.name;
      _busyAction = 'download';
    });
    try {
      final bytes = await widget.server.downloadDeviceFile(
        widget.device.connectionId,
        file.name,
      );
      if (!mounted) return;
      final previewText = _buildLogPreview(bytes);
      final savedPath = await showDialog<String>(
        context: context,
        barrierColor: Colors.black26,
        barrierDismissible: false,
        builder: (_) => _SavePreviewDialog(
          title: '下载本地日志（${_sanitizeFileName(file.name, fallback: 'device.log')}）',
          fileName: _sanitizeFileName(file.name, fallback: 'device.log'),
          initialDir: SaveDirStore.loadLogDir(),
          bytes: bytes,
          onDirSelected: SaveDirStore.saveLogDir,
          preview: Container(
            width: double.infinity,
            height: 220,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Theme.of(
                context,
              ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(8),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                previewText,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
              ),
            ),
          ),
        ),
      );
      if (savedPath != null && mounted) {
        setState(() => _successBanner = '下载成功：$savedPath');
        widget.onNotify('下载成功，已保存至：$savedPath');
      }
    } catch (error) {
      if (mounted) widget.onNotify('下载失败：$error');
    } finally {
      _busyFile = null;
      _busyAction = null;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Row(
        children: [
          Expanded(
            child: Text(
              '本地日志 · ${widget.device.displayName}',
              style: const TextStyle(fontSize: 15),
            ),
          ),
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh, size: 18),
            onPressed: _loading ? null : _refresh,
          ),
        ],
      ),
      content: SizedBox(
        width: 720,
        height: 420,
        child: Column(
          children: [
            if (_successBanner != null)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFF3DDC97).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.check_circle_outline,
                      size: 16,
                      color: Color(0xFF3DDC97),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _successBanner!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF3DDC97),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(child: _buildBody()),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(child: Text('读取失败：$_error'));
    }
    final files = _files ?? const [];
    if (files.isEmpty) {
      return const Center(child: Text('设备内暂无本地日志文件'));
    }
    return ListView.separated(
      itemCount: files.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final f = files[index];
        final opening = _busyFile == f.name && _busyAction == 'open';
        final downloading = _busyFile == f.name && _busyAction == 'download';
        final sharing = _busyFile == f.name && _busyAction == 'share';
        final start = _logFileStartFromName(f.name);
        final end = f.modified;
        final timeLine = _formatLogFileTimeRange(start, end);
        final muted = Theme.of(context).colorScheme.onSurface.withValues(
          alpha: 0.55,
        );
        final btnStyle = FilledButton.styleFrom(
          minimumSize: const Size(0, 30),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        );
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        style: const TextStyle(fontSize: 13, height: 1.3),
                        children: [
                          TextSpan(
                            text:
                                '${f.name}${f.isCurrent ? '（本次运行）' : ''}',
                          ),
                          TextSpan(
                            text: '  ${_formatBytes(f.bytes)}',
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                        ],
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (timeLine != null) ...[
                      const SizedBox(height: 3),
                      Text(
                        timeLine,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontFamily: 'Menlo',
                          height: 1.35,
                          color: muted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (widget.onOpenLog != null) ...[
                FilledButton(
                  style: btnStyle,
                  onPressed: _busyFile != null ? null : () => _openInViewer(f),
                  child: Text(opening ? '打开中…' : '直接打开'),
                ),
                const SizedBox(width: 6),
              ],
              FilledButton.tonal(
                style: btnStyle,
                onPressed: _busyFile != null ? null : () => _shareToPeer(f),
                child: Text(sharing ? '共享中…' : '共享'),
              ),
              const SizedBox(width: 6),
              FilledButton.tonal(
                style: btnStyle,
                onPressed: _busyFile != null ? null : () => _download(f),
                child: Text(downloading ? '下载中…' : '下载'),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 通用保存预览弹窗：展示预览内容，允许选择保存目录（默认上次目录），点击「保存」即落盘。
class _SavePreviewDialog extends StatefulWidget {
  const _SavePreviewDialog({
    required this.title,
    required this.fileName,
    required this.initialDir,
    required this.bytes,
    required this.onDirSelected,
    required this.preview,
    this.initialContentWidth = 520,
  });

  final String title;
  final String fileName;
  final String initialDir;
  final Uint8List bytes;
  final void Function(String dir) onDirSelected;
  final Widget preview;
  final double initialContentWidth;

  @override
  State<_SavePreviewDialog> createState() => _SavePreviewDialogState();
}

class _SavePreviewDialogState extends State<_SavePreviewDialog> {
  late String _dir = widget.initialDir;
  late double _contentWidth = widget.initialContentWidth;
  late final TextEditingController _nameController = TextEditingController(
    text: widget.fileName,
  );
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _pickDir() async {
    try {
      final uri = await FilePicker.pickDirectory(
        dialogTitle: '选择保存位置',
        initialDirectory: SaveDirStore._dirExists(_dir) ? _dir : null,
      );
      if (uri == null || !mounted) return;
      final chosen = uri.scheme == 'file' ? uri.toFilePath() : uri.toString();
      if (chosen.isEmpty) return;
      setState(() {
        _dir = chosen;
        _error = null;
      });
    } catch (error) {
      if (mounted) setState(() => _error = '选择目录失败：$error');
    }
  }

  Future<void> _save() async {
    if (_nameController.text.trim().isEmpty) {
      setState(() => _error = '文件名不能为空');
      return;
    }
    final name = _sanitizeFileName(_nameController.text.trim(), fallback: '');
    if (name.isEmpty) {
      setState(() => _error = '文件名无效');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final dir = Directory(_dir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final sep = Platform.pathSeparator;
      final path = _dir.endsWith(sep) ? '$_dir$name' : '$_dir$sep$name';
      await File(path).writeAsBytes(widget.bytes, flush: true);
      widget.onDirSelected(_dir);
      if (mounted) Navigator.of(context).pop(path);
    } on FileSystemException {
      // macOS 沙盒未对默认目录（如桌面）授予直接写权限时，自动拉起系统保存面板完成授权写入。
      try {
        final uri = await FilePicker.saveFile(
          dialogTitle: '选择保存位置',
          fileName: name,
          initialDirectory: SaveDirStore._dirExists(_dir) ? _dir : null,
          bytes: widget.bytes,
        );
        if (uri == null) {
          if (mounted) setState(() => _saving = false);
          return;
        }
        final savedPath = uri.scheme == 'file'
            ? uri.toFilePath()
            : uri.toString();
        final parent = File(savedPath).parent.path;
        if (parent.isNotEmpty) widget.onDirSelected(parent);
        if (mounted) Navigator.of(context).pop(savedPath);
      } catch (error) {
        if (mounted) {
          setState(() {
            _saving = false;
            _error = '保存失败：$error';
          });
        }
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '保存失败：$error';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final maxW = MediaQuery.sizeOf(context).width * 0.92;
    final width = _contentWidth.clamp(360.0, maxW);
    return AlertDialog(
      title: Text(widget.title, style: const TextStyle(fontSize: 15)),
      content: NotificationListener<_PreviewExtentNotification>(
        onNotification: (n) {
          final next = n.width.clamp(360.0, maxW);
          if ((next - _contentWidth).abs() > 0.5) {
            setState(() => _contentWidth = next);
          }
          return true;
        },
        child: SizedBox(
          width: width,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              // 给标题和底部按钮留白，避免 Column 贴边溢出。
              maxHeight: MediaQuery.sizeOf(context).height * 0.78,
            ),
            // 不显示滚动条，避免挡住截图预览右下角缩放手柄。
            child: ScrollConfiguration(
              behavior: const _NoScrollbarBehavior(),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(child: widget.preview),
                    const SizedBox(height: 12),
                    Text(
                      '文件大小：${_formatBytes(widget.bytes.length)}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _nameController,
                      decoration: const InputDecoration(
                        labelText: '文件名',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      style: const TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '保存位置：$_dir',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                          ),
                          onPressed: _saving ? null : _pickDir,
                          child: const Text('选择位置'),
                        ),
                      ],
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _error!,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size(64, 34),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          ),
          onPressed: _saving ? null : _save,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    );
  }
}

String _buildLogPreview(Uint8List bytes) {
  final limit = bytes.length > 4096 ? 4096 : bytes.length;
  final text = utf8.decode(bytes.sublist(0, limit), allowMalformed: true);
  return bytes.length > limit
      ? '$text\n…（共 ${_formatBytes(bytes.length)}，仅预览前 4KB）'
      : text;
}

/// 去掉路径分隔与非法字符，避免设备返回的文件名写出所选目录之外。
String _sanitizeFileName(String name, {String fallback = 'file'}) {
  var base = name.replaceAll('\\', '/').split('/').last;
  base = base.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_').trim();
  if (base.isEmpty || base == '.' || base == '..') return fallback;
  return base;
}

String _screenshotFileName(ConnectedDevice device, DateTime? time) {
  final t = time ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${t.year}${two(t.month)}${two(t.day)}_'
      '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  final safeName = device.displayName
      .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  final prefix = safeName.isEmpty ? 'device' : safeName;
  return 'screenshot_${prefix}_$stamp.png';
}

/// 远程 UI 调试控制面板：控制 Flutter 官方 UI 调试开关、慢速动画及打开调试页。
class _DeviceDebugDialog extends StatefulWidget {
  const _DeviceDebugDialog({
    required this.server,
    required this.device,
    required this.onNotify,
  });

  final RelayServer server;
  final ConnectedDevice device;
  final void Function(String message) onNotify;

  @override
  State<_DeviceDebugDialog> createState() => _DeviceDebugDialogState();
}

class _DeviceDebugDialogState extends State<_DeviceDebugDialog> {
  static const List<double> _dilations = [1.0, 2.0, 5.0, 10.0];

  late Map<String, Object?> _state;
  bool _busy = false;
  String? _busyAction;
  double? _busyDilation;
  String? _error;

  @override
  void initState() {
    super.initState();
    _state = Map<String, Object?>.of(widget.device.debugState);
    _refreshState();
  }

  bool _isBusyAction(String action, {double? dilation}) {
    if (!_busy || _busyAction != action) return false;
    if (dilation != null) {
      return _busyDilation != null && (_busyDilation! - dilation).abs() < 0.01;
    }
    return true;
  }

  bool _flag(String key) => _state[key] == true;

  double get _timeDilation {
    final raw = _state['timeDilation'];
    if (raw is num) return raw.toDouble();
    return double.tryParse('$raw') ?? 1.0;
  }

  Future<void> _refreshState() async {
    setState(() {
      _busy = true;
      _busyAction = 'get_debug_state';
      _error = null;
    });
    try {
      final next = await widget.server.getDeviceDebugState(
        widget.device.connectionId,
      );
      if (!mounted) return;
      setState(() {
        _state = next;
        _busy = false;
        _busyAction = null;
      });
    } catch (error) {
      if (!mounted) return;
      final tip = _commandErrorText('同步状态失败', error);
      setState(() {
        _error = tip;
        _busy = false;
        _busyAction = null;
      });
      widget.onNotify(tip);
    }
  }

  Future<void> _send(
    String action, {
    Map<String, Object?> args = const {},
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _busyAction = action;
      if (action == 'set_time_dilation') {
        _busyDilation = args['value'] is num
            ? (args['value'] as num).toDouble()
            : null;
      } else {
        _busyDilation = null;
      }
    });
    try {
      final next = await widget.server.sendDebugCommand(
        widget.device.connectionId,
        action,
        args: args,
      );
      if (!mounted) return;
      setState(() {
        _state = next;
        _busy = false;
        _busyAction = null;
        _busyDilation = null;
      });
    } catch (error) {
      if (!mounted) return;
      final tip = _commandErrorText('命令执行失败', error);
      setState(() {
        _error = tip;
        _busy = false;
        _busyAction = null;
        _busyDilation = null;
      });
      widget.onNotify(tip);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Row(
        children: [
          Expanded(
            child: Text(
              'UI 调试控制 · ${widget.device.displayName}',
              style: const TextStyle(fontSize: 15),
            ),
          ),
          IconButton(
            tooltip: '同步状态',
            onPressed: _busy ? null : _refreshState,
            icon: const Icon(Icons.refresh, size: 18),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '仅安卓Debug调试包可用',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
              if (_error != null) ...[
                Container(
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
                    style: TextStyle(fontSize: 12, color: scheme.error),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              _sectionTitle('官方 UI 绘制开关'),
              _switchTile(
                title: '布局边界与尺寸',
                subtitle: 'debugPaintSizeEnabled（边界框、间距、内边距）',
                value: _flag('paintSize'),
                loading: _isBusyAction('set_paint_size'),
                onChanged: (v) => _send('set_paint_size', args: {'value': v}),
              ),
              _switchTile(
                title: '文字基线',
                subtitle: 'debugPaintBaselinesEnabled',
                value: _flag('paintBaselines'),
                loading: _isBusyAction('set_paint_baselines'),
                onChanged: (v) =>
                    _send('set_paint_baselines', args: {'value': v}),
              ),
              _switchTile(
                title: '点击区域高亮',
                subtitle: 'debugPaintPointersEnabled',
                value: _flag('paintPointers'),
                loading: _isBusyAction('set_paint_pointers'),
                onChanged: (v) =>
                    _send('set_paint_pointers', args: {'value': v}),
              ),
              _switchTile(
                title: '图层边界',
                subtitle: 'debugPaintLayerBordersEnabled',
                value: _flag('paintLayerBorders'),
                loading: _isBusyAction('set_paint_layer_borders'),
                onChanged: (v) =>
                    _send('set_paint_layer_borders', args: {'value': v}),
              ),
              _switchTile(
                title: '重绘彩虹边框',
                subtitle: 'debugRepaintRainbowEnabled',
                value: _flag('repaintRainbow'),
                loading: _isBusyAction('set_repaint_rainbow'),
                onChanged: (v) =>
                    _send('set_repaint_rainbow', args: {'value': v}),
              ),
              const SizedBox(height: 10),
              _sectionTitle('慢速动画（timeDilation）'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final d in _dilations)
                    ChoiceChip(
                      avatar: _isBusyAction('set_time_dilation', dilation: d)
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : null,
                      label: Text('${d.toStringAsFixed(0)}x'),
                      selected: (_timeDilation - d).abs() < 0.01,
                      onSelected: _busy
                          ? null
                          : (_) =>
                                _send('set_time_dilation', args: {'value': d}),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => _send('reset_all'),
          child: _isBusyAction('reset_all')
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('恢复默认'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _sectionTitle(String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w700,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }

  Widget _switchTile({
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
    bool loading = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: _busy ? null : () => onChanged(!value),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (loading)
              const SizedBox(
                width: 28,
                height: 28,
                child: Center(
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else
              Transform.scale(
                scale: 0.78,
                alignment: Alignment.centerRight,
                child: Switch(
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  value: value,
                  activeThumbColor: Colors.white,
                  activeTrackColor: scheme.primary,
                  inactiveThumbColor: scheme.surface,
                  inactiveTrackColor: scheme.onSurface.withValues(alpha: 0.24),
                  trackOutlineColor: WidgetStateProperty.resolveWith(
                    (states) => states.contains(WidgetState.selected)
                        ? Colors.transparent
                        : scheme.outline.withValues(alpha: 0.65),
                  ),
                  onChanged: _busy ? null : onChanged,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// App 内快捷调试页入口：单独弹窗承载页面跳转。
class _DeviceShortcutDialog extends StatefulWidget {
  const _DeviceShortcutDialog({
    required this.server,
    required this.device,
    required this.onNotify,
  });

  final RelayServer server;
  final ConnectedDevice device;
  final void Function(String message) onNotify;

  @override
  State<_DeviceShortcutDialog> createState() => _DeviceShortcutDialogState();
}

class _DeviceShortcutDialogState extends State<_DeviceShortcutDialog> {
  static const _pages = <({String label, String key, String hint})>[
    (label: '调试配置', key: 'config', hint: '打开调试配置页'),
    (label: '日志助手', key: 'log', hint: '打开日志助手页'),
    (label: 'App键值', key: 'preferences', hint: '打开 App 键值页'),
    (label: 'BaseWidget', key: 'base_widget', hint: '打开 BaseWidget 示例页'),
  ];

  bool _busy = false;
  String? _busyPage;
  String? _error;

  Future<void> _openPage(String pageKey) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyPage = pageKey;
      _error = null;
    });
    try {
      await widget.server.sendDebugCommand(
        widget.device.connectionId,
        'open_debug_page',
        args: {'page': pageKey},
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _busyPage = null;
      });
    } catch (error) {
      if (!mounted) return;
      final tip = _commandErrorText('打开页面失败', error);
      setState(() {
        _error = tip;
        _busy = false;
        _busyPage = null;
      });
      widget.onNotify(tip);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(
        'App 快捷页 · ${widget.device.displayName}',
        style: const TextStyle(fontSize: 15),
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '点击后在手机端打开对应调试页面。仅 Debug 构建可用。',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            if (_error != null) ...[
              Container(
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
                  style: TextStyle(fontSize: 12, color: scheme.error),
                ),
              ),
              const SizedBox(height: 12),
            ],
            for (final page in _pages) ...[
              FilledButton.tonal(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(double.infinity, 40),
                  alignment: Alignment.centerLeft,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                onPressed: _busy ? null : () => _openPage(page.key),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            page.label,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            page.hint,
                            style: TextStyle(
                              fontSize: 11,
                              color: scheme.onSurface.withValues(alpha: 0.6),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_busyPage == page.key)
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    else
                      Icon(
                        Icons.open_in_new_rounded,
                        size: 16,
                        color: scheme.onSurface.withValues(alpha: 0.55),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

/// 可缩放截屏预览：滚轮/按钮按焦点缩放，右下角拖动调整预览区大小并记住。
class _ZoomableScreenshotPreview extends StatefulWidget {
  const _ZoomableScreenshotPreview({required this.bytes});

  final Uint8List bytes;

  @override
  State<_ZoomableScreenshotPreview> createState() =>
      _ZoomableScreenshotPreviewState();
}

class _ZoomableScreenshotPreviewState
    extends State<_ZoomableScreenshotPreview> {
  // ---- 缩放/尺寸边界 ----
  static const double _minScale = 0.5;
  static const double _maxScale = 6.0;
  static const double _minW = 360.0;
  static const double _minH = 220.0;
  /// 对话框弹窗标题栏 + 底部按钮区 + 表单 大约占据的高度预算，避免预览区撑破对话框。
  static const double _dialogReservedH = 340.0;

  final TransformationController _controller = TransformationController();
  late double _width;
  late double _height;
  double _scale = 1.0;
  Offset? _lastPointer;

  @override
  void initState() {
    super.initState();
    final saved = SaveDirStore.loadScreenshotPreviewSize();
    _width = saved.width;
    _height = saved.height;
    _controller.addListener(_syncScale);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _clampToViewport(notify: true);
    });
  }

  /// 计算预览区可用的最大宽/高，基于屏幕尺寸。
  ({double maxW, double maxH}) _limits() {
    final screen = MediaQuery.sizeOf(context);
    return (
      maxW: screen.width * 0.9,
      maxH: (screen.height - _dialogReservedH).clamp(_minH, 1000.0),
    );
  }

  /// 将宽高夹在允许范围内，超出时更新状态；[notify] 为 true 时同步通知父层。
  void _clampToViewport({bool notify = false}) {
    final lim = _limits();
    final nextW = _width.clamp(_minW, lim.maxW);
    final nextH = _height.clamp(_minH, lim.maxH);
    final changed =
        (nextW - _width).abs() > 0.5 || (nextH - _height).abs() > 0.5;
    if (changed) {
      setState(() {
        _width = nextW;
        _height = nextH;
      });
    }
    if (notify) _notifyExtent();
  }

  /// 向外层对话框广播当前预览宽度，以便对话框同步自身宽度。
  void _notifyExtent() {
    if (mounted) _PreviewExtentNotification(_width).dispatch(context);
  }

  @override
  void dispose() {
    _controller.removeListener(_syncScale);
    _controller.dispose();
    super.dispose();
  }

  void _syncScale() {
    final next = _controller.value.getMaxScaleOnAxis();
    if ((next - _scale).abs() > 0.005 && mounted) {
      setState(() => _scale = next);
    }
  }

  /// 以视口坐标 [focal] 为锚点缩放到 [targetScale]。
  void _zoomAt(double targetScale, Offset focal) {
    final clamped = targetScale.clamp(_minScale, _maxScale);
    final matrix = _controller.value.clone();
    final current = matrix.getMaxScaleOnAxis();
    if (current <= 0) return;
    final factor = clamped / current;
    if ((factor - 1.0).abs() < 1e-6) return;
    final sceneFocal = _controller.toScene(focal);
    matrix
      ..translateByDouble(sceneFocal.dx, sceneFocal.dy, 0, 1)
      ..scaleByDouble(factor, factor, 1, 1)
      ..translateByDouble(-sceneFocal.dx, -sceneFocal.dy, 0, 1);
    _controller.value = matrix;
  }

  void _reset() => _controller.value = Matrix4.identity();

  /// 认领滚轮事件，阻止外层对话框滚动；实际缩放交给 InteractiveViewer
  ///（鼠标滚轮自带缩放；触控板需 trackpadScrollCausesScale: true）。
  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (event.scrollDelta.dy == 0) return;
    _lastPointer = event.localPosition;
    // InteractiveViewer 同步处理缩放，但不走 resolver；这里认领后外层
    // SingleChildScrollView 就不会再滚动整页。
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
  }

  void _persistSize() {
    SaveDirStore.saveScreenshotPreviewSize(Size(_width, _height));
    _notifyExtent();
  }

  void _onResizeDrag(DragUpdateDetails details) {
    final lim = _limits();
    setState(() {
      _width = (_width + details.delta.dx).clamp(_minW, lim.maxW);
      _height = (_height + details.delta.dy).clamp(_minH, lim.maxH);
    });
    _notifyExtent();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pct = '${(_scale * 100).round()}%';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: _width,
            height: _height,
            child: Stack(
              children: [
                Positioned.fill(
                  child: ColoredBox(
                    color: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.45,
                    ),
                    child: Listener(
                      onPointerHover: (e) => _lastPointer = e.localPosition,
                      onPointerMove: (e) => _lastPointer = e.localPosition,
                      onPointerSignal: _onPointerSignal,
                      child: InteractiveViewer(
                        transformationController: _controller,
                        minScale: _minScale,
                        maxScale: _maxScale,
                        scaleEnabled: true,
                        panEnabled: true,
                        // Magic Mouse / 触控板常被识别为 trackpad；开启后滚轮才会缩放而非平移。
                        trackpadScrollCausesScale: true,
                        scaleFactor: 200,
                        boundaryMargin: const EdgeInsets.all(120),
                        child: Center(
                          child: Image.memory(
                            widget.bytes,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.resizeDownRight,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onPanUpdate: _onResizeDrag,
                      onPanEnd: (_) => _persistSize(),
                      child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CustomPaint(
                          painter: _ResizeCornerPainter(
                            color: scheme.onSurface.withValues(alpha: 0.45),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Flexible(
              child: Text(
                '拖拽移动 · 滚轮/触控板缩放 · 右下角拖动调整大小',
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ),
            IconButton(
              tooltip: '缩小',
              visualDensity: VisualDensity.compact,
              onPressed: _scale <= _minScale
                  ? null
                  : () => _zoomAt(
                      _scale / 1.25,
                      _lastPointer ?? Offset(_width / 2, _height / 2),
                    ),
              icon: const Icon(Icons.zoom_out_rounded, size: 18),
            ),
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(52, 28),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              onPressed: _reset,
              child: Text(
                pct,
                style: const TextStyle(
                  fontSize: 12,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
            IconButton(
              tooltip: '放大',
              visualDensity: VisualDensity.compact,
              onPressed: _scale >= _maxScale
                  ? null
                  : () => _zoomAt(
                      _scale * 1.25,
                      _lastPointer ?? Offset(_width / 2, _height / 2),
                    ),
              icon: const Icon(Icons.zoom_in_rounded, size: 18),
            ),
          ],
        ),
      ],
    );
  }
}

/// 对话框内容可滚动但不绘制滚动条（macOS 覆盖滚动条会挡住缩放手柄）。
class _NoScrollbarBehavior extends MaterialScrollBehavior {
  const _NoScrollbarBehavior();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    return child;
  }
}

class _ResizeCornerPainter extends CustomPainter {
  _ResizeCornerPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    const gap = 4.0;
    for (var i = 0; i < 3; i++) {
      final o = gap * (i + 1);
      canvas.drawLine(
        Offset(size.width - 3, size.height - o),
        Offset(size.width - o, size.height - 3),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ResizeCornerPainter oldDelegate) =>
      oldDelegate.color != color;
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

String _formatTime(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} '
      '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

/// 从 `yyyyMMddHHmm[_n].jsonl` 解析启动时间（开始时间）；格式不符返回 null。
DateTime? _logFileStartFromName(String name) {
  final match = RegExp(
    r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(?:_\d+)?\.jsonl$',
  ).firstMatch(name);
  if (match == null) return null;
  return DateTime(
    int.parse(match[1]!),
    int.parse(match[2]!),
    int.parse(match[3]!),
    int.parse(match[4]!),
    int.parse(match[5]!),
  );
}

/// 完整展示开始 / 结束时间；标题文件名不占用时间文案。
String? _formatLogFileTimeRange(DateTime? start, DateTime? end) {
  if (start == null && end == null) return null;
  if (start != null && end != null) {
    return '开始 ${_formatTime(start)} — 结束 ${_formatTime(end.toLocal())}';
  }
  if (start != null) return '开始 ${_formatTime(start)}';
  return '结束 ${_formatTime(end!.toLocal())}';
}

String _formatConnectedAt(DateTime t) {
  final local = t.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}
