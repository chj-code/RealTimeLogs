import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import '../app_process_registry.dart';
import '../app_support_paths.dart';
import '../console_log/console_log.dart';
import '../translation/translation_python.dart';
import 'device_log_history.dart';
import 'device_diagnostics.dart';
import 'serial_profiles.dart';

/// 一条设备日志（串口固件输出），独立于手机 App 日志体系。
class DeviceLogFrame {
  DeviceLogFrame({
    required this.seq,
    required this.time,
    required this.raw,
    required this.level,
    required this.tag,
    required this.text,
    required this.metrics,
    this.noiseBytes = 0,
    this.noiseHex = '',
    this.bytesHex = '',
  });

  final int seq;
  final String time;
  final String raw;
  final String level;
  final String tag;
  final String text;
  final Map<String, int> metrics;

  /// 噪声以 [XX] 十六进制呈现、其余文本正常解码的版本，供 UI 切换显示。
  final int noiseBytes;
  final String noiseHex;
  final String bytesHex;

  Map<String, dynamic> toJson() => {
    'seq': seq,
    'time': time,
    'raw': raw,
    'level': level,
    'tag': tag,
    'text': text,
    'metrics': metrics,
    if (noiseBytes > 0) 'noiseBytes': noiseBytes,
    'noiseHex': noiseHex,
    'bytesHex': bytesHex,
  };
}

/// 串口桥接子进程状态。
enum DeviceLogStatus { idle, starting, running, stopping, error }

/// 固件烧录状态。
enum FlashStatus { idle, reading, detecting, preview, flashing, done, error }

/// 环境依赖的快捷安装状态。
enum EnvInstallStatus { idle, installing, done, error }

/// 管理 device_log_bridge.py 子进程的生命周期与数据流。
///
/// 设计要点：
/// - stdout 只走 JSON 行协议，stderr 只做诊断，二者严格分离。
/// - 日志缓冲有上限，避免高频串口输出把内存和 WebView 撑爆。
/// - 桥接脚本随构建产物分发到 App Support 目录，不依赖仓库源码路径。
class DeviceLogService {
  DeviceLogService({
    void Function()? onChanged,
    Directory? historyDirectory,
    this.journal,
  }) : history = DeviceLogHistory(root: historyDirectory, onError: onChanged),
       _onChanged = onChanged ?? (() {});

  final DeviceJournal? journal;
  final diagnostics = DeviceDiagnostics();
  final issues = BootIssues();
  Map<String, dynamic>? _flashEntry;
  Future<void> diagnose({
    required String port,
    required int baud,
    bool rom = false,
    File? offline,
    File? reference,
  }) async {
    if (offline == null && (running || flashStatus == FlashStatus.flashing)) {
      throw StateError('串口正在使用');
    }
    final command = await TranslationPython.command('python3');
    final script = await _ensureScript();
    await diagnostics.read(
      command: [...command, script.path],
      environment: _env,
      port: port,
      baud: baud,
      rom: rom,
      offline: offline,
      reference: reference,
      changed: _onChanged,
    );
  }

  Future<void> compareSnapshot(File reference) async {
    final snapshot = diagnostics.bytes;
    if (diagnostics.busy || snapshot == null) throw StateError('请先读取或导入快照');
    final command = await TranslationPython.command('python3');
    final script = await _ensureScript();
    final process = await Process.start(command.first, [
      ...command.skip(1),
      script.path,
      '--compare-stdin',
      '--reference',
      reference.path,
    ], environment: _env);
    AppProcessRegistry.instance.register(process, 'comparison');
    try {
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.drain<void>();
      final result = await (
        output,
        errors,
        process.exitCode,
        process.stdin
            .addStream(Stream.value(snapshot))
            .then((_) => process.stdin.close()),
      ).wait.timeout(const Duration(minutes: 2));
      if (result.$3 != 0) throw StateError('无法比对，请检查固件文件和 Python 环境');
      final info = jsonDecode(result.$1) as Map;
      if (!identical(snapshot, diagnostics.bytes) ||
          info['type'] != 'comparison' ||
          info['sha256'] != diagnostics.report['sha256']) {
        throw StateError('快照已变化，请重新比对');
      }
      diagnostics.report['comparison'] = info['comparison'];
      _onChanged();
    } on TimeoutException {
      process.kill();
      throw StateError('本地比对超时，请检查固件文件是否可读取');
    } finally {
      AppProcessRegistry.instance.unregister(process.pid);
    }
  }

  void _finishRecord(String result) {
    final entry = _flashEntry;
    _flashEntry = null;
    if (entry == null || journal == null) return;
    unawaited(
      journal!.record({...entry, 'result': result}).then((_) => _onChanged()),
    );
  }

  static const _scriptAsset = 'tool/device_log_bridge.py';
  static const _maxFrames = 4000;

  final void Function() _onChanged;
  Process? _process;
  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  bool _closing = false;
  int _session = 0;
  Completer<void>? _opening;
  Timer? _frameTimer;
  int _nextSeq = 0;

  final List<DeviceLogFrame> _frames = [];
  final DeviceLogHistory history;
  int _lastCount = 0;
  int byteRate = 0, _bytes = 0;
  bool _hasInput = false;
  bool get noInput => running && !_hasInput && (_rateTimer?.tick ?? 0) >= 5;
  int _sendId = 0;
  Completer<int>? _sending;
  bool offline = false;

  Future<int> send(
    String text, {
    required bool hex,
    required String ending,
  }) async {
    final process = _process;
    if (!running || process == null) throw StateError('串口未连接');
    if (_sending != null) throw StateError('正在发送，请稍候');
    if (text.length > 16384) throw StateError('发送内容过长');
    final result = _sending = Completer<int>();
    try {
      process.stdin.add(
        utf8.encode(
          '${jsonEncode({'text': text, 'hex': hex, 'ending': ending, 'id': ++_sendId})}\n',
        ),
      );
      return await result.future.timeout(const Duration(seconds: 4));
    } finally {
      _sending = null;
    }
  }

  Future<void> importLog(File file, String encoding) async {
    if (running) throw StateError('请先停止采集');
    if (await file.length() > 128 * 1024 * 1024) {
      throw StateError('文件超过 128 MB');
    }
    final script = await _ensureScript();
    final command = await TranslationPython.command('python3');
    final result = await _runBridge(command, [
      script.path,
      '--import-log',
      file.path,
      '--encoding',
      encoding,
    ]);
    final lines = const LineSplitter().convert(result.stdout as String);
    if (result.exitCode != 0 || lines.isEmpty) throw StateError('无法读取日志或文件为空');
    await stop();
    issues.clear();
    _frames.clear();
    _received = _lastCount = _parseErrors = 0;
    _error = '';
    offline = true;
    _port = file.uri.pathSegments.last;
    _baud = 0;
    for (final line in lines) {
      _onLine(line, _port, 0);
    }
    _onChanged();
  }

  double rate = 0;
  Timer? _rateTimer;

  void _beginSession() {
    issues.clear();
    _frames.clear();
    _received = _lastCount = _parseErrors = 0;
    offline = false;
    byteRate = _bytes = 0;
    _hasInput = false;
    unawaited(history.finish());
    _rateTimer?.cancel();
    rate = 0;
    _rateTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!running) {
        timer.cancel();
        return;
      }
      rate = (_received - _lastCount).toDouble();
      _lastCount = _received;
      byteRate = _bytes;
      _bytes = 0;
      _onChanged();
    });
  }

  DeviceLogStatus _status = DeviceLogStatus.idle;
  String _port = '';
  int _baud = 115200;
  String _error = '';
  String _python = '';
  Map<String, dynamic> _envCheck = const {};
  bool _checkingEnv = false;
  // 只持久化用户指定的路径，自动模式每次检测时重新匹配。
  String esptoolPath = '';

  // ---- 环境快捷安装 ----
  Process? _installProcess;
  StreamSubscription<String>? _installStdoutSub;
  StreamSubscription<String>? _installStderrSub;
  bool _installClosing = false;
  EnvInstallStatus _installStatus = EnvInstallStatus.idle;
  String _installTarget = '';
  String _installMessage = '';
  final List<String> _installOutput = [];

  int _received = 0;
  int _parseErrors = 0;

  // ---- 固件烧录 ----
  Process? _flashProcess;
  StreamSubscription<String>? _flashStdoutSub;
  StreamSubscription<String>? _flashStderrSub;
  bool _flashClosing = false;
  String? _confirmedFlashMessage;
  FlashStatus _flashStatus = FlashStatus.idle;
  Map<String, dynamic> _firmwareInfo = const {};
  Map<String, dynamic> _chipInfo = const {};
  Map<String, dynamic> _deviceInfo = const {};
  bool _readingDeviceInfo = false;
  String _deviceInfoError = '';
  num _flashPercent = 0;
  String _flashMessage = '';
  final List<String> _flashOutput = [];
  String _flashCommand = '';
  String _flashOp = 'flash'; // 'flash' 烧录 | 'erase' 擦除，用于区分进度文案

  DeviceLogStatus get status => _status;
  String get port => _port;
  int get baud => _baud;
  String get error => _error;
  String get python => _python;
  Map<String, dynamic> get environment => _envCheck;
  bool get checkingEnv => _checkingEnv;
  EnvInstallStatus get installStatus => _installStatus;
  String get installTarget => _installTarget;
  String get installMessage => _installMessage;
  List<String> get installOutput => List.unmodifiable(_installOutput);
  bool get running => _status == DeviceLogStatus.running;
  List<DeviceLogFrame> get frames => List.unmodifiable(_frames);
  int get received => _received;
  int get parseErrors => _parseErrors;

  FlashStatus get flashStatus => _flashStatus;
  Map<String, dynamic> get firmwareInfo => _firmwareInfo;
  Map<String, dynamic> get chipInfo => _chipInfo;
  Map<String, dynamic> get deviceInfo => _deviceInfo;
  bool get readingDeviceInfo => _readingDeviceInfo;
  String get deviceInfoError => _deviceInfoError;
  num get flashPercent => _flashPercent;
  String get flashMessage => _flashMessage;
  List<String> get flashOutput => List.unmodifiable(_flashOutput);
  String get flashCommand => _flashCommand;
  String get flashOp => _flashOp;
  bool get canCancelFlash =>
      _flashStatus == FlashStatus.flashing &&
      _flashProcess != null &&
      _confirmedFlashMessage == null &&
      !_flashClosing;
  bool get canCancelInstall =>
      _installStatus == EnvInstallStatus.installing &&
      _installProcess != null &&
      !_installClosing;

  /// 桥接脚本的落地路径：从 assets 解包到 App Support 目录。
  Future<File>? _script;
  Future<File> _ensureScript() async {
    final pending = _script ??= _extractScript();
    try {
      return await pending;
    } catch (_) {
      if (identical(_script, pending)) _script = null;
      rethrow;
    }
  }

  Future<File> _extractScript() async {
    final data = await rootBundle.load(_scriptAsset);
    return installBridge(
      AppSupportPaths.directory('tools'),
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  /// 独立硬件窗口和主窗口可能同时启动。先在同一卷写完整文件，再原子发布。
  /// 不同版本使用各自的文件名，避免升级时改写仍在运行的脚本。
  static Future<File> installBridge(Directory tools, List<int> bytes) async {
    final digest = sha256.convert(bytes);
    final target = File.fromUri(
      tools.uri.resolve('device_log_bridge_$digest.py'),
    );
    Future<bool> ready() async =>
        await target.exists() &&
        sha256.convert(await target.readAsBytes()) == digest;
    if (await ready()) return target;
    await tools.create(recursive: true);
    final stage = await tools.createTemp('bridge-');
    try {
      final script = File.fromUri(stage.uri.resolve('bridge.py'));
      await script.writeAsBytes(bytes, flush: true);
      if (!await ready()) {
        try {
          await script.rename(target.path);
        } on FileSystemException {
          // Windows 可能拒绝替换另一进程刚发布并已打开的文件。
          if (!await ready()) rethrow;
        }
      }
      return target;
    } finally {
      await stage.delete(recursive: true);
    }
  }

  Map<String, String> get _env {
    final esp = _envCheck['esptool'] as Map?;
    // 将当前检测结果固定到后续每个桥接进程，防止预演与执行使用不同工具。
    return {
      ...Platform.environment,
      ...TranslationPython.environment,
      'FAC_ESPTOOL_PATH': esp?['module'] == true
          ? '@module'
          : esp?['path'] as String? ?? esptoolPath,
      'FAC_ESPTOOL_VERSION': esp?['version'] as String? ?? '',
    };
  }

  Future<ProcessResult> _runBridge(
    List<String> command,
    List<String> args, {
    String? probePath,
  }) => Process.run(
    command.first,
    [...command.skip(1), ...args],
    environment: {
      ..._env,
      if (probePath != null) ...{
        'FAC_ESPTOOL_PATH': probePath,
        'FAC_ESPTOOL_VERSION': '',
      },
    },
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );

  String get _platformName => Platform.isWindows
      ? 'Windows'
      : Platform.isMacOS
      ? 'macOS'
      : 'Linux';

  String get _pythonHint {
    if (Platform.isWindows) {
      return '安装 Python 3.12+（python.org），勾选 Add Python to PATH 后重启 App；'
          '也可选择 Install for all users';
    }
    if (Platform.isMacOS) {
      return '安装 Python 3.12+：执行 brew install python@3.12，'
          '或从 python.org 下载官方 pkg 安装；完成后重启 App';
    }
    return '安装 Python 3.12+ 后重启 App';
  }

  /// 检测脚本所需环境。Python 解释器完全不可用时也返回完整结构，
  /// 保证 UI 能给出明确的安装指引，而不是只显示一条异常。
  Future<Map<String, dynamic>> checkEnvironment() async {
    _envCheck = await _probeEnvironment(esptoolPath);
    _onChanged();
    return _envCheck;
  }

  /// 先试运行 version，失败时保留当前有效的选择。空路径表示恢复自动查找。
  Future<String> selectEsptool(String path) async {
    if (_checkingEnv ||
        _flashStatus == FlashStatus.flashing ||
        _installStatus == EnvInstallStatus.installing) {
      return '正在使用烧录工具，请稍后重试';
    }
    if (path.isNotEmpty && !File(path).isAbsolute) return '请填写 esptool 的完整路径';
    final result = await _probeEnvironment(path);
    final esp = result['esptool'] as Map?;
    if (path.isNotEmpty && esp?['ok'] != true) {
      _onChanged();
      return '${result['error'] ?? esp?['detail'] ?? '无法验证 esptool'}';
    }
    esptoolPath = path;
    _envCheck = result;
    clearDeviceInfo();
    _onChanged();
    return '';
  }

  Future<Map<String, dynamic>> _probeEnvironment(String path) async {
    final python = PythonEnvironment.shared;
    if (python.loaded && python.path.isEmpty) {
      return _fallbackEnvironment(
        python.error.isEmpty ? '请在顶部配置 Python 环境' : python.error,
      );
    }
    _checkingEnv = true;
    _onChanged();
    try {
      final command = await TranslationPython.command('python3');
      final script = await _ensureScript();
      final result = await _runBridge(command, [
        script.path,
        '--check-env',
      ], probePath: path).timeout(const Duration(seconds: 40));
      final stdout = '${result.stdout}'.trim();
      Map<String, dynamic>? decoded;
      if (stdout.isNotEmpty) {
        try {
          decoded = jsonDecode(stdout) as Map<String, dynamic>;
        } catch (_) {}
      }
      if (decoded != null && decoded['type'] == 'env') return decoded;
      final stderr = '${result.stderr}'.trim();
      return _fallbackEnvironment(stderr.isEmpty ? '环境检测失败' : stderr);
    } on TimeoutException {
      return _fallbackEnvironment('环境检测超时，请检查 Python 和 esptool 路径后重试');
    } catch (error) {
      // 未配置或已失效的共享解释器由顶部设置入口处理。
      if (error is StateError && python.loaded && python.version.isEmpty) {
        return _fallbackEnvironment(error.message);
      }
      ConsoleLog.e('device-log', '环境检测异常', data: error);
      return _fallbackEnvironment('$error');
    } finally {
      _checkingEnv = false;
    }
  }

  Map<String, dynamic> _fallbackEnvironment(String reason) => {
    'type': 'env',
    'platform': _platformName,
    'error': reason,
    'python': {
      'ok': false,
      'required': true,
      'detail': reason,
      'hint': _pythonHint,
      'neededFor': '全部功能',
    },
    'pyserial': {
      'ok': false,
      'required': Platform.isWindows,
      'detail': 'Python 不可用，无法检测',
      'hint': 'python -m pip install pyserial',
      'neededFor': '串口枚举与读取',
    },
    'esptool': {
      'ok': false,
      'required': false,
      'detail': 'Python 不可用，无法检测',
      'hint': 'python -m pip install esptool',
      'neededFor': '固件烧录',
    },
    'basicOk': false,
    'flashOk': false,
    'allOk': false,
  };

  /// 生成缺失环境的中文提示（含安装命令）。未检测或已就绪时返回空串。
  String missingEnvironmentText({bool flash = false}) {
    if (_envCheck.isEmpty) return '';
    final parts = <String>[];
    final py = _envCheck['python'] as Map?;
    if (py != null && py['ok'] != true) {
      return '${py['detail'] ?? _pythonHint}';
    }
    final ps = _envCheck['pyserial'] as Map?;
    if (ps != null && ps['ok'] != true && ps['required'] == true) {
      parts.add(
        '缺少 pyserial：${ps['hint'] ?? 'python -m pip install pyserial'}',
      );
    }
    if (flash) {
      final esp = _envCheck['esptool'] as Map?;
      if (esp != null && esp['ok'] != true) {
        parts.add('${esp['detail'] ?? '请在「环境设置」中选择 esptool 工具路径'}');
      }
    }
    return parts.join('\n');
  }

  /// 通过当前解释器安装 pip 依赖。target 来自 WebView，必须走白名单。
  Future<void> installDependency(String target, {bool recheck = true}) async {
    final package = switch (target) {
      'pyserial' => 'pyserial',
      'esptool' => 'esptool',
      _ => '',
    };
    if (package.isEmpty) {
      _installStatus = EnvInstallStatus.error;
      _installMessage = '不支持的依赖项: $target';
      _onChanged();
      return;
    }
    if (_installStatus == EnvInstallStatus.installing) return;
    await _stopInstallProcess();
    _installTarget = package;
    _installOutput.clear();
    _installStatus = EnvInstallStatus.installing;
    _installMessage = '正在安装 $package…';
    _onChanged();
    try {
      final command = await TranslationPython.command('python3');
      // 用同一个解释器安装，避免装进另一个 Python 环境。
      final args = <String>[
        ...command.skip(1),
        '-m',
        'pip',
        'install',
        package,
        '--disable-pip-version-check',
      ];
      final process = await Process.start(
        command.first,
        args,
        environment: _env,
      );
      AppProcessRegistry.instance.register(process, 'env-install');
      _installProcess = process;
      _installClosing = false;
      _onChanged();

      void collect(String line) {
        if (line.trim().isEmpty) return;
        _installOutput.add(line);
        if (_installOutput.length > 200) {
          _installOutput.removeRange(0, _installOutput.length - 200);
        }
        _onChanged();
      }

      _installStdoutSub = const Utf8Decoder()
          .bind(process.stdout)
          .transform(const LineSplitter())
          .listen(collect, onError: _onInstallError);
      _installStderrSub = const Utf8Decoder()
          .bind(process.stderr)
          .transform(const LineSplitter())
          .listen(collect, onError: _onInstallError);

      final code = await process.exitCode;
      AppProcessRegistry.instance.unregister(process.pid);
      if (_installClosing) return;
      _installProcess = null;
      _installStdoutSub = null;
      _installStderrSub = null;
      if (code == 0) {
        _installStatus = EnvInstallStatus.done;
        _installMessage = '$package 安装完成';
        _onChanged();
        if (recheck) await checkEnvironment();
      } else {
        _installStatus = EnvInstallStatus.error;
        _installMessage = '$package 安装失败（退出码 $code），请查看输出';
      }
    } catch (error) {
      _installStatus = EnvInstallStatus.error;
      _installMessage = '启动安装失败: $error';
      ConsoleLog.e('device-log', '安装依赖失败', data: error);
    }
    _onChanged();
  }

  /// 批量安装当前检测到的所有 pip 依赖，最后统一复检一次。
  Future<void> installAll() async {
    if (_installStatus == EnvInstallStatus.installing) return;
    final targets = <String>[];
    final ps = _envCheck['pyserial'] as Map?;
    final esp = _envCheck['esptool'] as Map?;
    if (ps?['required'] == true && ps?['ok'] != true) targets.add('pyserial');
    if (esptoolPath.isEmpty && esp != null && esp['ok'] != true) {
      targets.add('esptool');
    }
    if (targets.isEmpty) {
      _installStatus = EnvInstallStatus.done;
      _installMessage = '没有需要安装的 pip 依赖';
      _onChanged();
      return;
    }
    for (final target in targets) {
      await installDependency(target, recheck: false);
      if (_installStatus != EnvInstallStatus.done) return;
    }
    await checkEnvironment();
  }

  void _onInstallError(Object error) {
    _installStatus = EnvInstallStatus.error;
    _installMessage = '安装进程异常: $error';
    ConsoleLog.e('device-log', '安装进程异常', data: error);
    _onChanged();
  }

  Future<void> cancelInstall() async {
    if (!canCancelInstall) return;
    await _stopInstallProcess();
    _installStatus = EnvInstallStatus.idle;
    _installMessage = '安装已取消';
    _onChanged();
  }

  Future<void> _stopInstallProcess() async {
    final process = _installProcess;
    if (process == null) return;
    _installClosing = true;
    await _installStdoutSub?.cancel();
    await _installStderrSub?.cancel();
    _installStdoutSub = null;
    _installStderrSub = null;
    try {
      process.kill();
    } catch (_) {}
    await process.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () => -1,
    );
    AppProcessRegistry.instance.unregister(process.pid);
    _installProcess = null;
    _installClosing = false;
  }

  /// 打开 Python 官方下载页。系统级安装需要用户确认，不做静默执行。
  Future<String> openInstallGuide() async {
    final url = Platform.isWindows
        ? 'https://www.python.org/downloads/windows/'
        : Platform.isMacOS
        ? 'https://www.python.org/downloads/macos/'
        : 'https://www.python.org/downloads/';
    try {
      final cmd = Platform.isWindows
          ? ['cmd', '/c', 'start', '', url]
          : Platform.isMacOS
          ? ['open', url]
          : ['xdg-open', url];
      final result = await Process.run(cmd.first, cmd.skip(1).toList());
      if (result.exitCode == 0) return url;
      return '打开浏览器失败（退出码 ${result.exitCode}），请手动访问 $url';
    } catch (error) {
      return '打开浏览器失败: $error，请手动访问 $url';
    }
  }

  /// 解析固件镜像信息（不需连接设备）。返回固件字段 + error。
  Future<Map<String, dynamic>> parseFirmware(String path) async {
    _firmwareInfo = const {};
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      final result = await _runBridge(command, [
        script.path,
        '--firmware-info',
        path,
      ]);
      final line = '${result.stdout}'.trim();
      if (line.isNotEmpty) {
        try {
          final decoded = jsonDecode(line) as Map<String, dynamic>;
          if (decoded['ok'] == true) {
            _firmwareInfo = decoded;
            return {...decoded, 'error': ''};
          }
          return {'error': '${decoded['error'] ?? '解析失败'}'};
        } catch (_) {}
      }
      return {
        'error': '${result.stderr}'.trim().isEmpty
            ? '解析固件失败'
            : '${result.stderr}'.trim(),
      };
    } catch (error) {
      ConsoleLog.e('device-log', '解析固件异常', data: error);
      return {'error': '$error'};
    }
  }

  void clearDeviceInfo() {
    _chipInfo = const {};
    _deviceInfo = const {};
    _deviceInfoError = '';
  }

  /// 读取连接设备的芯片型号。返回芯片字段 + error。
  Future<Map<String, dynamic>> detectChip(String port) async {
    _chipInfo = const {};
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      final result = await _runBridge(command, [
        script.path,
        '--detect-chip',
        '-p',
        port,
      ]).timeout(const Duration(seconds: 60));
      final line = '${result.stdout}'.trim();
      if (line.isNotEmpty) {
        try {
          final decoded = jsonDecode(line) as Map<String, dynamic>;
          if (decoded['ok'] == true) {
            _chipInfo = decoded;
            return {...decoded, 'error': ''};
          }
          return {'error': '${decoded['error'] ?? '检测失败'}'};
        } catch (_) {}
      }
      return {
        'error': '${result.stderr}'.trim().isEmpty
            ? '检测芯片失败'
            : '${result.stderr}'.trim(),
      };
    } catch (error) {
      ConsoleLog.e('device-log', '检测芯片异常', data: error);
      return {'error': '$error'};
    }
  }

  /// 读取设备侧信息（芯片/Flash/MAC/SFDP/安全配置），只读不写。
  /// 逐条调用 esptool，耗时较长（约十几秒），需确保串口未被实时采集占用。
  Future<Map<String, dynamic>> readDeviceInfo(
    String port, {
    int baud = 115200,
  }) async {
    if (_readingDeviceInfo) {
      return {'error': '正在读取设备信息，请稍候'};
    }
    _readingDeviceInfo = true;
    _deviceInfo = const {};
    _deviceInfoError = '';
    _onChanged();
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      final result = await _runBridge(command, [
        script.path,
        '--device-info',
        '-p',
        port,
        '-b',
        '$baud',
      ]).timeout(const Duration(seconds: 180));
      final line = '${result.stdout}'.trim();
      if (line.isNotEmpty) {
        try {
          final decoded = jsonDecode(line) as Map<String, dynamic>;
          if (decoded['ok'] == true) {
            _deviceInfo = decoded;
            if (decoded['chip'] case final Map chip) {
              if (chip['ok'] == true) {
                _chipInfo = Map<String, dynamic>.from(chip);
              }
            }
            return {...decoded, 'error': ''};
          }
          final err = '${decoded['error'] ?? '读取失败'}';
          _deviceInfoError = err;
          return {'error': err};
        } catch (_) {}
      }
      final err = '${result.stderr}'.trim().isEmpty
          ? '读取设备信息失败'
          : '${result.stderr}'.trim();
      _deviceInfoError = err;
      return {'error': err};
    } catch (error) {
      ConsoleLog.e('device-log', '读取设备信息异常', data: error);
      _deviceInfoError = '$error';
      return {'error': '$error'};
    } finally {
      _readingDeviceInfo = false;
      _onChanged();
    }
  }

  /// 预演烧录：只校验芯片并生成命令，不写入。
  Future<Map<String, dynamic>> previewFlash({
    required String port,
    required String path,
    required int baud,
    required String address,
    required bool skipCheck,
    required bool eraseFirst,
  }) async {
    return _runFlashOnce(
      baud: baud,
      port: port,
      path: path,
      address: address,
      eraseFirst: eraseFirst,
      skipCheck: skipCheck,
    );
  }

  /// 真正烧录：启动长驻子进程，进度通过 onChanged 推送给 UI。
  Future<void> startFlash({
    required String port,
    required String path,
    required int baud,
    required String address,
    required bool skipCheck,
    bool eraseFirst = false,
    required String expectedHash,
  }) async {
    final args = <String>[
      '--flash',
      path,
      '-p',
      port,
      '--baud',
      '$baud',
      '--address',
      address,
      '--expected-hash',
      expectedHash,
    ];
    if (eraseFirst) args.add('--erase-first');
    if (skipCheck) args.add('--skip-chip-check');
    args.add('--yes');
    await _startFlashCommand(args, op: 'flash', preparing: '正在准备烧录…');
  }

  /// 仅擦除整片 Flash：复用烧录进程管理与进度通道，不写入固件。
  Future<void> startErase({
    required String port,
    bool skipCheck = false,
  }) async {
    final args = <String>['--erase', '-p', port];
    if (skipCheck) args.add('--skip-chip-check');
    args.add('--yes');
    await _startFlashCommand(args, op: 'erase', preparing: '正在准备擦除 Flash…');
  }

  /// 启动烧录/擦除子进程的通用实现（进度帧协议相同，仅文案区分）。
  Future<void> _startFlashCommand(
    List<String> scriptArgs, {
    required String op,
    required String preparing,
  }) async {
    if (_flashStatus == FlashStatus.flashing) return;
    await _stopFlashProcess();
    _flashOutput.clear();
    _flashPercent = 0;
    _confirmedFlashMessage = null;
    _flashMessage = preparing;
    _flashCommand = '';
    _flashOp = op;
    String arg(String flag) => scriptArgs[scriptArgs.indexOf(flag) + 1];
    _flashEntry = {
      'op': op,
      'port': arg('-p'),
      if (op == 'flash') ...{
        'file': File(arg('--flash')).uri.pathSegments.last,
        'address': arg('--address'),
        'baud': arg('--baud'),
        'sha256': arg('--expected-hash'),
        'eraseFirst': scriptArgs.contains('--erase-first'),
      },
    };
    _flashStatus = FlashStatus.flashing;
    _onChanged();
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      final args = <String>[
        ...command.skip(1),
        script.path,
        ...scriptArgs,
        '--managed',
      ];
      final process = await Process.start(
        command.first,
        args,
        environment: _env,
      );
      AppProcessRegistry.instance.register(process, 'flash');
      _flashProcess = process;
      _flashClosing = false;
      _onChanged();
      final outputDone = Completer<void>();
      _flashStdoutSub = const Utf8Decoder()
          .bind(process.stdout)
          .transform(const LineSplitter())
          .listen(
            _onFlashLine,
            onError: _onFlashError,
            onDone: outputDone.complete,
          );
      _flashStderrSub = const Utf8Decoder()
          .bind(process.stderr)
          .transform(const LineSplitter())
          .listen(
            (line) => ConsoleLog.w('device-log/flash', line),
            onError: _onFlashError,
          );
      unawaited(
        process.exitCode.then((code) async {
          AppProcessRegistry.instance.unregister(process.pid);
          // 退出通知可能先于最后一条标准输出，先等待读完桥接器的结果。
          if (_flashClosing || !identical(_flashProcess, process)) return;
          await outputDone.future;
          if (identical(_flashProcess, process)) _onFlashExit(code);
        }),
      );
    } catch (error) {
      _flashStatus = FlashStatus.error;
      _flashMessage = '$error';
      _finishRecord('失败');
      ConsoleLog.e('device-log', '启动烧录/擦除失败', data: error);
      _onChanged();
    }
  }

  /// 一次性执行烧录命令（用于预演），收集单行 JSON 结果。
  Future<Map<String, dynamic>> _runFlashOnce({
    required String port,
    required String path,
    required int baud,
    required String address,
    required bool eraseFirst,
    required bool skipCheck,
  }) async {
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      final args = <String>[
        script.path,
        '--flash',
        path,
        '-p',
        port,
        '--baud',
        '$baud',
        '--address',
        address,
      ];
      if (skipCheck) args.add('--skip-chip-check');
      if (eraseFirst) args.add('--erase-first');
      final result = await _runBridge(
        command,
        args,
      ).timeout(const Duration(seconds: 180));
      // 取最后一条 JSON 帧作为结论
      final lines = '${result.stdout}'
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
      for (final line in lines.reversed) {
        try {
          final decoded = jsonDecode(line) as Map<String, dynamic>;
          final type = decoded['type'];
          if (type == 'chip_mismatch' || type == 'flash_error') {
            return {
              'error': '${decoded['message'] ?? '烧录失败'}',
              'frame': decoded,
            };
          }
          if (type == 'flash_preview') {
            if (decoded['device'] case final Map device) {
              _chipInfo = Map<String, dynamic>.from(device);
            }
            return {...decoded, 'error': ''};
          }
          if (type == 'flash_done') return {...decoded, 'error': ''};
        } catch (_) {}
      }
      return {
        'error': '${result.stderr}'.trim().isEmpty
            ? '烧录失败'
            : '${result.stderr}'.trim(),
      };
    } catch (error) {
      ConsoleLog.e('device-log', '烧录异常', data: error);
      return {'error': '$error'};
    }
  }

  void _onFlashLine(String line) {
    if (_flashClosing ||
        _flashStatus != FlashStatus.flashing ||
        line.trim().isEmpty) {
      return;
    }
    Map<String, dynamic> data;
    try {
      data = jsonDecode(line) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final type = data['type'] as String?;
    // 擦除与烧录共用帧协议，以 op 区分文案；帧未带 op 时回退到本次操作类型。
    final op = '${data['op'] ?? _flashOp}';
    final isErase = op == 'erase';
    final verb = isErase ? '擦除' : '烧录';
    if (type == 'flash_start') {
      ConsoleLog.i(
        'device-log/flash',
        '开始$verb',
        data: {
          'file': data['firmware'],
          'imageType': data['image_type'],
          'address': data['address'],
          'eraseFirst': data['eraseFirst'],
          'phase': data['phase'],
        },
      );
      _flashCommand = '${data['command'] ?? ''}';
      _flashMessage = isErase || data['phase'] == 'erase' ? '正在擦除…' : '正在准备写入…';
      _onChanged();
      return;
    }
    if (type == 'flash_output') {
      final text = '${data['line'] ?? ''}';
      _flashOutput.add(text);
      if (_flashOutput.length > 200) {
        _flashOutput.removeRange(0, _flashOutput.length - 200);
      }
      final pct = data['percent'];
      if (pct is num && pct >= 0 && pct <= 100) {
        _flashPercent = pct;
        _flashMessage = pct == 100 ? '写入完成，等待校验结果…' : '正在写入…';
      }
      _onChanged();
      return;
    }
    if (type == 'chip_info') {
      final dev = data['device'] as Map? ?? const {};
      if (dev['ok'] == true) {
        _chipInfo = Map<String, dynamic>.from(dev);
        _flashEntry?['chip'] = dev['chip_name'];
        _flashEntry?['mac'] = dev['mac'];
      }
      _onChanged();
      return;
    }
    if (type == 'flash_warning') {
      _flashMessage = '${data['message'] ?? ''}';
      _onChanged();
      return;
    }
    if (type == 'flash_done') {
      _confirmedFlashMessage = '${data['message'] ?? '$verb完成'}';
      _flashMessage = '正在确认$verb结果…';
      _onChanged();
      return;
    }
    if (type == 'flash_error' || type == 'chip_mismatch') {
      _flashStatus = FlashStatus.error;
      _flashMessage = '${data['message'] ?? '烧录失败'}';
      _finishRecord('失败');
      ConsoleLog.e('device-log/flash', _flashMessage);
      _onChanged();
    }
  }

  void _onFlashError(Object error) {
    if (_flashClosing) return;
    _flashStatus = FlashStatus.error;
    _flashMessage = '烧录进程异常: $error';
    _finishRecord('失败');
    ConsoleLog.e('device-log', '烧录进程异常', data: error);
    _onChanged();
  }

  void _onFlashExit(int code) {
    if (_flashClosing) return;
    if (_flashStatus == FlashStatus.flashing) {
      final verb = _flashOp == 'erase' ? '擦除' : '烧录';
      final confirmed = _confirmedFlashMessage;
      if (code == 0 && confirmed != null) {
        _flashStatus = FlashStatus.done;
        _flashPercent = 100;
        _flashMessage = confirmed;
        _finishRecord('成功');
      } else {
        _flashStatus = FlashStatus.error;
        _flashMessage = code == 0
            ? '未收到$verb完成确认，请核对设备状态'
            : '$verb失败（退出码 $code）';
        _finishRecord('失败');
      }
      ConsoleLog.i('device-log', '$verb进程结束', data: 'code=$code');
      _onChanged();
    }
  }

  Future<void> _stopFlashProcess() async {
    final process = _flashProcess;
    if (process == null) return;
    _flashClosing = true;
    try {
      // stdin 关闭通知桥接器先结束实际占用串口的 esptool，再回收桥接器。
      await process.stdin.close();
      await process.exitCode.timeout(const Duration(seconds: 8));
      await _flashStdoutSub?.cancel();
      await _flashStderrSub?.cancel();
      _flashStdoutSub = null;
      _flashStderrSub = null;
      AppProcessRegistry.instance.unregister(process.pid);
      _flashProcess = null;
    } finally {
      _flashClosing = false;
    }
  }

  Future<void> cancelFlash() async {
    if (!canCancelFlash) return;
    final verb = _flashOp == 'erase' ? '擦除' : '烧录';
    _flashMessage = '正在取消$verb…';
    final stopped = _stopFlashProcess();
    _onChanged();
    try {
      await stopped;
    } on TimeoutException {
      _flashMessage = '尚未确认工具已停止，请等待或重试取消';
      _onChanged();
      throw StateError(_flashMessage);
    }
    _flashStatus = FlashStatus.idle;
    _flashPercent = 0;
    _finishRecord('取消');
    _flashMessage = '$verb已取消，请核对设备状态';
    _onChanged();
  }

  /// 重置烧录状态，准备下一次。
  void resetFlash() {
    _flashStatus = FlashStatus.idle;
    _flashPercent = 0;
    _flashMessage = '';
    _flashOutput.clear();
    _flashCommand = '';
    _firmwareInfo = const {};
    _chipInfo = const {};
    _onChanged();
  }

  /// 扫描 USB 设备树与串口详情。返回 scan 数据 + error。
  Future<Map<String, dynamic>> scanDevices() async {
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      final result = await _runBridge(command, [
        script.path,
        '--scan',
      ]).timeout(const Duration(seconds: 30));
      final stdout = '${result.stdout}'.trim();
      if (stdout.isNotEmpty) {
        try {
          final decoded = jsonDecode(stdout) as Map;
          final message = '${decoded['message'] ?? ''}'.trim();
          if (message.isNotEmpty) {
            return {'error': message};
          }
          if (decoded['type'] == 'scan') {
            return {...decoded, 'error': ''};
          }
        } catch (_) {
          // 非 JSON 输出则回退到 stderr。
        }
      }
      final detail = '${result.stderr}'.trim();
      return {'error': detail.isEmpty ? '未收到有效的设备扫描结果，请重试' : detail};
    } on TimeoutException {
      return {'error': '扫描设备超时，请检查 USB 连接后重试'};
    } catch (error) {
      ConsoleLog.e('device-log', '扫描设备失败', data: error);
      return {'error': '$error'};
    }
  }

  Process? _baudProbe;
  bool _probeCancelled = false;

  void cancelBaudProbe() {
    _probeCancelled = true;
    _baudProbe?.stdin.close();
  }

  Future<Map<String, dynamic>> probeBaud(
    String port,
    SerialProfile profile,
  ) async {
    if (running || _baudProbe != null) return {'error': '串口正在使用中'};
    _probeCancelled = false;
    final script = await _ensureScript();
    final command = await TranslationPython.command('python3');
    final process = await Process.start(command.first, [
      ...command.skip(1),
      script.path,
      '--probe-baud',
      '--managed',
      '-p',
      port,
      '-b',
      '${profile.baud}',
      for (final key in ['bits', 'parity', 'stops', 'encoding']) ...[
        '--$key',
        profile.options[key]!,
      ],
    ], environment: _env);
    _baudProbe = process;
    if (_probeCancelled) process.stdin.close();
    AppProcessRegistry.instance.register(process, 'baud-probe');
    try {
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.transform(utf8.decoder).join();
      await process.exitCode.timeout(const Duration(seconds: 13));
      final text = (await output).trim();
      final detail = (await errors).trim();
      if (_probeCancelled) return {'cancelled': true};
      if (text.isEmpty) return {'error': detail.isEmpty ? '探测已停止' : detail};
      final result = jsonDecode(text) as Map<String, dynamic>;
      if (result['type'] != 'baud') return {'error': '波特率探测失败，请检查串口'};
      return result;
    } on TimeoutException {
      process.kill();
      await process.exitCode;
      return {'error': '波特率探测超时，请核对设备连接'};
    } finally {
      AppProcessRegistry.instance.unregister(process.pid);
      _baudProbe = null;
    }
  }

  /// 列出硬件串口。返回 {ports, error}。
  Future<Map<String, dynamic>> listPorts() async {
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      final result = await _runBridge(command, [
        script.path,
        '--list',
      ]).timeout(const Duration(seconds: 10));
      final stdout = '${result.stdout}'.trim();
      // 脚本把诊断写成 JSON 帧（含 error）到 stdout，退出码非 0 时需解析它。
      if (stdout.isNotEmpty) {
        try {
          final decoded = jsonDecode(stdout) as Map;
          final message = '${decoded['message'] ?? ''}'.trim();
          if (message.isNotEmpty) {
            return {'ports': <String>[], 'error': message};
          }
          if (decoded['type'] == 'ports' && decoded['ports'] is List) {
            return {
              'ports': List<String>.from(decoded['ports'] as List),
              'identities': Map<String, String>.from(
                decoded['identities'] ?? {},
              ),
              'error': '',
            };
          }
        } catch (_) {
          // 非 JSON 输出则回退到 stderr。
        }
      }
      final detail = '${result.stderr}'.trim();
      return {
        'ports': <String>[],
        'error': detail.isEmpty ? '未收到有效的串口列表，请重试' : detail,
      };
    } on TimeoutException {
      return {'ports': <String>[], 'error': '读取串口列表超时，请重试'};
    } catch (error) {
      ConsoleLog.e('device-log', '枚举串口失败', data: error);
      return {'ports': <String>[], 'error': '$error'};
    }
  }

  /// 收到桥接器打开串口的确认后才进入采集状态。
  Future<void> start({
    required String port,
    required int baud,
    Map<String, String> options = const {},
  }) async {
    if (_status == DeviceLogStatus.starting ||
        _status == DeviceLogStatus.running ||
        _closing) {
      return;
    }
    if (_process != null) await stop();
    final session = ++_session;
    _error = '';
    _status = DeviceLogStatus.starting;
    // 连接成功后再替换上一次会话，失败时仍可导出原日志。
    _onChanged();
    try {
      final script = await _ensureScript();
      final command = await TranslationPython.command('python3');
      if (session != _session) return;
      _python = command.first;
      final process = await Process.start(
        command.first,
        [
          ...command.skip(1),
          script.path,
          '-p',
          port,
          '-b',
          '$baud',
          '--managed',
          '--commands',
          for (final key in ['bits', 'parity', 'stops', 'flow', 'encoding'])
            if (options.containsKey(key)) ...['--$key', options[key]!],
        ],
        environment: {
          ...Platform.environment,
          ...TranslationPython.environment,
        },
      );
      if (session != _session) {
        process.kill();
        return;
      }
      final opening = _opening = Completer<void>();
      AppProcessRegistry.instance.register(process, 'serial');
      _process = process;
      _closing = false;

      _stdoutSub = const Utf8Decoder()
          .bind(process.stdout)
          .transform(const LineSplitter())
          .listen(
            (line) {
              if (_session != session) return;
              _onLine(line, port, baud);
            },
            onError: _onProcessError,
            onDone: () {
              if (_session == session) unawaited(history.finish());
              if (!opening.isCompleted) opening.complete();
            },
          );
      _stderrSub = const Utf8Decoder()
          .bind(process.stderr)
          .transform(const LineSplitter())
          .listen(
            (line) => ConsoleLog.w('device-log/bridge', line),
            onError: _onProcessError,
          );
      unawaited(
        process.exitCode.then((code) {
          AppProcessRegistry.instance.unregister(process.pid);
          if (session == _session) _onExit(code);
        }),
      );
      await opening.future.timeout(const Duration(seconds: 12));
      if (session != _session || _status == DeviceLogStatus.error) return;
      if (!running) throw StateError('串口未打开，桥接进程已结束');
      ConsoleLog.i('device-log', '开始采集', data: '$port @ $baud via $_python');
    } catch (error) {
      if (session != _session) return;
      _process?.kill();
      _error = '$error';
      _status = DeviceLogStatus.error;
      ConsoleLog.e('device-log', '启动桥接失败', data: error);
    }
    _onChanged();
  }

  void _onLine(String line, String port, int baud) {
    if (line.trim().isEmpty) return;
    Map<String, dynamic> data;
    try {
      data = jsonDecode(line) as Map<String, dynamic>;
    } catch (_) {
      _parseErrors++;
      return;
    }
    final type = data['type'] as String?;
    if (type == 'status') {
      final running = data['running'] == true;
      if (!_closing && _status != DeviceLogStatus.error) {
        if (running && _status == DeviceLogStatus.starting) {
          _port = port;
          _baud = baud;
          _beginSession();
        }
        _status = running ? DeviceLogStatus.running : DeviceLogStatus.idle;
        if (_opening?.isCompleted == false) _opening!.complete();
        _onChanged();
      }
      return;
    }
    if (type == 'error') {
      _error = '${data['message'] ?? ''}';
      _status = DeviceLogStatus.error;
      if (_opening?.isCompleted == false) _opening!.complete();
      ConsoleLog.e('device-log/bridge', _error);
      _onChanged();
      return;
    }
    if (type == 'sent') {
      final sending = _sending;
      if (sending != null && !sending.isCompleted && data['id'] == _sendId) {
        if (data['error'] != null) {
          sending.completeError(StateError('${data['error']}'));
        } else {
          sending.complete(data['bytes'] as int);
        }
      }
      return;
    }
    if (type == 'rx') {
      _bytes += data['bytes'] as int;
      if (_bytes > 0) _hasInput = true;
      return;
    }
    if (type == 'ports') return;
    if (type != 'frame') return;

    _hasInput = true;
    _received++;
    final metrics = <String, int>{};
    final rawMetrics = data['metrics'] as Map? ?? const {};
    rawMetrics.forEach((key, value) {
      if (value is num) metrics['$key'] = value.round();
    });
    final frame = DeviceLogFrame(
      seq: ++_nextSeq,
      time: '${data['time'] ?? ''}',
      raw: '${data['raw'] ?? ''}',
      level: '${data['level'] ?? 'info'}',
      tag: '${data['tag'] ?? ''}',
      text: '${data['text'] ?? ''}',
      metrics: metrics,
      noiseBytes: data['noiseBytes'] as int? ?? 0,
      noiseHex: '${data['noiseHex'] ?? ''}',
      bytesHex: '${data['bytesHex'] ?? ''}',
    );
    issues.add(frame.raw, frame.time);
    if (!offline) history.add(_port, _baud, frame.time, frame.raw);
    _frames.add(frame);
    if (_frames.length > _maxFrames) {
      _frames.removeRange(0, _frames.length - _maxFrames);
    }
    _frameTimer ??= Timer(const Duration(milliseconds: 300), () {
      _frameTimer = null;
      _onChanged();
    });
  }

  void _onProcessError(Object error) {
    _error = '桥接进程异常: $error';
    _status = DeviceLogStatus.error;
    ConsoleLog.e('device-log', '桥接进程异常', data: error);
    _onChanged();
  }

  void _onExit(int code) {
    if (_closing) return;
    if (_status == DeviceLogStatus.running ||
        _status == DeviceLogStatus.starting) {
      _status = code == 0 ? DeviceLogStatus.idle : DeviceLogStatus.error;
      if (code != 0 && _error.isEmpty) _error = '桥接进程退出码 $code';
      ConsoleLog.w('device-log', '桥接进程结束', data: 'code=$code');
      _onChanged();
    }
  }

  /// 停止采集并回收子进程。
  Future<void> stop() async {
    _rateTimer?.cancel();
    ++_session;
    final saved = history.finish();
    _frameTimer?.cancel();
    _frameTimer = null;
    if (_opening?.isCompleted == false) _opening!.complete();
    _opening = null;
    final process = _process;
    if (process == null) {
      await saved;
      _status = DeviceLogStatus.idle;
      _onChanged();
      return;
    }
    _closing = true;
    _status = DeviceLogStatus.stopping;
    _onChanged();
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
    try {
      process.kill();
    } catch (_) {}
    await process.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () => -1,
    );
    await saved;
    _process = null;
    _closing = false;
    _status = DeviceLogStatus.idle;
    ConsoleLog.i('device-log', '停止采集', data: _port);
    _onChanged();
  }

  void clear() {
    if (!running) offline = false;
    issues.clear();
    _frames.clear();
    _received = _lastCount = 0;
    _parseErrors = 0;
    _onChanged();
  }

  /// 导出为文本日志（与 serial_log.py 的落盘格式一致）。
  String exportText({Iterable<DeviceLogFrame>? selection}) {
    final rows = selection ?? _frames;
    final buffer = StringBuffer()
      ..writeln('# device log export ${DateTime.now().toIso8601String()}')
      ..writeln(
        offline
            ? '# file=$_port frames=${rows.length}'
            : '# port=$_port baud=$_baud frames=${rows.length}',
      );
    for (final frame in rows) {
      buffer.writeln('[${frame.time}] ${frame.raw}');
    }
    return buffer.toString();
  }

  Future<void> dispose() async {
    await diagnostics.cancel();
    _finishRecord("中断");
    cancelBaudProbe();
    await stop();
    await _stopInstallProcess();
    await _stopFlashProcess();
  }

  /// 退出时的同步清理：立即强杀所有登记进程（不等待退出码），
  /// 并断开本地流订阅、清空引用，避免引擎销毁过程中的异步回调留在后面。
  /// 真正的进程回收还有脚本父进程守护兜底。
  void disposeSync() {
    _rateTimer?.cancel();
    unawaited(history.finish());
    ++_session;
    _frameTimer?.cancel();
    if (_opening?.isCompleted == false) _opening!.complete();
    AppProcessRegistry.instance.killAllSync();
    _stdoutSub?.cancel();
    _stderrSub?.cancel();
    _installStdoutSub?.cancel();
    _installStderrSub?.cancel();
    _flashStdoutSub?.cancel();
    _flashStderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
    _installStdoutSub = null;
    _installStderrSub = null;
    _flashStdoutSub = null;
    _flashStderrSub = null;
    _process = null;
    _installProcess = null;
    _flashProcess = null;
    _status = DeviceLogStatus.idle;
    _flashStatus = FlashStatus.idle;
  }
}
