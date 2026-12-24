import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../app_support_paths.dart';
import '../translation/translation_python.dart';
import '../translation/translation_directory_access.dart';
import '../translation/translation_web_view.dart';
import '../ui/shell_theme.dart';
import 'build_iot_store.dart';
import 'packaging_app_info.dart';
import 'packaging_mcp_client.dart';

class PackagingPage extends StatefulWidget {
  const PackagingPage({super.key, this.accent});

  /// 与壳层主题色一致；为空时回退到 Theme.primary。
  final Color? accent;

  @override
  State<PackagingPage> createState() => _PackagingPageState();
}

class _PackagingPageState extends State<PackagingPage> {
  final _access = TranslationDirectoryAccess();
  final _settings = AppSupportPaths.file('packaging.json');
  PackagingMcpClient? _client;
  String? _root, _error;
  String _sdk = '', _log = '';
  Map<String, dynamic> _status = {}, _job = {}, _draft = {};
  Map<String, dynamic>? _confirmation, _pendingBuild;
  Map<String, dynamic> _buildJob = {};
  Map<String, dynamic> _savedUploads = {};

  /// 上传任务 id → 它所属的构建任务 id，用于在历史里把同一次构建的各端上传合并展示。
  Map<String, dynamic> _uploadSources = {};

  /// 上传成功并清空工作台后保留的「上次结果」，便于再次查看产物与说明。
  Map<String, dynamic>? _lastResult;

  /// 项目 pubspec / 产物内嵌的 App 版本信息。
  PackagingAppInfo? _projectAppInfo;
  PackagingAppInfo? _buildAppInfo;

  /// 历史任务产物路径（按 job_id），用于判断本地包是否还在。
  final Map<String, List<Map<String, dynamic>>> _historyArtifacts = {};

  /// 预览结果仅内存缓存，按「包类型|环境|平台」区分；不写盘、重启即丢。
  final Map<String, String> _previewLogs = {};
  String _previewLog = '';
  String? _diskJobId;
  String? _flow;
  int _cursor = 0, _revision = 0;
  bool _busy = true, _polling = false, _ready = false;
  bool _persistJob = true;

  /// 正在浏览历史任务（非本会话新构建）；主界面不把历史当成当前打包结果常驻。
  bool _historyBrowse = false;

  /// 正在看真实构建日志；切换配置后改回对应环境的预览（无则空）。
  bool _showBuildLog = false;
  Timer? _timer;
  Future<void> _saveQueue = Future.value();
  bool get _running =>
      ['running', 'cancelling'].contains(_job['state']) &&
      _job['managed_here'] != false;

  @override
  void initState() {
    super.initState();
    PythonEnvironment.shared.addListener(_pythonChanged);
    unawaited(_restore());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_busy && !_polling && _client?.connected == false) {
        _client = null;
        _confirmation = _pendingBuild = null;
        if (_running || _job['state'] == 'querying') {
          _job = {..._job, 'state': 'unavailable', 'managed_here': false};
        }
        _error = '打包服务已断开，请重新连接并核对历史任务';
        _publish();
        _reconnectWhenIdle();
        return;
      }
      unawaited(_poll());
    });
  }

  bool _pythonChangedPending = false;

  void _pythonChanged() {
    _pythonChangedPending = true;
    _reconnectWhenIdle();
  }

  void _reconnectWhenIdle() {
    if (!mounted || !_pythonChangedPending || _busy || _running || _polling) {
      return;
    }
    _pythonChangedPending = false;
    unawaited(_reconnectPython());
  }

  Future<void> _reconnectPython() async {
    _busy = true;
    _error = null;
    _confirmation = _pendingBuild = null;
    _publish();
    try {
      await _client?.close();
      _client = null;
      if (!mounted) return;
      if (PythonEnvironment.shared.version.isEmpty) {
        _error = '请在顶部配置 Python 环境';
      } else if (_root == null) {
        await _restore();
      } else {
        final client = PackagingMcpClient();
        try {
          await client.connect(_root!, sdk: _sdk);
          _status = await client.call('iot_status');
          if (!mounted) {
            await client.close();
            return;
          }
          _client = client;
        } catch (_) {
          await client.close();
          rethrow;
        }
      }
    } catch (error) {
      _error = '切换 Python 环境失败：$error';
    } finally {
      _busy = false;
      _publish();
      _reconnectWhenIdle();
    }
  }

  Future<void> _restore() async {
    try {
      if (!await _settings.exists()) return;
      final saved = jsonDecode(await _settings.readAsString()) as Map;
      _sdk = saved['sdk'] as String? ?? '';
      _draft = Map<String, dynamic>.from(saved['draft'] as Map? ?? {});
      _savedUploads = Map<String, dynamic>.from(
        saved['savedUploads'] as Map? ?? {},
      );
      _uploadSources = Map<String, dynamic>.from(
        saved['uploadSources'] as Map? ?? {},
      );
      final last = saved['lastResult'];
      _lastResult = last is Map ? Map<String, dynamic>.from(last) : null;
      final history = saved['historyArtifacts'] as Map? ?? {};
      _historyArtifacts
        ..clear()
        ..addAll({
          for (final entry in history.entries)
            entry.key.toString(): [
              for (final row in entry.value as List? ?? const [])
                Map<String, dynamic>.from(row as Map),
            ],
        });
      final root = saved['root'] as String?;
      if (root != null) {
        _root = root;
        _flow = '正在恢复项目连接…';
        _publish();
        final jobId = saved['jobId'] as String?;
        await _connect(await _access.restore(root));
        _applyPreviewForDraft();
        // 仅续跑「仍在进行」的任务；已结束的产物不回填主界面，改从历史查看。
        if (jobId != null) {
          _flow = '检测到未完成任务，正在恢复进度…';
          _publish();
          await _watch(jobId, preserveBuild: true);
          if (!_running) {
            _clearSessionResults();
            await _save();
          }
        }
      }
    } catch (error) {
      _error = '恢复项目失败：$error';
    } finally {
      _busy = false;
      _ready = true;
      _flow = null;
      _publish();
      _reconnectWhenIdle();
    }
  }

  Future<void> _save() {
    final snapshot = jsonEncode({
      'root': _root,
      'sdk': _sdk,
      'draft': _draft,
      // 只持久化进行中的真实构建任务，便于崩溃后续跑；已结束的不在启动时回填。
      'jobId': _running ? _diskJobId : null,
      'buildContext': _running ? _buildJob : <String, dynamic>{},
      'savedUploads': _savedUploads,
      'uploadSources': _uploadSources,
      'historyArtifacts': _historyArtifacts,
      'lastResult': _lastResult,
    });
    _saveQueue = _saveQueue.catchError((Object _) {}).then((_) async {
      await _settings.parent.create(recursive: true);
      final temporary = File('${_settings.path}.tmp');
      await temporary.writeAsString(snapshot, flush: true);
      // Local settings only; Windows cannot replace an existing destination by rename.
      if (Platform.isWindows && await _settings.exists()) {
        await _settings.delete();
      }
      await temporary.rename(_settings.path);
    });
    return _saveQueue;
  }

  void _publish() {
    if (mounted) setState(() => _revision++);
  }

  String _pollSignature() => [
    _job['job_id'],
    _job['state'],
    _job['has_more'],
    _job['progress'],
    _cursor,
    _log.length,
    _error,
    _busy,
    _flow,
    _historyBrowse,
    _receipts.length,
    _previewLog.length,
    _showBuildLog,
  ].join('|');

  Map<String, dynamic> _state() => {
    'revision': _revision,
    'ready': _ready,
    'connected': _client?.connected == true,
    'root': _root,
    'status': _status,
    'job': _job,
    'buildJob': _buildJob,
    'receipts': _receipts,
    'lastResult': _lastResult,
    'log': _displayLog,
    'previewLog': _previewLog,
    'showBuildLog': _showBuildLog,
    'busy': _busy,
    'running': _running,
    'flow': _flow,
    'historyBrowse': _historyBrowse,
    'historyLocal': _historyLocalExisting(),
    // 顶栏分支旁版本跟当前工程 pubspec；结果/上传区再用 appInfo（可含产物探测）。
    'projectAppInfo': _projectAppInfo?.toJson(),
    'appInfo': _displayAppInfo()?.toJson(),
    'error': _error,
    'confirmation': _confirmation,
    'draft': _draft,
    'sdk': _sdk,
    'windows': Platform.isWindows,
    'mac': Platform.isMacOS,
    'dark': Theme.of(context).brightness == Brightness.dark,
    // 与壳层 Material 主题一致：深色下用提亮后的 primary。
    'accent': ThemeStore.hex(Theme.of(context).colorScheme.primary),
  };

  /// 历史/已有产物时只用该次解析结果，避免当前工程 pubspec 冒充包信息。
  PackagingAppInfo? _displayAppInfo() {
    if (_buildAppInfo != null) return _buildAppInfo;
    final hasArtifacts =
        (_buildJob['artifacts'] as List?)?.isNotEmpty == true ||
        (_job['operation'] == 'build' &&
            (_job['artifacts'] as List?)?.isNotEmpty == true);
    if (_historyBrowse || hasArtifacts) return null;
    return _projectAppInfo;
  }

  /// 历史任务中仍存在于本地的产物（供列表「查看」）。
  Map<String, List<Map<String, dynamic>>> _historyLocalExisting() {
    final out = <String, List<Map<String, dynamic>>>{};
    for (final entry in _historyArtifacts.entries) {
      final alive = <Map<String, dynamic>>[];
      for (final row in entry.value) {
        final path = row['path'] as String?;
        if (path == null || path.isEmpty) continue;
        if (File(path).existsSync()) {
          alive.add(Map<String, dynamic>.from(row));
        }
      }
      if (alive.isNotEmpty) out[entry.key] = alive;
    }
    return out;
  }

  bool _rememberHistoryArtifacts(String? jobId, Object? raw) {
    if (jobId == null || jobId.isEmpty || raw is! List || raw.isEmpty) {
      return false;
    }
    final rows = <Map<String, dynamic>>[
      for (final item in raw)
        if (item is Map && (item['path'] as String?)?.isNotEmpty == true)
          {
            'path': item['path'],
            if (item['label'] != null) 'label': item['label'],
            if (item['sha256'] != null) 'sha256': item['sha256'],
          },
    ];
    if (rows.isEmpty) return false;
    final previous = _historyArtifacts[jobId];
    final same =
        previous != null &&
        previous.length == rows.length &&
        List.generate(
          rows.length,
          (i) => previous[i]['path'] == rows[i]['path'],
        ).every((ok) => ok);
    if (same) return false;
    _historyArtifacts.remove(jobId);
    _historyArtifacts[jobId] = rows;
    while (_historyArtifacts.length > 40) {
      _historyArtifacts.remove(_historyArtifacts.keys.first);
    }
    return true;
  }

  Future<void> _refreshAppInfo({bool forceProbe = false}) async {
    final jobId = _job['job_id'] as String?;
    final buildId = _buildJob['job_id'] as String?;
    final historyBrowse = _historyBrowse;
    final artifacts =
        (_buildJob['artifacts'] as List?) ??
        (_job['operation'] == 'build' ? _job['artifacts'] as List? : null);
    final hasArtifacts = artifacts?.isNotEmpty == true;
    final resolved = await PackagingAppInfo.resolve(
      root: _root,
      job: _job,
      buildJob: _buildJob,
      artifacts: forceProbe || _buildAppInfo == null ? artifacts : null,
      // 历史或已有产物时不要用当前工程 pubspec 填版本号。
      allowPubspec: !historyBrowse && !hasArtifacts,
    );
    if (!mounted) return;
    // 切换任务后丢弃过期探测结果。
    if (jobId != _job['job_id'] || buildId != _buildJob['job_id']) return;
    if (historyBrowse != _historyBrowse) return;
    if (resolved == null || resolved.isEmpty) return;
    final changed =
        jsonEncode(_buildAppInfo?.toJson() ?? {}) !=
        jsonEncode(resolved.toJson());
    _buildAppInfo = resolved;
    if (_buildJob.isNotEmpty) {
      _buildJob = {..._buildJob, 'app_info': resolved.toJson()};
    }
    if (changed) _publish();
  }

  Future<void> _revealLocalPath(String path) async {
    if (!await File(path).exists()) {
      throw StateError('文件已被替换或删除');
    }
    final result = await Process.run(
      Platform.isWindows ? 'explorer.exe' : 'open',
      Platform.isWindows ? [File(path).parent.path] : ['-R', path],
    );
    if (result.exitCode != 0 && !Platform.isWindows) {
      throw StateError('${result.stderr}');
    }
  }

  /// 任务进度区只展示正式构建/上传日志；命令预览走独立弹窗，不混进这里。
  String get _displayLog => _log;

  String _previewCacheKey(Map<String, dynamic> args) {
    final channel = args['debug'] == true
        ? 'debug'
        : args['beta'] == true
        ? 'beta'
        : args['internal'] == true
        ? 'env'
        : 'release';
    final environment = (args['environment'] as String?)?.trim();
    return [
      channel,
      (environment == null || environment.isEmpty) ? 'prod' : environment,
      args['artifact'] ?? 'all',
      args['debug_entry'] ?? (channel == 'debug'),
      args['include_aab'] == true,
      args['obfuscate'] ?? 'auto',
      args['ios_export_method'] ?? '',
      args['export_options_plist'] ?? '',
      args['upload'] == true,
    ].join('|');
  }

  String _previewCacheKeyFromDraft(Map<String, dynamic> draft) {
    final channel = draft['channel'] ?? 'env';
    final artifact = draft['artifact'] ?? 'all';
    final ios = artifact == 'all' || artifact == 'ipa';
    final plist = ios
        ? (draft['exportOptionsPlist'] as String? ?? '').trim()
        : '';
    return _previewCacheKey({
      'internal': channel == 'env',
      'debug': channel == 'debug',
      'beta': channel == 'beta',
      'environment': draft['environment'],
      'artifact': artifact,
      'debug_entry': draft['debugEntry'],
      'include_aab': artifact == 'all' && draft['includeAab'] == true,
      if (['yes', 'no'].contains(draft['obfuscate']))
        'obfuscate': draft['obfuscate'] == 'yes',
      if (ios && channel == 'env' && plist.isEmpty)
        'ios_export_method': draft['iosMethod'] ?? 'development',
      'export_options_plist': plist,
      'upload': draft['upload'],
    });
  }

  void _applyPreviewForDraft([Map<String, dynamic>? draft]) {
    final source = draft ?? _draft;
    final key = _previewCacheKeyFromDraft(source);
    _previewLog = _previewLogs[key] ?? '';
    _showBuildLog = false;
  }

  Future<void> _runPreview(Map<String, dynamic> args) async {
    final client = _client;
    if (client == null) throw StateError('请先选择并连接项目');
    final key = _previewCacheKey(args);
    final result = await client.call('iot_build_start', args);
    if (result['state'] == 'awaiting_confirmation') {
      _confirmation = result;
      _pendingBuild = args;
      return;
    }
    _confirmation = null;
    _pendingBuild = null;
    _showBuildLog = false;
    _previewLog = '正在生成预览…';
    _publish();
    var cursor = 0;
    var log = '';
    var state = result['state'] as String? ?? 'running';
    final id = result['job_id'] as String;
    var hasMore = true;
    while (hasMore ||
        state == 'running' ||
        state == 'cancelling' ||
        state == 'querying') {
      final next = await client.call('iot_job_status', {
        'job_id': id,
        'cursor': cursor,
      });
      cursor = next['cursor'] as int? ?? cursor;
      log += next['log'] as String? ?? '';
      state = next['state'] as String? ?? state;
      hasMore = next['has_more'] == true;
      _previewLogs[key] = log;
      _previewLog = log;
      _publish();
      if (!hasMore &&
          state != 'running' &&
          state != 'cancelling' &&
          state != 'querying') {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    _previewLogs[key] = log;
    _previewLog = log;
  }

  List<Map<String, dynamic>> get _receipts {
    final byPath = <String, Map<String, dynamic>>{};
    for (final source in [
      _buildJob,
      {'uploads': _savedUploads['$_root:${_buildJob['job_id']}'] ?? []},
      if (_job['operation'] == 'upload' || _buildJob.isEmpty) _job,
    ]) {
      for (final receipt in source['uploads'] as List? ?? []) {
        final row = Map<String, dynamic>.from(receipt as Map);
        byPath[row['path'] as String? ?? '${byPath.length}'] = row;
      }
    }
    return byPath.values.toList();
  }

  String? _toolsPrint;

  Future<void> _restartServerIfToolsChanged() async {
    final root = _root;
    if (root == null || _running || _client == null) return;
    final now = await PackagingMcpClient.toolsFingerprint(root);
    if (now == _toolsPrint) return;
    _flow = '检测到分支或打包脚本变化，正在重启打包服务…';
    _publish();
    await _client?.close();
    _client = null;
    final client = PackagingMcpClient();
    try {
      await client.connect(root, sdk: _sdk);
      _status = await client.call('iot_status');
    } catch (_) {
      await client.close();
      rethrow;
    }
    _client = client;
    _toolsPrint = now;
    _confirmation = null;
    _pendingBuild = null;
    _projectAppInfo = await PackagingAppInfo.readPubspec(root);
  }

  Future<void> _connect(String root) async {
    await _client?.close();
    _client = null;
    final client = PackagingMcpClient();
    try {
      _toolsPrint = await PackagingMcpClient.toolsFingerprint(root);
      await client.connect(root, sdk: _sdk);
      final status = await client.call('iot_status');
      if (!mounted) throw StateError('页面已关闭');
      _client = client;
      _root = root;
      _status = status;
      _job = {};
      _buildJob = {};
      _buildAppInfo = null;
      _projectAppInfo = await PackagingAppInfo.readPubspec(root);
      _log = '';
      _cursor = 0;
      _diskJobId = null;
      _historyBrowse = false;
      _previewLogs.clear();
      _previewLog = '';
      _showBuildLog = false;
      _confirmation = null;
      _pendingBuild = null;
      await _save();
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  Future<void> _watch(
    String id, {
    bool preserveBuild = false,
    bool persist = true,
    bool historyBrowse = false,
    bool waitUntilDone = false,
    Map<String, dynamic>? launchArgs,
  }) async {
    _persistJob = persist;
    _historyBrowse = historyBrowse;
    if (persist) {
      _diskJobId = id;
      _showBuildLog = true;
    }
    if (!preserveBuild) {
      _buildJob = {};
      // 等产物侧车/探测完成再填，避免先显示当前工程版本。
      _buildAppInfo = null;
    }
    final seed = <String, dynamic>{
      if (launchArgs?['artifact'] != null) 'artifact': launchArgs!['artifact'],
      if (launchArgs?['include_aab'] != null)
        'include_aab': launchArgs!['include_aab'],
      if (launchArgs?['environment'] != null)
        'environment': launchArgs!['environment'],
    };
    if (seed.isNotEmpty) {
      _buildJob = {..._buildJob, ...seed};
    }
    _cursor = 0;
    _log = '';
    _job = {'job_id': id, 'state': 'querying', ...seed};
    if (persist) {
      _status['recent_jobs'] = <String>{
        id,
        ...List<String>.from(_status['recent_jobs'] as List? ?? []),
      }.take(20).toList();
    }
    await _poll(force: true);
    if (waitUntilDone) {
      final deadline = DateTime.now().add(const Duration(minutes: 30));
      while (mounted &&
          DateTime.now().isBefore(deadline) &&
          (_running ||
              _job['state'] == 'querying' ||
              _job['has_more'] == true)) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        await _poll(force: true);
      }
      if (_running) {
        throw StateError('等待上传结束超时，请稍后在历史任务中核对');
      }
    }
    if (persist) await _save();
  }

  void _clearSessionResults() {
    _job = {};
    _buildJob = {};
    _buildAppInfo = null;
    _log = '';
    _cursor = 0;
    _diskJobId = null;
    _historyBrowse = false;
    _showBuildLog = false;
    _confirmation = null;
    _pendingBuild = null;
  }

  /// 将当前构建/上传结果归档为「上次」，并清空日志与工作台，方便开始下一次打包。
  void _prepareNextBuild({Map<String, dynamic>? notes}) {
    final artifacts =
        (_buildJob['artifacts'] as List?) ??
        (_job['artifacts'] as List?) ??
        const [];
    if (artifacts.isNotEmpty || _receipts.isNotEmpty) {
      _lastResult = {
        'buildJob': Map<String, dynamic>.from(_buildJob),
        'job': Map<String, dynamic>.from(_job)..remove('log'),
        'receipts': [
          for (final row in _receipts) Map<String, dynamic>.from(row),
        ],
        'appInfo': _buildAppInfo?.toJson() ?? _displayAppInfo()?.toJson(),
        if (notes != null) 'notes': Map<String, dynamic>.from(notes),
        'archivedAt': DateTime.now().toIso8601String(),
      };
    }
    _clearSessionResults();
  }

  void _mergeSavedUploads(String buildId, Iterable<dynamic> uploads) {
    final key = '$_root:$buildId';
    final byPath = <String, Map<String, dynamic>>{};
    for (final row in [
      ...(_savedUploads[key] as List? ?? const []),
      ...uploads,
    ]) {
      if (row is! Map) continue;
      final map = Map<String, dynamic>.from(row);
      byPath[map['path'] as String? ?? '${byPath.length}'] = map;
    }
    _savedUploads[key] = byPath.values.toList();
  }

  double _asSeconds(Object? value) {
    if (value is num) return value > 1e12 ? value / 1000 : value.toDouble();
    return 0;
  }

  /// 找到上传任务所属的构建：优先用记录的映射，旧记录按「产物路径相同且最近的更早构建」推断。
  String? _sourceBuildOf(Map<String, dynamic> upload) {
    final mapped = _uploadSources['$_root:${upload['job_id']}'];
    if (mapped is String && mapped.isNotEmpty) return mapped;
    final uploads = upload['uploads'] as List? ?? const [];
    final path = uploads.isNotEmpty && uploads.first is Map
        ? (uploads.first as Map)['path'] as String?
        : upload['path'] as String?;
    if (path == null) return null;
    final startedAt = _asSeconds(upload['started_at']);
    String? best;
    var bestStart = -1.0;
    for (final row in _status['recent_tasks'] as List? ?? const []) {
      if (row is! Map || row['operation'] != 'build') continue;
      final id = row['job_id'] as String?;
      if (id == null) continue;
      final has = (_historyArtifacts[id] ?? const []).any(
        (a) => a['path'] == path,
      );
      if (!has) continue;
      final start = _asSeconds(row['started_at']);
      if (startedAt > 0 && start > startedAt) continue;
      if (start >= bestStart) {
        best = id;
        bestStart = start;
      }
    }
    return best;
  }

  /// 把同一次构建下各个上传任务的回执合并进该构建的已保存回执，返回所属构建 id。
  Future<String?> _mergeUploadSiblings(
    PackagingMcpClient client,
    Map<String, dynamic> upload,
  ) async {
    final source = _sourceBuildOf(upload);
    if (source == null) return null;
    _mergeSavedUploads(source, upload['uploads'] as List? ?? const []);
    var checked = 0;
    for (final row in _status['recent_tasks'] as List? ?? const []) {
      if (row is! Map || row['operation'] != 'upload') continue;
      final id = row['job_id'] as String?;
      if (id == null || id == upload['job_id'] || checked >= 8) continue;
      checked++;
      try {
        final other = await client.call('iot_job_status', {
          'job_id': id,
          'cursor': 0,
        });
        if (_sourceBuildOf(other) == source) {
          _mergeSavedUploads(source, other['uploads'] as List? ?? const []);
        }
      } catch (_) {
        // 个别旧任务读取失败不影响当前查看。
      }
    }
    return source;
  }

  List<Map<String, dynamic>> _sessionOrLastArtifacts() {
    final current =
        _buildJob['artifacts'] as List? ??
        (_job['artifacts'] as List?) ??
        const [];
    if (current.isNotEmpty) {
      return [for (final row in current) Map<String, dynamic>.from(row as Map)];
    }
    final archived =
        (_lastResult?['buildJob'] as Map?)?['artifacts'] as List? ??
        (_lastResult?['job'] as Map?)?['artifacts'] as List? ??
        const [];
    return [for (final row in archived) Map<String, dynamic>.from(row as Map)];
  }

  List<Map<String, dynamic>> _sessionOrLastReceipts() {
    if (_receipts.isNotEmpty) return _receipts;
    return [
      for (final row in _lastResult?['receipts'] as List? ?? const [])
        Map<String, dynamic>.from(row as Map),
    ];
  }

  Future<void> _poll({bool force = false}) async {
    if (_polling ||
        _client == null ||
        _job['job_id'] == null ||
        (!force &&
            !_running &&
            _job['state'] != 'querying' &&
            _job['has_more'] != true)) {
      return;
    }
    _polling = true;
    final id = _job['job_id'];
    final before = _pollSignature();
    try {
      final next = await _client!.call('iot_job_status', {
        'job_id': id,
        'cursor': _cursor,
      });
      if (_job['job_id'] != id) return;
      _cursor = next['cursor'] as int? ?? _cursor;
      _log += next['log'] as String? ?? '';
      if (_log.length > 240000) {
        _log =
            '[界面仅保留最近日志，完整日志见项目 build/iot-mcp]\n${_log.substring(_log.length - 220000)}';
      }
      final previousState = _job['state'];
      final keptArtifact = _job['artifact'] ?? _buildJob['artifact'];
      final keptIncludeAab = _job['include_aab'] ?? _buildJob['include_aab'];
      _job = {
        ...next,
        if (next['artifact'] == null && keptArtifact != null)
          'artifact': keptArtifact,
        if (next['include_aab'] == null && keptIncludeAab != null)
          'include_aab': keptIncludeAab,
      };
      var historyDirty = false;
      var shouldRefreshAppInfo = false;
      if (next['operation'] == 'build' && _persistJob) {
        _buildJob = Map<String, dynamic>.from(next)..remove('log');
        if (_buildJob['artifact'] == null && keptArtifact != null) {
          _buildJob['artifact'] = keptArtifact;
        }
        if (_buildJob['include_aab'] == null && keptIncludeAab != null) {
          _buildJob['include_aab'] = keptIncludeAab;
        }
        historyDirty = _rememberHistoryArtifacts(
          id as String?,
          next['artifacts'],
        );
        shouldRefreshAppInfo =
            next['artifacts'] is List && (next['artifacts'] as List).isNotEmpty;
      } else if (next['operation'] == 'upload' && _buildJob.isNotEmpty) {
        _buildJob['uploads'] = _receipts;
        _savedUploads['$_root:${_buildJob['job_id']}'] = _receipts;
        historyDirty = _rememberHistoryArtifacts(
          _buildJob['job_id'] as String?,
          _buildJob['artifacts'],
        );
      }
      if (shouldRefreshAppInfo ||
          (_buildAppInfo == null &&
              (_buildJob['artifacts'] as List?)?.isNotEmpty == true)) {
        unawaited(_refreshAppInfo(forceProbe: shouldRefreshAppInfo));
      }
      if (_persistJob) {
        final recent = List<Map<String, dynamic>>.from(
          (_status['recent_tasks'] as List? ?? []).map(
            (row) => Map<String, dynamic>.from(row as Map),
          ),
        );
        final old = recent.indexWhere((row) => row['job_id'] == id);
        final row = {
          if (old >= 0) ...recent[old],
          for (final key in [
            'job_id',
            'operation',
            'environment',
            'debug',
            'beta',
            'debug_entry',
            'started_at',
            'finished_at',
            'state',
            'artifact',
            'include_aab',
          ])
            if (next[key] != null) key: next[key],
          if ((_job['artifact'] ?? _buildJob['artifact']) != null)
            'artifact': _job['artifact'] ?? _buildJob['artifact'],
          if ((_job['include_aab'] ?? _buildJob['include_aab']) != null)
            'include_aab': _job['include_aab'] ?? _buildJob['include_aab'],
          if (next['platform_results'] is List)
            'platforms': (next['platform_results'] as List)
                .map((p) => p['platform'])
                .toList(),
        };
        if (old >= 0) {
          recent[old] = row;
        } else {
          recent.insert(0, row);
        }
        _status['recent_tasks'] = recent.take(20).toList();
      }
      _error = null;
      if ((_persistJob && previousState != next['state']) || historyDirty) {
        await _save();
      }
    } catch (error) {
      if (_job['job_id'] != id) return;
      if (_job['state'] == 'querying' || _client?.connected != true) {
        _job = {..._job, 'state': 'unavailable', 'managed_here': false};
      }
      _error = '状态查询失败，结果待核对。可刷新状态或重新连接项目：$error';
    } finally {
      _polling = false;
      _reconnectWhenIdle();
      if (force || before != _pollSignature()) _publish();
    }
  }

  /// 当前会话、运行中任务和上次结果引用的产物；管理 build_iot 时标出，删除前提醒。
  Set<String> _artifactPathsInUse() => {
    for (final source in [_buildJob, _job, _lastResult?['buildJob'], _lastResult?['job']])
      if (source is Map)
        for (final row in source['artifacts'] as List? ?? const [])
          if (row is Map && row['path'] is String) row['path'] as String,
  };

  Future<Map<String, dynamic>> _buildIotAction(
    String action,
    Map<String, dynamic> request,
  ) async {
    final root = _root;
    if (root == null) return {'error': '请先选择项目'};
    final store = BuildIotStore(root);
    try {
      if (action == 'iotReveal') {
        final path = request['path'] as String? ?? store.directory.path;
        final target = path == store.directory.path ? path : store.contained(path);
        if (target == null || !await FileSystemEntity.isDirectory(target) && !await File(target).exists()) {
          return {'error': '文件已不存在，请刷新列表'};
        }
        if (await FileSystemEntity.isDirectory(target)) {
          final result = await Process.run(
            Platform.isWindows ? 'explorer.exe' : 'open',
            [target],
          );
          if (result.exitCode != 0 && !Platform.isWindows) {
            throw StateError('${result.stderr}');
          }
        } else {
          await _revealLocalPath(target);
        }
        return {};
      }
      if (action == 'iotDelete') {
        if (_running) return {'error': '打包进行中，结束后再删除 build_iot 内容'};
        final paths = [
          for (final p in request['paths'] as List? ?? const [])
            if (p is String) p,
        ];
        if (paths.isEmpty) return {'error': '没有选择要删除的内容'};
        final result = await store.delete(paths);
        _publish();
        return {...result, 'scan': await store.scan(inUse: _artifactPathsInUse())};
      }
      return await store.scan(inUse: _artifactPathsInUse());
    } catch (error) {
      return {'error': '$error'};
    }
  }

  Future<Map<String, dynamic>> _action(Map<String, dynamic> request) async {
    final action = request['action'];
    if (action == 'dismissError') {
      _error = null;
      _publish();
      return {};
    }
    if (action == 'clearSession') {
      if (_running) return {'error': '任务运行中不能清空当前结果'};
      _clearSessionResults();
      _applyPreviewForDraft();
      await _save();
      _publish();
      return {};
    }
    if (action == 'prepareNextBuild') {
      if (_running) return {'error': '任务运行中不能重置工作台'};
      final notes = request['notes'] is Map
          ? Map<String, dynamic>.from(request['notes'] as Map)
          : null;
      _prepareNextBuild(notes: notes);
      _draft = {
        ..._draft,
        'notes': '',
        'notesIos': '',
        'notesAndroid': '',
        if (notes != null && notes['mode'] != null) 'notesMode': notes['mode'],
      };
      _applyPreviewForDraft();
      await _save();
      _publish();
      return {'lastResult': _lastResult};
    }
    if (action == 'saveDraft') {
      final previous = _previewCacheKeyFromDraft(_draft);
      _draft = Map<String, dynamic>.from(request['draft'] as Map? ?? {});
      // 仅配置键变化时切换预览面板；改说明/邮箱不打断当前构建日志。
      if (previous != _previewCacheKeyFromDraft(_draft)) {
        _applyPreviewForDraft(_draft);
      }
      await _save();
      _publish();
      return {};
    }
    if (action == 'syncPreview') {
      if (request['draft'] is Map) {
        _draft = Map<String, dynamic>.from(request['draft'] as Map);
      }
      _applyPreviewForDraft(_draft);
      _publish();
      return {};
    }
    if (action == 'iotFiles' || action == 'iotDelete' || action == 'iotReveal') {
      return _buildIotAction(action as String, request);
    }
    if (_busy) return {'error': '上一操作尚未完成'};
    _busy = true;
    _error = null;
    _flow = switch (action) {
      'pickExportOptions' => '正在选择导出配置…',
      'choose' => '正在选择项目…',
      'connect' => '正在连接项目…',
      'refresh' => '正在刷新状态…',
      'inspectIde' => '正在读取 IDE 构建配置…',
      'build' => '正在提交构建…',
      'confirmBuild' => '正在确认并启动…',
      'cancel' => '正在取消任务…',
      'history' => '正在读取历史任务…',
      'upload' => '正在上传产物…',
      'openArtifact' => '正在打开产物目录…',
      'openHistoryLocal' => '正在打开本地产物…',
      'openReceipt' => '正在打开安装页…',
      'changes' => '正在读取代码变更…',
      _ => '处理中…',
    };
    _publish();
    try {
      if (action == 'pickExportOptions') {
        final picked = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['plist'],
        );
        return {'path': picked.isEmpty ? null : picked.single.path};
      } else if (action == 'choose' || action == 'connect') {
        if (_running) throw StateError('任务运行中不能更换项目或工具配置');
        _sdk = (request['sdk'] as String?)?.trim() ?? _sdk;
        final path = action == 'choose'
            ? await _access.pick(initialPath: _root)
            : _root;
        if (path != null) {
          _flow = '正在连接并检查工具…';
          _publish();
          await _connect(path);
        }
      } else {
        if (const {
          'refresh',
          'changes',
          'build',
          'inspectIde',
        }.contains(action)) {
          await _restartServerIfToolsChanged();
        }
        final client = _client;
        if (client == null || !client.connected) {
          throw StateError('项目未连接，请先选择项目或重新连接');
        }
        if (action == 'inspectIde') {
          if (_running) return {'error': '请等待当前构建结束后再检测'};
          if (_status['ide_inspection_supported'] != true) {
            return {'error': '请更新项目打包脚本并重新连接后再检测'};
          }
          return await client.call('iot_status', {'inspect_ide': true});
        }
        if (action == 'refresh') {
          _flow = '正在刷新项目信息…';
          _publish();
          _status = await client.call('iot_status');
          // 分支切换后 pubspec 版本可能已变；刷新时一并重读，避免顶栏卡在旧号。
          if (_root != null) {
            _projectAppInfo = await PackagingAppInfo.readPubspec(_root!);
          }
          await _poll(force: true);
        } else if (action == 'build' || action == 'confirmBuild') {
          if (_running) throw StateError('当前已有运行中的任务');
          Map<String, dynamic> args;
          if (action == 'confirmBuild') {
            if (_pendingBuild == null || _confirmation == null) {
              throw StateError('确认已失效，请重新开始');
            }
            args = {
              ..._pendingBuild!,
              'git_confirmation_token': _confirmation!['confirmation_token'],
            };
          } else {
            args = Map<String, dynamic>.from(request['arguments'] as Map);
            _pendingBuild = args;
          }
          final dryRun = args['dry_run'] == true;
          if (dryRun) {
            // 预览（含确认后）只进内存缓存，不写 packaging.json / 历史。
            if (action == 'confirmBuild') {
              _confirmation = null;
              _pendingBuild = null;
            }
            _flow = '正在生成命令预览…';
            _publish();
            await _runPreview(args);
          } else {
            _historyBrowse = false;
            _flow = '正在启动打包任务…';
            _publish();
            final result = await client.call('iot_build_start', args);
            if (result['state'] == 'awaiting_confirmation') {
              _confirmation = result;
              _flow = '等待确认工作区状态…';
            } else {
              _confirmation = null;
              final launchArgs = Map<String, dynamic>.from(args);
              _pendingBuild = null;
              _flow = '打包任务已启动，正在同步进度…';
              _publish();
              await _watch(result['job_id'] as String, launchArgs: launchArgs);
            }
          }
        } else if (action == 'declineBuild') {
          final wasPreview = _pendingBuild?['dry_run'] == true;
          _confirmation = null;
          _pendingBuild = null;
          if (wasPreview) _applyPreviewForDraft();
        } else if (action == 'cancel') {
          if (_running) {
            final result = await client.call('iot_job_cancel', {
              'job_id': _job['job_id'],
            });
            _job = {..._job, ...result};
          }
        } else if (action == 'history') {
          if (_running) throw StateError('请等当前任务结束再查看其它任务');
          final wanted = request['jobId'] as String;
          await _watch(wanted, historyBrowse: true);
          // 上传记录只带单个平台的回执；回到所属构建，把各端的下载链接合并展示。
          if (_job['operation'] == 'upload') {
            final source = await _mergeUploadSiblings(client, _job);
            if (source != null && source != wanted) {
              await _watch(source, historyBrowse: true);
            }
          }
        } else if (action == 'upload') {
          if (_running) throw StateError('请等当前任务结束');
          final args = <String, dynamic>{
            'job_id': _buildJob['job_id'],
            'artifact_index': request['index'],
            'notes': request['notes'],
          };
          if ((request['email'] as String? ?? '').trim().isNotEmpty) {
            args['email'] = request['email'];
          }
          final result = await client.call('iot_upload', args);
          final uploadId = result['job_id'] as String?;
          final buildId = _buildJob['job_id'] as String?;
          if (uploadId != null && buildId != null) {
            _uploadSources['$_root:$uploadId'] = buildId;
            while (_uploadSources.length > 200) {
              _uploadSources.remove(_uploadSources.keys.first);
            }
          }
          _flow = '上传任务已提交，正在同步进度…';
          _publish();
          await _watch(
            result['job_id'] as String,
            preserveBuild: true,
            historyBrowse: _historyBrowse,
            waitUntilDone: true,
          );
          final state = '${_job['state'] ?? ''}';
          if (state != 'succeeded') {
            return {'error': _job['error']?.toString() ?? '上传未成功，请核对回执'};
          }
          final artifacts = _buildJob['artifacts'] as List? ?? const [];
          final index = request['index'] as int? ?? -1;
          Map<String, dynamic>? mine;
          if (index >= 0 && index < artifacts.length) {
            final artifactPath = (artifacts[index] as Map)['path'] as String?;
            for (final row in _receipts) {
              if (row['path'] == artifactPath) {
                mine = row;
                break;
              }
            }
          }
          if (mine != null && mine['status'] != 'uploaded') {
            return {
              'error': mine['message']?.toString() ?? '上传结果待核对，请先查看服务端，勿直接重复上传',
            };
          }
          return {'ok': true, 'receipts': _receipts};
        } else if (action == 'openArtifact') {
          final artifacts = _sessionOrLastArtifacts();
          final index = request['index'] as int;
          if (index < 0 || index >= artifacts.length) {
            throw StateError('无效产物');
          }
          await _revealLocalPath(artifacts[index]['path'] as String);
        } else if (action == 'openHistoryLocal') {
          final jobId = request['jobId'] as String? ?? '';
          final locals = _historyLocalExisting()[jobId] ?? const [];
          if (locals.isEmpty) {
            throw StateError('本地已无该次打包产物');
          }
          if (locals.length == 1) {
            await _revealLocalPath(locals.first['path'] as String);
          } else {
            final parents = {
              for (final row in locals) File(row['path'] as String).parent.path,
            };
            if (parents.length == 1) {
              final folder = parents.first;
              final result = await Process.run(
                Platform.isWindows ? 'explorer.exe' : 'open',
                [folder],
              );
              if (result.exitCode != 0 && !Platform.isWindows) {
                throw StateError('${result.stderr}');
              }
            } else {
              await _revealLocalPath(locals.first['path'] as String);
            }
          }
        } else if (action == 'openReceipt') {
          final receipts = _sessionOrLastReceipts();
          // 优先按链接匹配（只允许已知回执里的安装页），避免列表顺序不一致时打开错的页。
          final wanted = request['url'] as String?;
          String? page;
          if (wanted != null && wanted.isNotEmpty) {
            for (final row in [..._receipts, ..._sessionOrLastReceipts()]) {
              if (row['page'] == wanted) {
                page = wanted;
                break;
              }
            }
          }
          if (page == null) {
            final index = request['index'] as int;
            if (index < 0 || index >= receipts.length) {
              throw StateError('无效上传结果');
            }
            page = receipts[index]['page'] as String?;
          }
          final uri = Uri.tryParse(page ?? '');
          if (uri == null ||
              !{'http', 'https'}.contains(uri.scheme) ||
              uri.host.isEmpty) {
            throw StateError('没有有效安装页链接');
          }
          await Process.run(
            Platform.isWindows ? 'rundll32.exe' : 'open',
            Platform.isWindows
                ? ['url.dll,FileProtocolHandler', uri.toString()]
                : [uri.toString()],
          );
        } else if (action == 'copy') {
          return {'error': '请直接选择并复制页面中的路径或链接'};
        } else if (action == 'changes') {
          final args = Map<String, dynamic>.from(
            request['arguments'] as Map? ?? {},
          );
          return {'changes': await client.call('iot_changes', args)};
        } else {
          throw StateError('未知操作');
        }
      }
      return {};
    } catch (error) {
      _error = '$error';
      return {'error': '$error'};
    } finally {
      _busy = false;
      _flow = null;
      _publish();
      _reconnectWhenIdle();
    }
  }

  @override
  void dispose() {
    PythonEnvironment.shared.removeListener(_pythonChanged);
    _timer?.cancel();
    unawaited(_client?.close() ?? Future<void>.value());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TranslationWebView(
    assetPath: 'assets/packaging/index.html',
    state: _state(),
    onAction: _action,
  );
}
