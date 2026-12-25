import 'dart:async';
import '../shared/note_actions.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_support_paths.dart';
import '../core/logging/console_log.dart';
import '../core/python_environment.dart';
import '../ui/app_toast.dart';
import '../ui/shell_theme.dart';
import '../webview/app_web_view.dart';
import 'firmware/device_diagnostics.dart';
import 'firmware/flash_confirmation_dialog.dart';
import 'logs/device_log_filter.dart';
import 'logs/device_log_frame.dart';
import 'serial/device_log_service.dart';
import 'serial/serial_profiles.dart';

/// 硬件设备页：通过串口桥接脚本读取 ESP32 等设备的实时输出。
///
/// 与手机 App 日志完全独立：不经过 RelayServer，不写入日志分析器。
/// UI 采用与打包页/翻译页一致的 HTML WebView 桥接模式。
class DeviceLogPage extends StatefulWidget {
  const DeviceLogPage({super.key, this.accent, this.active = true});

  final bool active;

  final Color? accent;

  @override
  State<DeviceLogPage> createState() => DeviceLogPageState();
}

class DeviceLogPageState extends State<DeviceLogPage> {
  final _settings = AppSupportPaths.file('device_log.json');
  late final DeviceLogService _service;
  final _journal = DeviceJournal(AppSupportPaths.file('device_journal.json'));
  File? _reference;
  late final AppLifecycleListener _lifecycle;
  bool _portBusy = false;
  bool _polling = false;
  bool _reconnect = false;
  SerialReconnectTarget? _resumeTarget;
  bool get _waitingReconnect =>
      _resumeTarget != null &&
      _reconnect &&
      _service.status == DeviceLogStatus.error;
  SerialReconnectTarget get _currentTarget =>
      SerialReconnectTarget(_selectedPort, _identities[_selectedPort]);
  Timer? _portTimer;
  List<DeviceLogFrame>? _paused;
  bool _customAddress = false;
  final _profiles = SerialProfiles();
  Map<String, String> _identities = {};
  int get _readBaud => _profiles.current.readBaud;
  int get _flashBaud => _profiles.current.flashBaud;
  int get _baud => _profiles.current.baud;
  Map<String, String> get _serialOptions => _profiles.current.options;

  final _favorites = <String>[];
  int _ackSeq = 0;
  String _ackFilter = '';

  bool get _merged => _service.firmwareInfo['image_type'] == 'merged';

  void _resetTarget({bool clearDevice = true}) {
    _eraseFirst = _skipChipCheck = _customAddress = false;
    _flashAddress = _merged ? '0x0' : '0x10000';
    _preview = const {};
    if (clearDevice) _service.clearDeviceInfo();
  }

  @override
  void didUpdateWidget(DeviceLogPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      _revision++;
      unawaited(_pollPorts());
    }
  }

  Future<void> _pollPorts() async {
    if (!mounted ||
        (!widget.active && _resumeTarget == null) ||
        !_ready ||
        _polling ||
        _portBusy ||
        _loadingPorts ||
        _scanning ||
        _service.running ||
        _service.flashStatus == FlashStatus.flashing ||
        _service.installStatus == EnvInstallStatus.installing ||
        _service.missingEnvironmentText().isNotEmpty) {
      return;
    }
    _polling = true;
    try {
      final result = await _service.listPorts();
      if (!mounted ||
          _portBusy ||
          _service.running ||
          !_ready ||
          _loadingPorts ||
          _service.flashStatus == FlashStatus.flashing ||
          result['error'] != '') {
        return;
      }
      final ports = List<String>.from(result['ports'] as List);
      final identities = Map<String, String>.from(result['identities'] ?? {});
      if (!listEquals(_ports, ports) || !mapEquals(_identities, identities)) {
        _error = null;
        _applyPorts(ports, identities);
        _publish();
        unawaited(_runScan());
      }
      final resume = _resumeTarget?.resolve(ports, identities);
      if (_waitingReconnect && resume != null) {
        _selectPort(resume);
        await _action({'action': 'start'});
      }
    } finally {
      _polling = false;
    }
  }

  void _selectPort(String port) {
    final previous = _profiles.key;
    _profiles.select(port, _identities[port]);
    if (previous != _profiles.key || port != _selectedPort) {
      _resetTarget();
      if (_service.diagnostics.report['offline'] != true) {
        _service.diagnostics.clear();
      }
    }
    _selectedPort = port;
  }

  void _applyPorts(List<String> ports, Map<String, String> identities) {
    _ports = ports;
    _identities = identities;
    if (_waitingReconnect) {
      _selectPort(_resumeTarget!.resolve(ports, identities) ?? '');
    } else if (_ports.contains(_selectedPort)) {
      _selectPort(_selectedPort);
    } else {
      _selectPort(_ports.firstOrNull ?? '');
    }
  }

  int _revision = 0;

  List<String> _ports = const [];
  String _selectedPort = '';
  String? _error;
  bool _ready = false;
  bool _loadingPorts = false;
  Map<String, dynamic> _scan = const {};
  bool _scanning = false;
  bool _autoScroll = true;
  bool _showNoise = false; // 关：仅纯文本；开：噪声以 [XX] 十六进制显示
  String _levelFilter = 'all';
  String _keyword = '';
  String _exclude = '';
  String? _tagFilter;
  Future<void> _saveQueueFuture = Future.value();

  // 固件烧录
  String _firmwarePath = '';
  String _flashAddress = '0x10000';
  bool _skipChipCheck = false;
  bool _eraseFirst = false; // 整片擦除需在当前会话主动勾选。
  bool _pickingFirmware = false;
  String _autoBusy = ''; // 本地固件选择与解析状态
  Map<String, dynamic> _preview = const {};

  @override
  void initState() {
    super.initState();
    _service = DeviceLogService(onChanged: _publish, journal: _journal);
    // 系统菜单退出（如 macOS 的 Cmd+Q）可能不经过窗口关闭按钮。
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        await _service.history.finish();
        return AppExitResponse.exit;
      },
    );
    PythonEnvironment.shared.addListener(_pythonChanged);
    unawaited(_restore());
    _portTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => _pollPorts(),
    );
  }

  bool _refreshPending = false;

  void _pythonChanged() {
    _refreshPending = true;
    _publish();
  }

  Future<void> _refreshPython() async {
    _ready = false;
    _error = null;
    _resumeTarget = null;
    _preview = const {};
    _scan = const {};
    _service.clearDeviceInfo();
    await _service.checkEnvironment();
    if (!mounted) return;
    await _refreshPorts();
    if (!mounted) return;
    // USB 设备详情可能较慢，端口列表和环境结果就绪后即可操作。
    _ready = true;
    if (_service.environment['basicOk'] != true) {
      _publish();
      return;
    }
    await _runScan();
  }

  Future<void> _restore() async {
    await _journal.load();
    if (!mounted) return;
    try {
      if (await _settings.exists()) {
        final saved = jsonDecode(await _settings.readAsString()) as Map;
        _selectedPort = saved['port'] as String? ?? '';
        _profiles.restore(saved);
        _firmwarePath = saved['firmwarePath'] as String? ?? '';
        _service.esptoolPath = saved['esptoolPath'] as String? ?? '';
        _reconnect = saved['reconnect'] == true;
        await _service.history.setEnabled(saved['autoSave'] != false);
        _favorites.addAll(
          (saved['favorites'] as List? ?? []).whereType<String>().take(30),
        );
        _showNoise = saved['showNoise'] as bool? ?? false;
      }
    } catch (error) {
      ConsoleLog.w('device-log', '恢复设置失败', data: error);
    }
    if (mounted) await _refreshPython();
  }

  Future<void> _runScan() async {
    if (_scanning) return;
    _scanning = true;
    _publish();
    try {
      final result = await _service.scanDevices();
      final error = '${result['error'] ?? ''}';
      if (error.isNotEmpty) {
        _scan = const {};
        _error = error;
      } else {
        _scan = result;
      }
    } finally {
      _scanning = false;
      _publish();
    }
  }

  Future<void> _save({SerialProfile? pending}) {
    final snapshot = jsonEncode({
      'port': _selectedPort,
      ...(pending ?? _profiles.current).toJson(),
      'serialProfiles': _profiles.snapshot(pending),
      'firmwarePath': _firmwarePath,
      'esptoolPath': _service.esptoolPath,
      'reconnect': _reconnect,
      'autoSave': _service.history.enabled,
      'favorites': List.of(_favorites),
      'showNoise': _showNoise,
    });
    _saveQueueFuture = _saveQueueFuture.catchError((Object _) {}).then((
      _,
    ) async {
      await _settings.parent.create(recursive: true);
      await _settings.writeAsString(snapshot, flush: true);
    });
    return _saveQueueFuture;
  }

  void _publish() {
    if (!mounted) return;
    if (widget.active) setState(() => _revision++);
    if (_refreshPending &&
        _ready &&
        !_portBusy &&
        !_loadingPorts &&
        !_scanning &&
        !_service.checkingEnv &&
        !_service.running &&
        _service.installStatus != EnvInstallStatus.installing &&
        _service.flashStatus != FlashStatus.flashing) {
      _refreshPending = false;
      unawaited(_refreshPython());
    }
  }

  void _notify(String message) {
    if (mounted) AppToast.show(context, message);
  }

  String _envHint(String missing) =>
      '环境未就绪：\n$missing\n请在「环境设置」中重新检测，或选择 esptool 工具路径。';

  Future<void> _refreshPorts() async {
    if (_loadingPorts) return;
    if (_service.environment['basicOk'] != true) {
      _scan = const {};
      _applyPorts([], {});
      return;
    }
    _loadingPorts = true;
    _publish();
    final result = await _service.listPorts();
    _applyPorts(
      List<String>.from(result['ports'] as List? ?? const []),
      Map<String, String>.from(result['identities'] ?? {}),
    );
    final error = '${result['error'] ?? ''}';
    _error = error.isEmpty ? null : error;
    _loadingPorts = false;
    _publish();
  }

  DeviceLogFilter get _filter => DeviceLogFilter(
    level: _levelFilter,
    tag: _tagFilter,
    keyword: _keyword,
    exclude: _exclude,
  );

  Map<String, dynamic> _state() {
    final scheme = Theme.of(context).colorScheme;
    final status = _service.status;
    final source = _paused ?? _service.frames;
    final selection = _filter;
    final frames = selection.apply(source);
    final filter = selection.key;
    // 仅发送页面已确认的末行之后的数据。过滤变化、重载或缓存断档时补发完整快照。
    final cursor =
        filter == _ackFilter &&
            frames.isNotEmpty &&
            _ackSeq >= frames.first.seq &&
            _ackSeq <= frames.last.seq
        ? _ackSeq
        : 0;
    // 内存趋势只取带指标的行，避免无指标行打断折线。
    final series = source.reversed
        .where((f) => f.metrics.isNotEmpty)
        .take(120)
        .toList()
        .reversed
        .map((f) => {'seq': f.seq, 'time': f.time, 'metrics': f.metrics})
        .toList();
    final counts = <String, int>{};
    final tagCounts = <String, int>{};
    for (final frame in source) {
      counts[frame.level] = (counts[frame.level] ?? 0) + 1;
      if (frame.tag.isNotEmpty) {
        tagCounts[frame.tag] = (tagCounts[frame.tag] ?? 0) + 1;
      }
    }
    final statusText = switch (status) {
      DeviceLogStatus.idle =>
        _service.offline
            ? '离线日志'
            : _service.received > 0
            ? '已停止'
            : '未连接',
      DeviceLogStatus.starting => '正在连接…',
      DeviceLogStatus.running => '采集中',
      DeviceLogStatus.stopping => '正在停止…',
      DeviceLogStatus.error => _waitingReconnect ? '等待重连' : '连接失败',
    };
    final flash = _service.flashStatus;
    final flashText = switch (flash) {
      FlashStatus.idle =>
        _service.flashMessage.isEmpty ? '未开始' : _service.flashMessage,
      FlashStatus.reading => '读取固件中…',
      FlashStatus.detecting => '检测芯片中…',
      FlashStatus.preview => '已预演',
      FlashStatus.flashing =>
        _service.flashMessage.isEmpty ? '烧录中…' : _service.flashMessage,
      FlashStatus.done =>
        _service.flashMessage.isEmpty ? '操作完成' : _service.flashMessage,
      FlashStatus.error =>
        _service.flashMessage.isEmpty ? '操作失败' : _service.flashMessage,
    };
    final fw = _service.firmwareInfo;
    final chip = _service.chipInfo;
    final chipMatch = fw['chip_id'] != null && chip['chip_id'] != null
        ? fw['chip_id'] == chip['chip_id']
        : null;
    return {
      'revision': _revision,
      'ready': _ready,
      'dark': Theme.of(context).brightness == Brightness.dark,
      'accent': ThemeStore.hex(scheme.primary),
      'mac': Platform.isMacOS,
      'ports': _ports,
      'port': _selectedPort,
      'baud': _baud,
      'status': status.name,
      'statusText': statusText,
      'running': status == DeviceLogStatus.running,
      'loadingPorts': _loadingPorts,
      'portBusy': _portBusy || _service.flashStatus == FlashStatus.flashing,
      'scan': _scan,
      'scanning': _scanning,
      'python': _service.python,
      'env': _service.environment,
      'esptoolPath': _service.esptoolPath,
      'envChecking': _service.checkingEnv,
      'installStatus': _service.installStatus.name,
      'installTarget': _service.installTarget,
      'installMessage': _service.installMessage,
      'installOutput': _service.installOutput,
      'error':
          _error ??
          (_service.history.error.isNotEmpty
              ? _service.history.error
              : status == DeviceLogStatus.error
              ? _service.error
              : ''),
      'frames': frames
          .where((frame) => frame.seq > cursor)
          .map((frame) => frame.toJson())
          .toList(),
      'cursor': cursor,
      'filterKey': filter,
      'firstSeq': frames.firstOrNull?.seq,
      'byteRate': _service.running ? _service.byteRate : 0,
      'noInput': _service.noInput,
      'offline': _service.offline,
      'paused': _paused != null,
      'reconnect': _reconnect,
      'waitingReconnect': _waitingReconnect,
      'autoSave': _service.history.enabled,
      'serialOptions': Map.of(_serialOptions),
      'profileKey': _profiles.key,
      'favorites': List.of(_favorites),
      'customAddress': _customAddress,
      'rate': _service.running ? _service.rate.round() : 0,
      'sessionPort': _service.port,
      'sessionBaud': _service.baud,
      'series': series,
      'levels': counts,
      'tags': tagCounts,
      'received': _service.received,
      'parseErrors': _service.parseErrors,
      'totalFrames': source.length,
      'levelFilter': _levelFilter,
      'keyword': _keyword,
      'exclude': _exclude,
      'tagFilter': _tagFilter,
      'autoScroll': _autoScroll,
      'showNoise': _showNoise,
      // 固件烧录
      'firmwarePath': _firmwarePath,
      'firmware': fw,
      'chip': chip,
      'chipMatch': chipMatch,
      'diagnosis': _service.diagnostics.report,
      'readingFlash': _service.diagnostics.busy,
      'readPercent': _service.diagnostics.percent,
      if (_service.diagnostics.busy) ...{
        'readOffline': _service.diagnostics.readingFile,
        'readElapsed': _service.diagnostics.elapsedSeconds,
        'readProgressTime': _service.diagnostics.progressSeconds,
      },
      'reference': _reference?.uri.pathSegments.last,
      'logSummary': _logSummary,
      'deviceInfo': _service.deviceInfo,
      'readingDeviceInfo': _service.readingDeviceInfo,
      'deviceInfoError': _service.deviceInfoError,
      'canCancelFlash': _service.canCancelFlash,
      'canCancelInstall': _service.canCancelInstall,
      'flashStatus': flash.name,
      'flashText': flashText,
      'flashOp': _service.flashOp,
      'flashPercent': _service.flashPercent,
      'flashMessage': _service.flashMessage,
      'flashOutput': _service.flashOutput,
      'flashCommand': _service.flashCommand,
      'flashBaud': _flashBaud,
      'readBaud': _readBaud,
      'flashAddress': _flashAddress,
      'skipChipCheck': _skipChipCheck,
      'eraseFirst': _eraseFirst,
      'pickingFirmware': _pickingFirmware,
      'autoBusy': _autoBusy,
      'preview': _preview,
    };
  }

  Future<Map<String, dynamic>> _action(Map<String, dynamic> request) async {
    final action = '${request['action'] ?? ''}';
    // 拖入固件按块传输，不能占用设备忙锁，收尾时才走和「选择固件」相同的流程。
    if (action == 'dropFirmware') return await _dropFirmware(request);
    const exclusive = {
      'diagnose',
      'offlineDiagnosis',
      'chooseReference',
      'clearReference',
      'saveBackup',
      'exportDiagnosis',
      'clearSnapshot',
      'start',
      'pickEsptool',
      'autoEsptool',
      'checkEnv',
      'setSerialOptions',
      'probeBaud',
      'setBaud',
      'setReadBaud',
      'setFlashBaud',
      'installDependency',
      'installAll',
      'pickFirmware',
      'parseFirmware',
      'importLog',
      'rescan',
      'detectChip',
      'readDeviceInfo',
      'previewFlash',
      'flash',
      'eraseFlash',
      'refreshPorts',
    };
    final lock = exclusive.contains(action);
    if (lock ||
        const {
          'setPort',
          'setFlashAddress',
          'setSkipChipCheck',
          'setEraseFirst',
        }.contains(action)) {
      if (_portBusy ||
          _service.checkingEnv ||
          _service.installStatus == EnvInstallStatus.installing ||
          _service.flashStatus == FlashStatus.flashing ||
          _loadingPorts ||
          !_ready) {
        return {'error': '设备忙，请稍后重试'};
      }
      if (_service.running &&
          const {
            'start',
            'setPort',
            'setBaud',
            'setSerialOptions',
            'probeBaud',
            'importLog',
            'refreshPorts',
            'rescan',
          }.contains(action)) {
        return {'error': '请先停止采集'};
      }
    }
    if (lock) {
      _portBusy = true;
      _error = null;
      _publish();
    }
    try {
      if (const {'flash', 'eraseFlash'}.contains(action)) {
        final erase = action == 'eraseFlash';
        if (_selectedPort.isEmpty || !_ports.contains(_selectedPort)) {
          return {'error': '串口不可用，请重新扫描'};
        }
        if (!erase) {
          final error = _flashTargetError();
          if (error != null) return {'error': error};
        }
        final accepted = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => FlashConfirmationDialog(
            port: _selectedPort,
            deviceChip: _service.chipInfo['chip_name'] as String?,
            firmwarePath: _firmwarePath,
            firmware: _service.firmwareInfo,
            address: _flashAddress,
            flashBaud: _flashBaud,
            eraseOnly: erase,
            eraseFirst: _eraseFirst,
            skipChipCheck: _skipChipCheck,
            running: _service.running,
          ),
        );
        if (accepted != true || !mounted) return {};
      }
      switch (action) {
        case 'diagnose':
        case 'offlineDiagnosis':
          return await _inspectDevice(
            offline: action == 'offlineDiagnosis',
            rom: action == 'diagnose' && request['rom'] == true,
          );
        case 'chooseReference':
          final file = await _chooseBinary('选择要比对的应用或整包固件');
          if (file == null || !mounted) return {};
          if (_service.diagnostics.bytes != null) {
            await _service.compareSnapshot(file);
          }
          _reference = file;
          return {};
        case 'clearReference':
          _reference = null;
          _service.diagnostics.report.remove('comparison');
          return {};
        case 'clearSnapshot':
          _service.diagnostics.clear();
          return {};
        case 'cancelDiagnosis':
          await _service.diagnostics.cancel();
          return {};
        case 'saveBackup':
          return await _saveDiagnostic(request['selection'] as String);
        case 'exportDiagnosis':
          return await _saveDiagnostic(null);
        case 'readJournal':
          return {
            'devices': _journal.devices,
            'flashes': _journal.flashes,
            if (_journal.error.isNotEmpty) 'error': _journal.error,
          };
        case 'serialPageReady':
          ConsoleLog.i('device-log', 'serial-ui-ready', data: 'pid=$pid');
          return {};
        case 'rescan':
        case 'refreshPorts':
          final missing = _service.missingEnvironmentText();
          if (missing.isNotEmpty) return {'error': missing};
          await _refreshPorts();
          await _runScan();
          if (_error == null) {
            _notify(
              _ports.isEmpty
                  ? '扫描完成，未发现串口，请检查连接和驱动'
                  : '扫描完成，发现 ${_ports.length} 个串口',
            );
          }
          return {};

        case 'pickEsptool':
        case 'autoEsptool':
          final current = _service.environment['esptool'] as Map?;
          final detected = current?['module'] == true
              ? ''
              : (current?['path'] as String? ?? '');
          final path = action == 'autoEsptool'
              ? ''
              : await showDialog<String>(
                  context: context,
                  builder: (_) => _EsptoolDialog(
                    manual: _service.esptoolPath.isNotEmpty,
                    initialPath: _service.esptoolPath.isEmpty
                        ? detected
                        : _service.esptoolPath,
                  ),
                );
          if (path == null || !mounted) return {};
          final error = await _service.selectEsptool(path);
          if (error.isNotEmpty) return {'error': error};
          _preview = const {};
          _skipChipCheck = _eraseFirst = false;
          await _save();
          final esp = _service.environment['esptool'] as Map?;
          if (esp?['ok'] == true) _notify('已使用 ${esp?['detail']}');
          return {};
        case 'checkEnv':
          _preview = const {};
          _service.clearDeviceInfo();
          await _service.checkEnvironment();
          if (!_service.running) await _refreshPorts();
          final missing = _service.missingEnvironmentText();
          if (missing.isNotEmpty) return {'error': missing};
          _notify('环境检测已更新');
          return {};
        case 'installDependency':
        case 'installAll':
          _preview = const {};
          if (action == 'installAll') {
            await _service.installAll();
          } else {
            final target = '${request['target'] ?? ''}';
            if (!const ['pyserial', 'esptool'].contains(target)) {
              return {'error': '不支持的依赖项'};
            }
            if (target == 'esptool' && _service.esptoolPath.isNotEmpty) {
              return {'error': '请先切换到自动查找'};
            }
            await _service.installDependency(target);
          }
          if (_service.installStatus == EnvInstallStatus.error) {
            return {'error': _service.installMessage};
          }
          if (_service.installStatus == EnvInstallStatus.done) {
            if (!_service.running) await _refreshPorts();
            _notify(_service.installMessage);
          }
          return {};
        case 'cancelInstall':
          if (!_service.canCancelInstall) return {};
          await _service.cancelInstall();
          _notify(_service.installMessage);
          return {};
        case 'openInstallGuide':
          final result = await _service.openInstallGuide();
          if (result.startsWith('http')) {
            _notify('已打开下载页: $result');
            return {};
          }
          return {'error': result};
        case 'setPort':
          final port = '${request['port'] ?? ''}';
          if (!_ports.contains(port)) return {'error': '串口已不可用'};
          _resumeTarget = null;
          _selectPort(port);
          await _save();
          _publish();
          return {};
        case 'ackFrames':
          _ackSeq = request['seq'] as int? ?? 0;
          _ackFilter = request['filterKey'] as String? ?? '';
          if (request['reset'] == true) _publish();
          return {};
        case 'cancelBaudProbe':
          _service.cancelBaudProbe();
          return {};
        case 'probeBaud':
        case 'setSerialOptions':
          if (request['profileKey'] != _profiles.key ||
              request['port'] != _selectedPort) {
            return {'error': '串口已切换，请重新打开通信参数'};
          }
          final updated = SerialProfile.fromRequest(
            request,
          )?.copyWith(flashBaud: _flashBaud, readBaud: _readBaud);
          if (updated == null) return {'error': '通信参数无效，请检查后重试'};
          if (action == 'probeBaud') {
            if (_selectedPort.isEmpty) return {'error': '请先选择串口'};
            return await _service.probeBaud(_selectedPort, updated);
          }
          await _save(pending: updated);
          _profiles.commit(updated);
          _preview = const {};
          return {};
        case 'favorite':
          final text = request['text'] as String;
          if (text.isEmpty || text.length > 4096) {
            return {'error': '收藏内容须为 1 至 4096 个字符'};
          }
          if (!_favorites.remove(text)) {
            if (_favorites.length >= 30) return {'error': '最多收藏 30 条'};
            _favorites.add(text);
          }
          await _save();
          _publish();
          return {};
        case 'send':
          final sent = await _service.send(
            request['text'] as String,
            hex: request['hex'] == true,
            ending: request['ending'] as String,
          );
          _notify('已发送 $sent 字节');
          return {};
        case 'importLog':
          final files = await FilePicker.pickFiles(
            type: FileType.custom,
            allowedExtensions: ['log', 'txt'],
          );
          if (files.isEmpty || files.first.path == null || !mounted) return {};
          _resumeTarget = null;
          _paused = null;
          await _service.importLog(
            File(files.first.path!),
            _serialOptions['encoding']!,
          );
          _notify('已导入最近 ${_service.frames.length} 条日志');
          return {};
        case 'setReadBaud':
        case 'setFlashBaud':
        case 'setBaud':
          final baud = request['baud'];
          if (baud is! int || baud < 1 || baud > 4000000) {
            return {'error': '波特率范围为 1 至 4000000'};
          }
          if (request['profileKey'] != _profiles.key ||
              request['port'] != _selectedPort) {
            return {'error': '串口已切换，请重新设置波特率'};
          }
          if (action != 'setBaud' && !SerialProfile.toolRates.contains(baud)) {
            return {'error': '请选择支持的波特率'};
          }
          final updated = switch (action) {
            'setFlashBaud' => _profiles.current.copyWith(flashBaud: baud),
            'setReadBaud' => _profiles.current.copyWith(readBaud: baud),
            _ => _profiles.current.copyWith(baud: baud),
          };
          await _save(pending: updated);
          _profiles.commit(updated);
          if (action != 'setReadBaud') _preview = const {};
          return {};
        case 'start':
          if (_selectedPort.isEmpty) {
            return {'error': '请先选择串口'};
          }
          final missing = _service.missingEnvironmentText();
          if (missing.isNotEmpty) {
            return {'error': _envHint(missing)};
          }
          _preview = const {};
          _paused = null;
          await _service.start(
            port: _selectedPort,
            baud: _baud,
            options: _serialOptions,
          );
          if (_service.error.isNotEmpty) {
            return {'error': _service.error};
          }
          if (!_service.running) return {};
          _resumeTarget = _reconnect ? _currentTarget : null;
          _publish();
          return {};
        case 'setReconnect':
          _reconnect = request['value'] == true;
          _resumeTarget = _reconnect && _service.running
              ? _currentTarget
              : null;
          _publish();
          await _save();
          _publish();
          return {};
        case 'pause':
          _paused = _paused == null ? _service.frames : null;
          _publish();
          return {};
        case 'record':
          if (!_ready) return {'error': '正在读取串口设置'};
          await _service.history.setEnabled(request['value'] == true);
          _publish();
          await _save();
          return {};
        case 'listHistory':
          return {'items': await _service.history.list()};
        case 'readHistory':
          return await _service.history.read(
            request['name'] as String,
            request['offset'] as int,
          );
        case 'openHistoryFolder':
          final directory = _service.history.root;
          await directory.create(recursive: true);
          final result = await Process.run(
            Platform.isWindows ? 'explorer.exe' : 'open',
            [directory.path],
          );
          if (!Platform.isWindows && result.exitCode != 0) {
            return {'error': '无法打开日志目录 ${directory.path}'};
          }
          return {};
        case 'resetFilters':
          _levelFilter = 'all';
          _keyword = _exclude = '';
          _tagFilter = null;
          _publish();
          return {};
        case 'stop':
          final waiting = _waitingReconnect;
          _resumeTarget = null;
          _paused = null;
          await _service.stop();
          _notify(waiting ? '已取消本次自动重连' : '采集已停止，日志仍保留在列表中');
          return {};
        case 'clear':
          _paused = null;
          _service.clear();
          _notify('已清空硬件设备日志');
          return {};
        case 'setFilter':
          _levelFilter = '${request['level'] ?? 'all'}';
          _publish();
          return {};
        case 'setModule':
          _tagFilter = request['tag'] as String?;
          _publish();
          return {};
        case 'search':
          _exclude = request['exclude'] as String? ?? '';
          _keyword = '${request['keyword'] ?? ''}';
          _publish();
          return {};
        case 'autoScroll':
          _autoScroll = request['value'] == true;
          _publish();
          return {};
        case 'setShowNoise':
          _showNoise = request['value'] == true;
          unawaited(_save());
          _publish();
          return {};
        case 'noteRows':
        case 'copyRows':
        case 'save':
          final rows = _paused ?? _service.frames;
          final selected = request['filtered'] == true
              ? _filter.apply(rows)
              : rows;
          if (selected.isEmpty) return {'error': '没有符合条件的日志'};
          if (action == 'noteRows') {
            if (mounted) {
              await captureNote(
                context,
                '串口日志',
                selected.map((f) => '[${f.time}] ${f.raw}').join('\n'),
              );
            }
            return {};
          }
          if (action == 'copyRows') {
            await Clipboard.setData(
              ClipboardData(
                text: selected.map((f) => '[${f.time}] ${f.raw}').join('\n'),
              ),
            );
            _notify('已复制 ${selected.length} 条日志');
            return {};
          }
          return await _saveLog(selected);
        case 'copy':
          final text = '${request['text'] ?? ''}';
          await Clipboard.setData(ClipboardData(text: text));
          _notify('已复制');
          return {};
        case 'pickFirmware':
          return await _pickFirmware();
        case 'parseFirmware':
          if (_firmwarePath.isEmpty) return {'error': '请先选择固件文件'};
          _preview = const {};
          _service.resetFlash();
          final result = await _service.parseFirmware(_firmwarePath);
          _resetTarget(clearDevice: false);
          if (result['error'] != null && '${result['error']}'.isNotEmpty) {
            return {'error': '${result['error']}'};
          }
          _notify('已解析固件 ${result['name'] ?? ''}');
          return {};
        case 'detectChip':
          _preview = const {};
          if (_selectedPort.isEmpty) return {'error': '请先选择串口'};
          final missing = _service.missingEnvironmentText(flash: true);
          if (missing.isNotEmpty) return {'error': _envHint(missing)};
          await _ensurePortFree();
          final result = await _service.detectChip(_selectedPort);
          if (result['error'] != null && '${result['error']}'.isNotEmpty) {
            return {'error': '${result['error']}'};
          }
          _notify('已读取芯片 ${result['chip_name'] ?? ''}');
          return {};
        case 'readDeviceInfo':
          _preview = const {};
          if (_selectedPort.isEmpty) return {'error': '请先选择串口'};
          final missing = _service.missingEnvironmentText(flash: true);
          if (missing.isNotEmpty) return {'error': _envHint(missing)};
          await _ensurePortFree();
          final info = await _service.readDeviceInfo(_selectedPort);
          if (info['error'] != null && '${info['error']}'.isNotEmpty) {
            return {'error': '${info['error']}'};
          }
          await _journal.observe({
            'mac':
                info['mac']?['base_mac'] ??
                info['mac']?['mac'] ??
                info['chip']?['mac'],
            'chip': info['chip']?['chip_name'],
            'source': _selectedPort,
          });
          _notify('已读取设备信息 ${info['chip']?['chip_name'] ?? ''}');
          return {};
        case 'setFlashAddress':
          if (_merged) return {'error': '整包烧录地址固定为 0x0'};
          _preview = const {};
          _customAddress = request['custom'] == true;
          _flashAddress = '${request['address'] ?? ''}'.trim();
          _publish();
          return {};
        case 'setSkipChipCheck':
          if (_merged) return {'error': '整包必须通过芯片校验'};
          _preview = const {};
          _skipChipCheck = request['value'] == true;
          _publish();
          return {};
        case 'setEraseFirst':
          if (!_merged) return {'error': '应用镜像不能搭配整片擦除'};
          _preview = const {};
          _eraseFirst = request['value'] == true;
          _publish();
          return {};
        case 'previewFlash':
          return await _previewFlash();
        case 'flash':
          return await _doFlash();
        case 'eraseFlash':
          return await _doErase();
        case 'cancelFlash':
          if (!_service.canCancelFlash) return {};
          await _service.cancelFlash();
          _notify(_service.flashMessage);
          return {};
        case 'resetFlash':
          _service.resetFlash();
          _preview = const {};
          return {};
        default:
          return {'error': '未知操作: $action'};
      }
    } on StateError catch (error) {
      return {'error': error.message};
    } catch (error) {
      ConsoleLog.e('device-log', '操作失败: $action', data: error);
      return {'error': '$error'};
    } finally {
      if (lock) {
        _portBusy = false;
        _publish();
      }
    }
  }

  Future<Map<String, dynamic>> _pickFirmware() async {
    if (_pickingFirmware) return {};
    _pickingFirmware = true;
    _autoBusy = '正在选择固件…';
    _publish();
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['bin'],
      );
      if (files.isEmpty) return {};
      final path = files.first.path;
      if (path == null || path.isEmpty) return {};
      return await _adoptFirmware(path);
    } catch (error) {
      return {'error': '$error'};
    } finally {
      _autoBusy = '';
      _pickingFirmware = false;
      _publish();
    }
  }

  /// 选择或拖入固件后的共同流程：记录路径并自动解析（读取 bin 头，无副作用）。
  Future<Map<String, dynamic>> _adoptFirmware(String path) async {
    _skipChipCheck = _eraseFirst = false;
    _firmwarePath = path;
    _preview = const {};
    _service.resetFlash();
    await _save();

    final name = File(path).uri.pathSegments.last;
    _autoBusy = '正在解析固件…';
    _publish();
    final parsed = await _service.parseFirmware(path);
    _resetTarget(clearDevice: false);
    final parseErr = '${parsed['error'] ?? ''}';
    if (parseErr.isNotEmpty) {
      _error = '固件 $name 解析失败：$parseErr';
      return {'error': _error};
    }

    final chipName = '${parsed['chip_name'] ?? '未知型号'}';
    _notify('已解析固件 $name（$chipName）');
    return {'path': path};
  }

  static const _maxDroppedFirmware = 64 * 1024 * 1024;
  RandomAccessFile? _dropFile;
  String? _dropPath;
  int _dropBytes = 0;

  Future<void> _abortDrop() async {
    final file = _dropFile;
    final path = _dropPath;
    _dropFile = null;
    _dropPath = null;
    _dropBytes = 0;
    try {
      await file?.close();
      if (path != null && await File(path).exists()) await File(path).delete();
    } catch (_) {}
  }

  /// 网页拖入固件：WebView 拿不到本地路径，按块写入应用数据目录后再当作已选固件。
  Future<Map<String, dynamic>> _dropFirmware(
    Map<String, dynamic> request,
  ) async {
    final index = (request['index'] as num?)?.toInt() ?? -1;
    final total = (request['total'] as num?)?.toInt() ?? 0;
    final data = '${request['data'] ?? ''}';
    if (index < 0 || total <= 0 || index >= total) {
      return {'error': '拖入的文件数据无效'};
    }
    try {
      if (index == 0) {
        await _abortDrop();
        final busy =
            _portBusy ||
            _pickingFirmware ||
            _service.checkingEnv ||
            _service.installStatus == EnvInstallStatus.installing ||
            _service.flashStatus == FlashStatus.flashing ||
            _loadingPorts ||
            !_ready;
        if (busy) return {'error': '设备忙，请稍后重试'};
        final raw = '${request['name'] ?? ''}'.split(RegExp(r'[\\/]')).last;
        final safe = raw.replaceAll(RegExp(r'[^\w.\-\u4e00-\u9fa5 ()]'), '_');
        if (!safe.toLowerCase().endsWith('.bin')) {
          return {'error': '请拖入 .bin 固件文件'};
        }
        final target = AppSupportPaths.file('dropped_firmware/$safe');
        await target.parent.create(recursive: true);
        _dropPath = target.path;
        _dropFile = await target.open(mode: FileMode.write);
        _dropBytes = 0;
      }
      final file = _dropFile;
      if (file == null) return {'error': '拖入已中断，请重新拖入'};
      final bytes = base64Decode(data);
      _dropBytes += bytes.length;
      if (_dropBytes > _maxDroppedFirmware) {
        await _abortDrop();
        return {'error': '文件超过 64 MB，不像是设备固件'};
      }
      await file.writeFrom(bytes);
      if (index < total - 1) return {};

      await file.close();
      final path = _dropPath!;
      _dropFile = null;
      _dropPath = null;
      if (_dropBytes == 0) {
        await _abortDrop();
        return {'error': '拖入的文件为空'};
      }
      _pickingFirmware = true;
      _autoBusy = '正在读取拖入的固件…';
      _publish();
      try {
        return await _adoptFirmware(path);
      } finally {
        _autoBusy = '';
        _pickingFirmware = false;
        _publish();
      }
    } catch (error) {
      await _abortDrop();
      return {'error': '拖入固件失败：$error'};
    }
  }

  Future<Map<String, dynamic>> _previewFlash() async {
    if (_firmwarePath.isEmpty) return {'error': '请先选择固件文件'};
    if (_selectedPort.isEmpty) return {'error': '请先选择串口'};
    final missing = _service.missingEnvironmentText(flash: true);
    if (missing.isNotEmpty) return {'error': _envHint(missing)};
    await _ensurePortFree();
    _preview = const {};
    if (_service.firmwareInfo['ok'] != true) return {'error': '请先解析有效固件'};
    final result = await _service.previewFlash(
      port: _selectedPort,
      path: _firmwarePath,
      baud: _flashBaud,
      address: _flashAddress,
      skipCheck: _skipChipCheck,
      eraseFirst: _eraseFirst,
    );
    if (result['error'] != null && '${result['error']}'.isNotEmpty) {
      return {'error': '${result['error']}'};
    }
    if (result['baud'] != _flashBaud) {
      return {'error': '预演波特率与当前设置不一致，请重新预演'};
    }
    if (result['image_type'] != _service.firmwareInfo['image_type'] ||
        result['sha256'] != _service.firmwareInfo['sha256']) {
      return {'error': '固件已变化，请重新解析'};
    }
    _preview = result;
    _notify('预演完成，请核对信息后再烧录');
    return {};
  }

  String? _flashTargetError() {
    final fw = _service.firmwareInfo;
    final hash = fw['sha256'];
    if (_firmwarePath.isEmpty ||
        fw['ok'] != true ||
        hash is! String ||
        hash.isEmpty) {
      return '请先解析有效固件';
    }
    final address = int.tryParse(_flashAddress);
    if (_merged) {
      if (address != 0 || _skipChipCheck) return '整包必须从 0x0 写入并校验芯片';
    } else if (fw['image_type'] != 'app' ||
        _eraseFirst ||
        address == null ||
        address < 0x10000 ||
        address % 0x10000 != 0) {
      return '请核对应用分区地址，应用镜像不能搭配整片擦除';
    }
    final deviceId = _service.chipInfo['chip_id'];
    if (!_skipChipCheck && deviceId != null && deviceId != fw['chip_id']) {
      return '芯片型号不匹配，请检查设备和固件';
    }
    if (_preview.isNotEmpty &&
        (_preview['baud'] != _flashBaud ||
            _preview['sha256'] != hash ||
            _preview['image_type'] != fw['image_type'] ||
            int.tryParse('${_preview['address']}') != address ||
            _preview['eraseFirst'] != _eraseFirst)) {
      return '预演结果已过期，请重新解析固件';
    }
    return null;
  }

  Future<Map<String, dynamic>> _doFlash() async {
    final missing = _service.missingEnvironmentText(flash: true);
    if (missing.isNotEmpty) return {'error': _envHint(missing)};
    // 确认期间端口与参数已锁定。无论是否预演，桥接进程都要重新校验解析时的摘要。
    final hash = _service.firmwareInfo['sha256'] as String;
    await _ensurePortFree();
    _preview = const {};
    _service.diagnostics.clear();
    await _service.startFlash(
      expectedHash: hash,
      port: _selectedPort,
      path: _firmwarePath,
      baud: _flashBaud,
      address: _flashAddress,
      skipCheck: _skipChipCheck,
      eraseFirst: _eraseFirst,
    );
    if (_service.flashStatus == FlashStatus.error) {
      return {'error': _service.flashMessage};
    }
    _eraseFirst = _skipChipCheck = false;
    _publish();
    return {};
  }

  /// 仅擦除整片 Flash（不写入固件）。会先释放被采集占用的串口。
  Future<Map<String, dynamic>> _doErase() async {
    if (_selectedPort.isEmpty) return {'error': '请先选择串口'};
    final missing = _service.missingEnvironmentText(flash: true);
    if (missing.isNotEmpty) return {'error': _envHint(missing)};
    await _ensurePortFree();
    _preview = const {};
    _service.diagnostics.clear();
    await _service.startErase(port: _selectedPort, skipCheck: _skipChipCheck);
    if (_service.flashStatus == FlashStatus.error) {
      return {'error': _service.flashMessage};
    }
    _eraseFirst = _skipChipCheck = false;
    _publish();
    return {};
  }

  /// 串口独占：检测/擦除/烧录前若采集进程仍在运行，先停止以释放串口。
  Future<void> _ensurePortFree() async {
    _resumeTarget = null;
    _paused = null;
    if (_service.running) {
      await _service.stop();
    }
  }

  Future<Map<String, dynamic>> _saveLog(List<DeviceLogFrame> rows) async {
    final text = _service.exportText(selection: rows);
    final uri = await FilePicker.saveFile(
      dialogTitle: '保存硬件设备日志',
      fileName: 'device_log_${DateTime.now().millisecondsSinceEpoch}.log',
      bytes: Uint8List.fromList(utf8.encode(text)),
      mimeType: 'text/plain',
    );
    if (uri == null) return {};
    _notify('日志已保存: ${uri.path}');
    return {'path': uri.path};
  }

  Future<File?> _chooseBinary(String title) async {
    final files = await FilePicker.pickFiles(
      dialogTitle: title,
      type: FileType.custom,
      allowedExtensions: ['bin'],
    );
    final path = files.firstOrNull?.path;
    return path == null ? null : File(path);
  }

  Future<Map<String, dynamic>> _inspectDevice({
    required bool offline,
    required bool rom,
  }) async {
    File? input;
    if (offline) {
      input = await _chooseBinary('选择从地址 0 开始的 Flash 备份');
      if (input == null || !mounted) return {};
    } else {
      if (!_ports.contains(_selectedPort)) return {'error': '请先选择可用串口'};
      final missing = _service.missingEnvironmentText(flash: true);
      if (missing.isNotEmpty) return {'error': missing};
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('读取设备 Flash？'),
          content: SizedBox(
            width: 380,
            child: Text(
              '$_selectedPort  ·  读取波特率 $_readBaud\n\n'
              '${rom ? "本次使用 ROM 小块读取，耗时更长，部分芯片不支持。\n\n" : ""}'
              '${_service.running ? "将停止当前日志采集。" : ""}读取会进入下载模式，可能使设备重启、网络断开。不会写入或擦除设备。\n\n'
              '完整快照可能含账号和网络配置。分析后临时文件会删除，快照保留在内存，直至清除或退出。',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('只读诊断'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return {};
      await _ensurePortFree();
      _preview = const {};
      _service.clearDeviceInfo();
    }
    if (!mounted) return {};
    try {
      await _service.diagnose(
        port: _selectedPort,
        baud: _readBaud,
        rom: rom,
        offline: input,
        reference: _reference,
      );
    } on StateError catch (error) {
      if (offline || !mounted) rethrow;
      final linkError = RegExp(
        r'invalid head of packet|serial noise|invalid SLIP|packet content transfer stopped|serial data stream stopped|corrupt data|digest mismatch|serial errors',
        caseSensitive: false,
      ).hasMatch(error.message);
      final lowerRate = linkError && _readBaud > 115200;
      final changeRate = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(linkError ? '串口数据传输异常' : 'Flash 读取失败'),
          scrollable: true,
          content: SizedBox(
            width: 440,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (linkError)
                  const Text('读取时串口数据包损坏或中断，无法据此判断固件是否损坏。请检查数据线和供电，尽量直连电脑。')
                else
                  const Text('请检查 USB 连接、串口占用和设备下载模式的读取权限。'),
                if (linkError && !rom && !lowerRate)
                  const Text('可在诊断页勾选「兼容读取」后手动重试。此模式较慢，部分芯片不支持。'),
                if (lowerRate)
                  const Text('可切换到 115200 后手动重新读取。仅修改诊断速度，不会自动连接设备。'),
                const SizedBox(height: 16),
                SelectableText(error.message),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: error.message));
                if (mounted) _notify('已复制错误详情');
              },
              child: const Text('复制详情'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('关闭'),
            ),
            if (lowerRate)
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('切换到 115200'),
              ),
          ],
        ),
      );
      if (mounted && changeRate == true) {
        final updated = _profiles.current.copyWith(readBaud: 115200);
        await _save(pending: updated);
        _profiles.commit(updated);
        _notify('读取波特率已切换到 115200');
      }
      return {};
    }
    if (!mounted) return {};
    final report = _service.diagnostics.report;
    if (report.isEmpty) {
      _notify('诊断已取消');
      return {};
    }
    await _journal.observe(report);
    _notify(_journal.error.isNotEmpty ? _journal.error : '分析完成，请查看诊断结果');
    return {};
  }

  Map<String, dynamic> get _logSummary => {
    'source': _service.port,
    'offline': _service.offline,
    'lines': _service.received,
    'issues': _service.issues.rows,
  };

  Future<Map<String, dynamic>> _saveDiagnostic(String? selection) async {
    final diag = _service.diagnostics;
    final exporting = selection == null;
    final bytes = exporting
        ? Uint8List.fromList(
            utf8.encode(
              const JsonEncoder.withIndent('  ').convert({
                'exported': DeviceJournal.now,
                'snapshot': diag.report,
                'logAnalysis': _logSummary,
                'note': '启动目标由分区和 OTA 记录推断，未验证实际启动。日志来源单独标注。',
              }),
            ),
          )
        : diag.backup(selection);
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final uri = await FilePicker.saveFile(
      dialogTitle: exporting ? '导出诊断报告' : '保存备份到可信位置',
      fileName: exporting
          ? 'diagnosis_$stamp.json'
          : 'flash_${selection}_$stamp.bin',
      bytes: bytes,
      mimeType: exporting ? 'application/json' : 'application/octet-stream',
    );
    if (uri != null) {
      _notify(exporting ? '已导出诊断报告' : '已保存备份（${bytes.length} 字节）');
    }
    return {};
  }

  Future<void> flushOnClose() async {
    await _service.diagnostics.cancel();
    await _journal.saved;
    _portTimer?.cancel();
    await _service.history.setEnabled(false);
    await _saveQueueFuture;
  }

  @override
  void dispose() {
    _portTimer?.cancel();
    _lifecycle.dispose();
    PythonEnvironment.shared.removeListener(_pythonChanged);
    unawaited(_service.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppWebView(
    assetPath: 'assets/device_log/index.html',
    state: _state(),
    onAction: _action,
  );
}

/// 路径由原生弹窗确认，网页只触发选择，不提供外部命令。
class _EsptoolDialog extends StatefulWidget {
  const _EsptoolDialog({required this.initialPath, required this.manual});
  final bool manual;
  final String initialPath;

  @override
  State<_EsptoolDialog> createState() => _EsptoolDialogState();
}

class _EsptoolDialogState extends State<_EsptoolDialog> {
  late final _path = TextEditingController(text: widget.initialPath);
  String? _error;
  bool _picking = false;

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  Future<void> _browse() async {
    setState(() => _picking = true);
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: '选择 esptool 或 esptool.py',
      );
      if (mounted && files.isNotEmpty && files.first.path != null) {
        _path.text = files.first.path!;
        _error = null;
      }
    } catch (error) {
      if (mounted) _error = '$error';
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  void _submit() {
    final path = _path.text.trim();
    if (path.isEmpty || !File(path).isAbsolute) {
      setState(() => _error = '请选择工具文件或粘贴完整路径');
      return;
    }
    final name = File(path).uri.pathSegments.last.toLowerCase();
    if (!const {'esptool', 'esptool.py', 'esptool.exe'}.contains(name)) {
      setState(() => _error = '请选择 esptool、esptool.exe 或 esptool.py 文件');
      return;
    }
    Navigator.pop(context, path);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('esptool 设置'),
    content: SizedBox(
      width: 540,
      child: TextField(
        autofocus: true,
        enabled: !_picking,
        controller: _path,
        onSubmitted: (_) => _submit(),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        decoration: InputDecoration(
          labelText: '工具文件完整路径',
          hintText: Platform.isWindows
              ? r'C:\Espressif\Scripts\esptool.exe'
              : '/opt/homebrew/bin/esptool',
          helperText:
              '支持 esptool、esptool.exe 和 esptool.py。仅选择可信工具，验证时会运行 version。',
          helperMaxLines: 3,
          errorText: _error,
          errorMaxLines: 3,
          suffixIcon: IconButton(
            tooltip: '浏览文件',
            icon: const Icon(Icons.folder_open),
            onPressed: _picking ? null : _browse,
          ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: _picking ? null : () => Navigator.pop(context, ''),
        child: Text(widget.manual ? '恢复自动查找' : '自动查找'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _picking ? null : _submit,
        child: const Text('验证并使用'),
      ),
    ],
  );
}
