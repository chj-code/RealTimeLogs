import 'dart:async';
import '../../shared/note_actions.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import '../../core/app_support_paths.dart';
import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/trend_data.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../shared/hex_bytes.dart';
import '../../shared/json_text.dart';
import '../../shared/mqtt_lite.dart';
import '../../ui/app_toast.dart';
import '../protocol_layout.dart';
import 'mqtt_archive.dart';
import 'mqtt_topics.dart';
import 'traffic_insights.dart';

part 'mqtt_messages.dart';
part 'mqtt_subscriptions.dart';

const _topicColors = [
  Color(0xFF34C388),
  Color(0xFF3B82F6),
  Color(0xFFF59E0B),
  Color(0xFFEC4899),
  Color(0xFF8B5CF6),
  Color(0xFF14B8A6),
  Color(0xFFEF4444),
  Color(0xFF64748B),
];

enum _PayloadFormat {
  text('文本'),
  json('JSON'),
  hex('Hex'),
  base64('Base64');

  const _PayloadFormat(this.label);

  final String label;

  String decode(List<int> bytes) {
    switch (this) {
      case text:
        return utf8.decode(bytes, allowMalformed: true);
      case json:
        final raw = utf8.decode(bytes, allowMalformed: true);
        try {
          jsonDecode(raw);
          return jsonTextSpan(raw, false).toPlainText();
        } catch (_) {
          return raw;
        }
      case hex:
        return HexBytes.format(bytes);
      case base64:
        return base64Encode(bytes);
    }
  }

  List<int> encode(String input) {
    switch (this) {
      case text:
        return utf8.encode(input);
      case json:
        try {
          jsonDecode(input);
        } catch (_) {
          throw const FormatException('内容不是有效的 JSON');
        }
        return utf8.encode(input);
      case hex:
        return HexBytes.parse(input);
      case base64:
        try {
          return base64Decode(input.replaceAll(RegExp(r'\s'), ''));
        } catch (_) {
          throw const FormatException('内容不是有效的 Base64');
        }
    }
  }
}

String _randomId([String prefix = 'fac_']) {
  final r = Random();
  return prefix +
      List.generate(8, (_) => r.nextInt(16).toRadixString(16)).join();
}

class _MqttSub {
  _MqttSub(this.topic, {this.qos = 0, required this.color, this.alias = ''});

  factory _MqttSub.fromJson(Map<String, dynamic> j) {
    final topic = j['topic'] as String;
    final saved = (j['alias'] as String? ?? '').trim();
    return _MqttSub(
      topic,
      qos: j['qos'] as int? ?? 0,
      color: Color(j['color'] as int? ?? _topicColors.first.toARGB32()),
      alias: saved.isEmpty && j['useTopic'] != true
          ? defaultChannelAlias(topic)
          : saved,
    )..enabled = j['enabled'] as bool? ?? true;
  }

  final String topic;
  int qos;
  Color color;
  String alias;
  bool enabled = true;
  bool confirmed = false;
  late final String? device = mqttDeviceCode(topic);

  /// 代理拒绝订阅时的提示。
  String? error;
  int revision = 0;

  Map<String, dynamic> toJson() => {
    'topic': topic,
    'qos': qos,
    'color': color.toARGB32(),
    'alias': alias,
    // 旧版空别名使用默认值，用户主动清空后仍显示原始频道。
    if (alias.isEmpty) 'useTopic': true,
    'enabled': enabled,
  };
}

class _MqttConfig {
  _MqttConfig({
    required this.id,
    this.name = '',
    this.transport = MqttTransport.tcp,
    this.host = '',
    this.port = 1883,
    this.path = '/mqtt',
    String? clientId,
    this.username = '',
    this.password = '',
    this.keepAlive = 60,
    this.cleanSession = true,
    this.allowBadCertificate = false,
    this.autoReconnect = false,
    this.willTopic = '',
    this.willPayload = '',
    this.willQos = 0,
    this.willRetain = false,
    Set<String>? removed,
    List<_MqttSub>? subs,
  }) : clientId = clientId ?? _randomId(),
       removed = removed ?? {},
       subs = subs ?? [];

  factory _MqttConfig.fromJson(Map<String, dynamic> j) => _MqttConfig(
    id: j['id'] as String? ?? _randomId('c'),
    name: j['name'] as String? ?? '',
    transport: MqttTransport.values.firstWhere(
      (t) => t.name == j['transport'],
      orElse: () => MqttTransport.tcp,
    ),
    host: j['host'] as String? ?? '',
    port: j['port'] as int? ?? 1883,
    path: j['path'] as String? ?? '/mqtt',
    clientId: j['clientId'] as String?,
    username: j['username'] as String? ?? '',
    password: j['password'] as String? ?? '',
    keepAlive: j['keepAlive'] as int? ?? 60,
    cleanSession: j['cleanSession'] as bool? ?? true,
    allowBadCertificate: j['allowBadCertificate'] as bool? ?? false,
    autoReconnect: j['autoReconnect'] as bool? ?? false,
    willTopic: j['willTopic'] as String? ?? '',
    willPayload: j['willPayload'] as String? ?? '',
    willQos: j['willQos'] as int? ?? 0,
    willRetain: j['willRetain'] as bool? ?? false,
    removed: (j['removed'] as List? ?? []).whereType<String>().toSet(),
    subs: [
      for (final s in (j['subs'] as List? ?? const []))
        _MqttSub.fromJson((s as Map).cast<String, dynamic>()),
    ],
  );

  final String id;
  String name;
  MqttTransport transport;
  String host;
  int port;
  String path;
  String clientId;
  String username;
  String password;
  int keepAlive;
  bool cleanSession;
  bool allowBadCertificate;
  bool autoReconnect;
  String willTopic;
  String willPayload;
  int willQos;
  bool willRetain;
  // 持久会话离线时删除的频道，在下一次恢复该会话时补发取消请求。
  final Set<String> removed;
  final List<_MqttSub> subs;

  String get title => name.isEmpty ? (host.isEmpty ? '未命名连接' : host) : name;
  String get url =>
      '${transport.scheme}$host:$port${transport.web ? path : ''}';

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'transport': transport.name,
    'host': host,
    'port': port,
    'path': path,
    'clientId': clientId,
    'username': username,
    'password': password,
    'keepAlive': keepAlive,
    'cleanSession': cleanSession,
    'allowBadCertificate': allowBadCertificate,
    'autoReconnect': autoReconnect,
    'willTopic': willTopic,
    'willPayload': willPayload,
    'willQos': willQos,
    'willRetain': willRetain,
    if (removed.isNotEmpty) 'removed': removed.toList(),
    'subs': [for (final s in subs) s.toJson()],
  };
}

enum _ConnState { idle, connecting, connected, error }

class _MqttSession {
  _MqttSession(this.config, this.onChange, this.archive, this.saveConfig);
  final VoidCallback saveConfig;
  final MqttArchive archive;
  MqttRun? _run;
  bool showPublish = false;
  int _generation = 0;

  final _MqttConfig config;
  final VoidCallback onChange;
  MqttLiteClient? _client;
  final _receiveSession = MqttReceiveSession();
  final health = <Observation>[];
  final lastReport = <String, DateTime>{};
  DateTime? offlineAt;
  void _health(
    String state, {
    String? device,
    Map<String, double> times = const {},
    bool failed = false,
    String detail = '',
  }) {
    health.add(
      Observation(
        DateTime.now(),
        device ?? config.url,
        state,
        failed: failed,
        metrics: times,
        detail: detail,
        facts: {if (failed) '异常阶段': state},
      ),
    );
    if (health.length > 3000) health.removeRange(0, 300);
  }

  void _messageHealth(MqttMessage message) {
    final topic = message.topic;
    final id = mqttReportDevice(topic, retained: message.retained);
    if (id == null) return;
    final now = DateTime.now();
    final last = lastReport[id];
    if (lastReport.length >= 1000 && last == null) {
      lastReport.remove(lastReport.keys.first);
    }
    lastReport[id] = now;
    _health(
      '收到上报',
      device: id,
      times: {
        if (last != null) '上报间隔 ms': now.difference(last).inMicroseconds / 1000,
      },
      detail: topic,
    );
  }

  void showHealth(BuildContext context) {
    final rows = health.toList();
    final retry = rows.where((r) => r.status == '重连成功' || r.status == '重连失败');
    final summary = [
      config.title,
      '意外断开 ${rows.where((r) => r.status == "意外断开").length} 次 · 重连成功 ${retry.where((r) => !r.failed).length}/${retry.length} 次',
      for (final e in lastReport.entries)
        '${e.key} 最近收到上报 ${trendStamp(e.value)}',
      if (rows.isNotEmpty) diagnosis(SeriesAnalysis(rows)),
    ].join('\n');
    if (rows.isNotEmpty) {
      ReportScope.read(
        context,
      )?.record('MQTT 连接诊断', summary, observations: () => rows);
    }
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('MQTT 连接诊断'),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: SelectableText(
              [
                summary,
                '按当前会话最近 3000 条记录统计。上报仅统计本机收到的设备上行消息，排除保留消息回放，不能单独证明设备在线。',
                for (final r in rows.reversed.take(30))
                  '${trendStamp(r.at)}  ${r.status}  ${r.metrics.entries.map((e) => "${e.key} ${number(e.value)}").join(" · ")} ${r.detail}',
              ].join('\n'),
            ),
          ),
        ),
        actions: [
          if (rows.isNotEmpty) AnalysisButton(() => rows),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  final _listeners = <StreamSubscription<Object>>[];
  _ConnState state = _ConnState.idle;
  String? error;
  final messages = <MqttLogEntry>[];
  final topicCounts = <String, int>{};
  int unread = 0;

  int countFor(String filter) {
    if (!filter.contains('+') && !filter.contains('#')) {
      return topicCounts[filter] ?? 0;
    }
    var count = 0;
    for (final entry in topicCounts.entries) {
      if (MqttLiteClient.topicMatches(filter, entry.key)) count += entry.value;
    }
    return count;
  }

  /// 当前正在查看的连接不累计未读。
  bool focused = false;
  int received = 0;
  int sent = 0;
  bool _userClosed = true;
  Timer? _retry;
  bool disposed = false;

  String pubTopic = '';
  String pubPayload = '';
  int pubQos = 0;
  bool pubRetain = false;
  _PayloadFormat pubFormat = _PayloadFormat.json;

  bool get connected => state == _ConnState.connected;
  bool get retrying => _retry?.isActive ?? false;

  void _notify() {
    if (!disposed) onChange();
  }

  void _add(MqttLogEntry m) {
    if (disposed) return;
    if (_run case final run?) archive.add(run, m);
    messages.add(m);
    if (m.note == null) {
      topicCounts.update(m.topic, (n) => n + 1, ifAbsent: () => 1);
    }
    if (messages.length > 5000) {
      final oldest = messages.removeAt(0);
      if (oldest.note == null &&
          topicCounts.update(oldest.topic, (n) => n - 1) == 0) {
        topicCounts.remove(oldest.topic);
      }
    }
    _notify();
  }

  Future<void> connect({bool retry = false}) async {
    if (disposed || state == _ConnState.connecting || connected) return;
    final generation = ++_generation;
    _client?.dispose();
    _release();
    if (!retry || _run == null) {
      _run = archive.start(config.title);
      _add(MqttLogEntry.note('正在连接 ${config.url}'));
    }
    _retry?.cancel();
    _userClosed = false;
    state = _ConnState.connecting;
    error = null;
    _notify();
    final c = config;
    final dial = Stopwatch()..start();
    final phases = <String, double>{};
    if (!retry) offlineAt = null;
    final client = MqttLiteClient(
      onMetric: (label, ms) {
        if (disposed || generation != _generation) return;
        if (state == _ConnState.connecting) {
          phases['$label ms'] = ms;
        } else {
          _health(label, times: {'$label ms': ms});
        }
      },
      receiveSession: _receiveSession,
      host: c.host.trim(),
      port: c.port,
      clientId: c.clientId.trim(),
      username: c.username.trim(),
      password: c.password,
      transport: c.transport,
      path: c.path.trim().isEmpty ? '/mqtt' : c.path.trim(),
      keepAlive: c.keepAlive,
      cleanSession: c.cleanSession,
      allowBadCertificate: c.allowBadCertificate,
      will: c.willTopic.trim().isEmpty
          ? null
          : MqttWill(
              c.willTopic.trim(),
              utf8.encode(c.willPayload),
              qos: c.willQos,
              retain: c.willRetain,
            ),
    );
    _client = client;
    _listeners
      ..add(
        client.messages.listen((m) {
          if (disposed || generation != _generation) return;
          _messageHealth(m);
          received++;
          if (!focused) unread++;
          _add(
            MqttLogEntry(m.topic, m.payload, qos: m.qos, retained: m.retained),
          );
        }),
      )
      ..add(
        client.events.listen((e) {
          if (_client == client && !client.connected && connected) {
            state = _userClosed ? _ConnState.idle : _ConnState.error;
            error = _userClosed ? null : e;
            if (!_userClosed) {
              offlineAt = DateTime.now();
              _health('意外断开', failed: true, detail: e);
            }
            _add(MqttLogEntry.note(e));
            _release();
            client.dispose();
            _scheduleRetry();
          }
        }),
      );
    try {
      await client.connect();
      if (disposed || _userClosed || generation != _generation) {
        client.dispose();
        return;
      }
      _health(
        retry ? '重连成功' : '连接成功',
        times: {
          ...phases,
          '建连总耗时 ms': dial.elapsedMicroseconds / 1000,
          if (retry && offlineAt != null)
            '恢复耗时 ms':
                DateTime.now().difference(offlineAt!).inMicroseconds / 1000,
        },
      );
      offlineAt = null;
      state = _ConnState.connected;
      _add(MqttLogEntry.note('已连接 ${c.url}'));
      if (client.resumed) {
        final inactive = {
          ...c.removed,
          for (final sub in c.subs)
            if (!sub.enabled) sub.topic,
        };
        inactive.removeAll(c.subs.where((s) => s.enabled).map((s) => s.topic));
        for (final topic in inactive) {
          unawaited(_unsubscribeTopic(topic));
        }
      } else if (c.removed.isNotEmpty) {
        c.removed.clear();
        saveConfig();
      }
      unawaited(subscribeAll(c.subs));
    } catch (e) {
      client.dispose();
      if (disposed || generation != _generation) return;
      _release();
      state = _ConnState.error;
      error = errorText(e);
      offlineAt ??= DateTime.now();
      _health(
        retry ? '重连失败' : '连接失败',
        times: phases,
        failed: true,
        detail: error ?? '',
      );
      _add(MqttLogEntry.note('连接失败：$error'));
      _scheduleRetry();
    }
  }

  void _scheduleRetry() {
    if (_userClosed || !config.autoReconnect || disposed) return;
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 5), () {
      if (!_userClosed && !connected) {
        _add(MqttLogEntry.note('正在自动重连…'));
        connect(retry: true);
      }
    });
    _add(MqttLogEntry.note('5 秒后自动重连'));
  }

  void _release() {
    for (final l in _listeners) {
      l.cancel();
    }
    _listeners.clear();
    for (final sub in config.subs) {
      sub.confirmed = false;
    }
    _client = null;
  }

  Future<void> disconnect() async {
    final generation = ++_generation;
    _userClosed = true;
    if (retrying) _add(MqttLogEntry.note('已取消自动重连'));
    _retry?.cancel();
    final client = _client;
    _release();
    if (state == _ConnState.connecting) {
      client?.dispose();
      state = _ConnState.idle;
      _add(MqttLogEntry.note("已取消连接"));
      unawaited(archive.flush());
      return;
    }
    if (client != null) {
      await client.disconnect();
      client.dispose();
      if (disposed || generation != _generation) return;
      _health('主动断开');
      _add(MqttLogEntry.note('已断开'));
    }
    unawaited(archive.flush());
    state = _ConnState.idle;
    error = null;
    _notify();
  }

  Future<void> subscribeAll(Iterable<_MqttSub> items) async {
    final generation = _generation;
    final pending = items.where((item) => item.enabled).toList();
    // 限制待确认请求数量，断开后不再发送旧批次的剩余请求。
    for (var offset = 0; offset < pending.length; offset += 16) {
      if (disposed || !connected || generation != _generation) return;
      await Future.wait(pending.skip(offset).take(16).map(subscribe));
    }
  }

  Future<void> subscribe(_MqttSub sub) async {
    final client = _client;
    if (client == null ||
        !connected ||
        !sub.enabled ||
        !config.subs.contains(sub)) {
      return;
    }
    final rev = ++sub.revision;
    sub.error = null;
    config.removed.remove(sub.topic);
    try {
      final granted = await client.subscribe(sub.topic, qos: sub.qos);
      if (disposed ||
          _client != client ||
          rev != sub.revision ||
          !config.subs.contains(sub) ||
          !sub.enabled) {
        return;
      }
      sub.confirmed = granted != 0x80;
      sub.error = granted == 0x80 ? '代理拒绝订阅' : null;
      _add(
        MqttLogEntry.note(
          granted == 0x80
              ? '订阅被拒绝：${sub.topic}'
              : '已订阅 ${sub.topic}（QoS $granted）',
        ),
      );
    } catch (e) {
      if (disposed ||
          _client != client ||
          rev != sub.revision ||
          !config.subs.contains(sub) ||
          !sub.enabled) {
        return;
      }
      sub.error = errorText(e);
      _add(MqttLogEntry.note('订阅失败：${sub.topic}，${sub.error}'));
    }
  }

  Future<void> unsubscribe(_MqttSub sub) {
    sub.revision++;
    sub.confirmed = false;
    if (!config.cleanSession) config.removed.add(sub.topic);
    return _unsubscribeTopic(sub.topic);
  }

  Future<void> _unsubscribeTopic(String topic) async {
    final client = _client;
    if (client == null || !connected) return;
    try {
      await client.unsubscribe(topic);
      if (disposed || _client != client) return;
      if (config.removed.remove(topic)) saveConfig();
      _add(MqttLogEntry.note('已取消订阅 $topic'));
    } catch (e) {
      if (disposed || _client != client) return;
      _add(MqttLogEntry.note('取消订阅失败：$topic · ${errorText(e)}'));
    }
  }

  Future<void> publish(
    String topic,
    List<int> payload,
    int qos,
    bool retain,
  ) async {
    final client = _client;
    if (client == null || !connected) throw StateError('未连接');
    await client.publish(topic, payload, qos: qos, retain: retain);
    if (disposed || _client != client) return;
    sent++;
    _add(
      MqttLogEntry(topic, payload, qos: qos, retained: retain, outgoing: true),
    );
  }

  void clear() {
    messages.clear();
    topicCounts.clear();
    received = sent = unread = 0;
    _notify();
  }

  void dispose() {
    disposed = true;
    unawaited(archive.flush());
    _userClosed = true;
    _retry?.cancel();
    final client = _client;
    _release();
    client?.dispose();
  }
}

/// 仿 MQTTX：多连接管理、订阅着色、聊天式消息流、多格式载荷与发布历史。
class MqttTool extends StatefulWidget {
  const MqttTool({super.key, this.store, this.archive, this.takeTopic});
  final String? Function()? takeTopic;
  final File? store;
  final MqttArchive? archive;

  @override
  State<MqttTool> createState() => _MqttToolState();
}

class _MqttToolState extends State<MqttTool> {
  File get _store =>
      widget.store ?? AppSupportPaths.file('net_tools_mqtt.json');
  MqttArchive get _archive => widget.archive ?? MqttArchive.shared;
  List<String> _legacyChannels = const [];
  String _lastCode = sampleDeviceCode;
  bool _connectionsCollapsed = false;
  bool _topicsCollapsed = false;
  bool _showTopics = false;

  void _toggleConnections() =>
      setState(() => _connectionsCollapsed = !_connectionsCollapsed);
  void _toggleTopics() => setState(() => _topicsCollapsed = !_topicsCollapsed);

  final _sessions = <_MqttSession>[];
  final _history = <String>[];
  _MqttSession? _selected;
  _MqttConfig? _editing;
  bool _editingNew = false;

  @override
  void initState() {
    super.initState();
    try {
      final data = jsonDecode(_store.readAsStringSync()) as Map;
      for (final c in (data['connections'] as List? ?? const [])) {
        _sessions.add(
          _MqttSession(
            _MqttConfig.fromJson((c as Map).cast<String, dynamic>()),
            _changed,
            _archive,
            _save,
          ),
        );
      }
      // 兼容旧配置，保留用户原有记录，不再收集或展示已用频道。
      _legacyChannels = (data['channels'] as List? ?? [])
          .whereType<String>()
          .toList();
      _showTopics = data['showTopics'] == true;
      _lastCode = data['deviceCode'] as String? ?? sampleDeviceCode;
      _history.addAll((data['history'] as List? ?? const []).cast<String>());
    } catch (_) {}
    _selected = _sessions.isEmpty ? null : _sessions.first;
  }

  @override
  void dispose() {
    for (final s in _sessions) {
      s.dispose();
    }
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _save() {
    try {
      _store.parent.createSync(recursive: true);
      _store.writeAsStringSync(
        jsonEncode({
          if (_legacyChannels.isNotEmpty) 'channels': _legacyChannels,
          'deviceCode': _lastCode,
          'showTopics': _showTopics,
          'connections': [for (final s in _sessions) s.config.toJson()],
          'history': _history.take(30).toList(),
        }),
      );
    } catch (e) {
      if (mounted) AppToast.show(context, '保存 MQTT 配置失败 · $e');
    }
  }

  void _newConnection() => setState(() {
    _editing = _MqttConfig(
      id: _randomId('c'),
      name: '新连接 ${_sessions.length + 1}',
    );
    _editingNew = true;
  });

  void _edit(_MqttSession s) => setState(() {
    _editing = _MqttConfig.fromJson(s.config.toJson());
    _editingNew = false;
  });

  Future<void> _saveConfig(_MqttConfig config, bool connect) async {
    _MqttSession session;
    if (_editingNew) {
      session = _MqttSession(config, _changed, _archive, _save);
      _sessions.add(session);
    } else {
      final old = _sessions.firstWhere((s) => s.config.id == config.id);
      if (config.cleanSession ||
          config.url != old.config.url ||
          config.clientId != old.config.clientId ||
          config.username != old.config.username) {
        config.removed.clear();
      }
      await old.disconnect();
      if (!mounted || !_sessions.contains(old)) return;
      old.dispose();
      session = _MqttSession(config, _changed, _archive, _save)
        ..messages.addAll(old.messages)
        ..topicCounts.addAll(old.topicCounts)
        ..received = old.received
        ..sent = old.sent
        ..pubTopic = old.pubTopic
        ..pubPayload = old.pubPayload
        ..pubFormat = old.pubFormat
        ..pubQos = old.pubQos
        ..pubRetain = old.pubRetain
        ..showPublish = old.showPublish;
      _sessions[_sessions.indexOf(old)] = session;
    }
    setState(() {
      _selected = session;
      _editing = null;
    });
    _save();
    if (connect) unawaited(session.connect());
  }

  Future<void> _delete(_MqttSession s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除连接'),
        content: Text('确定删除「${s.config.title}」？已保存的历史日志仍可查看。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              '删除',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await s.disconnect();
    if (!mounted) return;
    s.dispose();
    setState(() {
      _sessions.remove(s);
      if (_selected == s) {
        _selected = _sessions.isEmpty ? null : _sessions.first;
      }
    });
    _save();
  }

  void _duplicate(_MqttSession s) {
    final json = s.config.toJson()
      ..remove('removed')
      ..['id'] = _randomId('c')
      ..['name'] = '${s.config.title} 副本'
      ..['clientId'] = _randomId();
    final session = _MqttSession(
      _MqttConfig.fromJson(json),
      _changed,
      _archive,
      _save,
    );
    setState(() {
      _sessions.add(session);
      _selected = session;
    });
    _save();
  }

  NetStatus get _status {
    final s = _selected;
    if (_editing != null) return const NetStatus.idle('编辑连接');
    if (s == null) return const NetStatus.idle('没有连接');
    if (s.retrying) return const NetStatus.warn('等待自动重连');
    return switch (s.state) {
      _ConnState.idle => const NetStatus.idle('未连接'),
      _ConnState.connecting => NetStatus.running('正在连接 ${s.config.url}'),
      _ConnState.connected => NetStatus.ok('已连接 · ${s.config.url}'),
      _ConnState.error => NetStatus.error(s.error ?? '连接失败'),
    };
  }

  @override
  Widget build(BuildContext context) {
    final editing = _editing;
    final selected = _selected;
    for (final s in _sessions) {
      s.focused = editing == null && s == selected;
    }
    final collapsed = _connectionsCollapsed && _topicsCollapsed;
    final connectionRail = _connectionsCollapsed
        ? ProtocolRail(label: '连接', onExpand: _toggleConnections)
        : null;
    final connections = _ConnectionList(
      onCollapse: _toggleConnections,
      sessions: _sessions,
      selected: editing == null ? selected : null,
      onSelect: (s) => setState(() {
        _editing = null;
        _selected = s..unread = 0;
      }),
      onNew: _newConnection,
      onEdit: _edit,
      onDelete: _delete,
      onDuplicate: _duplicate,
    );
    final live = editing == null && selected != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        children: [
          ProtocolToolbar(
            status: _status,
            child: LayoutBuilder(
              builder: (context, bounds) => Row(
                children: [
                  if (live)
                    IconButton(
                      tooltip: collapsed ? '展开侧栏' : '收起侧栏',
                      icon: Icon(
                        collapsed
                            ? Icons.view_sidebar_outlined
                            : Icons.vertical_split_outlined,
                        size: 19,
                      ),
                      onPressed: () => setState(() {
                        _connectionsCollapsed = !collapsed;
                        _topicsCollapsed = !collapsed;
                      }),
                    ),
                  Expanded(
                    child: Row(
                      children: [
                        Flexible(
                          child: Tooltip(
                            message: live
                                ? '${selected.config.url} · ${selected.config.clientId}'
                                : 'MQTT',
                            child: Text(
                              editing != null
                                  ? (_editingNew ? '新建连接' : '编辑连接')
                                  : selected?.config.title ?? 'MQTT',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        if (live)
                          Flexible(
                            flex: 2,
                            child: NetStatusChip(_status, compact: true),
                          ),
                      ],
                    ),
                  ),
                  if (live) ...[
                    if (bounds.maxWidth > 580)
                      Text(
                        '收 ${selected.received} · 发 ${selected.sent}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    IconButton(
                      tooltip: 'MQTT 连接诊断',
                      onPressed: () => selected.showHealth(context),
                      icon: const Icon(Icons.monitor_heart_outlined, size: 18),
                    ),
                    IconButton(
                      tooltip: '编辑连接',
                      onPressed: () => _edit(selected),
                      icon: const Icon(Icons.edit_outlined, size: 18),
                    ),
                  ],
                  if (bounds.maxWidth < 490)
                    IconButton(
                      tooltip: '历史日志',
                      onPressed: () => _openHistory(context, _archive),
                      icon: const Icon(Icons.history, size: 18),
                    )
                  else
                    TextButton.icon(
                      onPressed: () => _openHistory(context, _archive),
                      icon: const Icon(Icons.history, size: 17),
                      label: const Text('历史日志'),
                    ),
                  if (live) ...[
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 120,
                      child:
                          selected.connected ||
                              selected.retrying ||
                              selected.state == _ConnState.connecting
                          ? NetButton(
                              label: selected.connected
                                  ? '断开'
                                  : selected.retrying
                                  ? '取消重连'
                                  : '取消',
                              primary: false,
                              icon: Icons.link_off,
                              onPressed: selected.disconnect,
                            )
                          : NetButton(
                              label: '连接',
                              icon: Icons.link,
                              onPressed: selected.config.host.isEmpty
                                  ? () => _edit(selected)
                                  : () => selected.connect(),
                            ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          ValueListenableBuilder<String?>(
            valueListenable: _archive.warning,
            builder: (_, error, _) => error == null
                ? const SizedBox.shrink()
                : NetBanner(error, onClose: () => _archive.error = null),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: !live
                ? NetSplit(
                    axis: Axis.horizontal,
                    initial: 0.22,
                    minFirst: 182,
                    minSecond: 450,
                    first: connections,
                    collapsedFirst: connectionRail,
                    second: editing != null
                        ? _ConnectionForm(
                            key: ValueKey(editing.id),
                            config: editing,
                            isNew: _editingNew,
                            onSave: _saveConfig,
                            onCancel: () => setState(() => _editing = null),
                          )
                        : _EmptyState(onNew: _newConnection),
                  )
                : _SessionView(
                    key: ValueKey(selected.config.id),
                    session: selected,
                    takeTopic: widget.takeTopic,
                    history: _history,
                    connections: connections,
                    connectionRail: connectionRail,
                    topicsCollapsed: _topicsCollapsed,
                    onToggleTopics: _toggleTopics,
                    showTopics: _showTopics,
                    onToggleNames: () {
                      setState(() => _showTopics = !_showTopics);
                      _save();
                    },
                    deviceCode: _lastCode,
                    onDeviceCode: (v) => _lastCode = v,
                    onConfigChanged: () {
                      if (!mounted) return;
                      setState(() {});
                      _save();
                    },
                    onPublished: (payload) {
                      _history
                        ..remove(payload)
                        ..insert(0, payload);
                      if (_history.length > 30) _history.removeLast();
                      _save();
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onNew});

  final VoidCallback onNew;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return NetPanel(
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.hub_outlined, size: 48, color: scheme.primary),
            const SizedBox(height: 12),
            const Text(
              '还没有 MQTT 连接',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              '新建一个连接，填写代理地址后即可订阅和发布消息。',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            NetButton(label: '新建连接', icon: Icons.add, onPressed: onNew),
          ],
        ),
      ),
    );
  }
}

class _ConnectionList extends StatelessWidget {
  const _ConnectionList({
    required this.onCollapse,
    required this.sessions,
    required this.selected,
    required this.onSelect,
    required this.onNew,
    required this.onEdit,
    required this.onDelete,
    required this.onDuplicate,
  });

  final VoidCallback onCollapse;
  final List<_MqttSession> sessions;
  final _MqttSession? selected;
  final ValueChanged<_MqttSession> onSelect;
  final VoidCallback onNew;
  final ValueChanged<_MqttSession> onEdit;
  final ValueChanged<_MqttSession> onDelete;
  final ValueChanged<_MqttSession> onDuplicate;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return NetPanel(
      padding: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    '连接',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  tooltip: '新建连接',
                  visualDensity: VisualDensity.compact,
                  onPressed: onNew,
                  icon: Icon(Icons.add, size: 18, color: scheme.primary),
                ),
                ProtocolCollapseButton('连接', onCollapse),
              ],
            ),
          ),
          Divider(height: 1, color: scheme.outline),
          Expanded(
            child: sessions.isEmpty
                ? Center(
                    child: Text(
                      '暂无连接',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView(
                    key: const PageStorageKey('mqtt-connections'),
                    padding: const EdgeInsets.all(6),
                    children: [for (final s in sessions) _item(context, s)],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _item(BuildContext context, _MqttSession s) {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (s.state) {
      _ConnState.connected => netStateColor(context, NetState.ok),
      _ConnState.connecting => netStateColor(context, NetState.warn),
      _ConnState.error => netStateColor(context, NetLog.failure(s.error ?? '')),
      _ConnState.idle => scheme.outline,
    };
    final isSelected = s == selected;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: isSelected
            ? scheme.primary.withValues(alpha: 0.14)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => onSelect(s),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 2, 8),
            child: Row(
              children: [
                Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                    boxShadow: s.connected
                        ? [
                            BoxShadow(
                              color: color.withValues(alpha: 0.5),
                              blurRadius: 6,
                            ),
                          ]
                        : null,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.config.title,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: isSelected ? scheme.primary : null,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        s.config.host.isEmpty
                            ? '未填写地址'
                            : '${s.config.host}:${s.config.port}',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (s.unread > 0 && !isSelected)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      s.unread > 99 ? '99+' : '${s.unread}',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: scheme.onPrimary,
                      ),
                    ),
                  ),
                PopupMenuButton<String>(
                  tooltip: '更多',
                  popUpAnimationStyle: AnimationStyle.noAnimation,
                  iconSize: 16,
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.more_vert,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                  onSelected: (v) => switch (v) {
                    'edit' => onEdit(s),
                    'copy' => onDuplicate(s),
                    _ => onDelete(s),
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'edit', child: Text('编辑')),
                    PopupMenuItem(value: 'copy', child: Text('复制连接')),
                    PopupMenuItem(value: 'delete', child: Text('删除')),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ConnectionForm extends StatefulWidget {
  const _ConnectionForm({
    super.key,
    required this.config,
    required this.isNew,
    required this.onSave,
    required this.onCancel,
  });

  final _MqttConfig config;
  final bool isNew;
  final Future<void> Function(_MqttConfig config, bool connect) onSave;
  final VoidCallback onCancel;

  @override
  State<_ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends State<_ConnectionForm> {
  late final c = widget.config;
  late final _name = TextEditingController(text: c.name);
  late final _host = TextEditingController(text: c.host);
  late final _port = TextEditingController(text: '${c.port}');
  late final _path = TextEditingController(text: c.path);
  late final _clientId = TextEditingController(text: c.clientId);
  late final _user = TextEditingController(text: c.username);
  late final _pass = TextEditingController(text: c.password);
  late final _keepAlive = NetNumber(
    '保活（整秒）',
    '${c.keepAlive}',
    1,
    65535,
    const ['15', '30', '60', '120', '300'],
    zeroLabel: '关闭',
  );
  late final _willTopic = TextEditingController(text: c.willTopic);
  late final _willPayload = TextEditingController(text: c.willPayload);

  @override
  void dispose() {
    for (final t in [
      _name,
      _host,
      _port,
      _path,
      _clientId,
      _user,
      _pass,
      _keepAlive,
      _willTopic,
      _willPayload,
    ]) {
      t.dispose();
    }
    super.dispose();
  }

  void _submit(bool connect) {
    final host = requireInput(context, _host, '服务器地址');
    if (host == null) return;
    final port = int.tryParse(_port.text.trim());
    if (port == null || port <= 0 || port > 65535) {
      AppToast.show(context, '端口无效');
      return;
    }
    if (_clientId.text.trim().isEmpty && !c.cleanSession) {
      AppToast.show(context, '关闭 Clean Session 时必须填写 Client ID');
      return;
    }
    final keepAlive = _keepAlive.read(context);
    if (keepAlive == null) return;
    c
      ..name = _name.text.trim()
      ..host = host
      ..port = port
      ..path = _path.text.trim()
      ..clientId = _clientId.text.trim()
      ..username = _user.text.trim()
      ..password = _pass.text
      ..keepAlive = keepAlive
      ..willTopic = _willTopic.text.trim()
      ..willPayload = _willPayload.text;
    widget.onSave(c, connect);
  }

  Widget _section(String title, List<Widget> children) {
    final scheme = Theme.of(context).colorScheme;
    final icon = switch (title) {
      '连接地址' => Icons.dns_outlined,
      '身份验证' => Icons.person_outline,
      '会话设置' => Icons.tune,
      _ => Icons.notifications_outlined,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: NetPanel(
        padding: 14,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, size: 18, color: scheme.primary),
                const SizedBox(width: 8),
                Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: children,
            ),
          ],
        ),
      ),
    );
  }

  Widget _check(String label, bool value, ValueChanged<bool> onChanged) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Checkbox(value: value, onChanged: (v) => setState(() => onChanged(v!))),
      Text(label, style: const TextStyle(fontSize: 13)),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return NetPanel(
      padding: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '连接配置和密码保存在本机。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 10),
                  _section('连接地址', [
                    NetField(controller: _name, label: '名称', width: 200),
                    NetDropdown<MqttTransport>(
                      label: '协议',
                      value: c.transport,
                      width: 120,
                      items: {
                        for (final t in MqttTransport.values) t: t.scheme,
                      },
                      onChanged: (v) => setState(() {
                        if ('${c.transport.defaultPort}' == _port.text.trim()) {
                          _port.text = '${v.defaultPort}';
                        }
                        c.transport = v;
                      }),
                    ),
                    NetField(
                      controller: _host,
                      label: '服务器地址',
                      hint: '示例：broker.example.com',
                      width: 240,
                    ),
                    NetField(controller: _port, label: '端口', width: 90),
                    if (c.transport.web)
                      NetField(
                        controller: _path,
                        label: '路径',
                        hint: '/mqtt',
                        width: 110,
                      ),
                  ]),
                  _section('身份验证', [
                    NetField(
                      controller: _clientId,
                      label: 'Client ID',
                      width: 220,
                    ),
                    IconButton(
                      tooltip: '随机生成',
                      onPressed: () =>
                          setState(() => _clientId.text = _randomId()),
                      icon: const Icon(Icons.refresh, size: 18),
                    ),
                    NetField(controller: _user, label: '用户名', width: 160),
                    NetField(
                      controller: _pass,
                      label: '密码',
                      width: 220,
                      obscure: true,
                    ),
                    if (c.transport.secure)
                      _check(
                        '允许自签证书',
                        c.allowBadCertificate,
                        (v) => c.allowBadCertificate = v,
                      ),
                  ]),
                  _section('会话设置', [
                    _keepAlive.field(enabled: true, width: 142),
                    _check('清除上次会话', c.cleanSession, (v) => c.cleanSession = v),
                    _check(
                      '断线自动重连',
                      c.autoReconnect,
                      (v) => c.autoReconnect = v,
                    ),
                  ]),
                  _section('异常断线通知', [
                    NetField(
                      controller: _willTopic,
                      label: '通知主题',
                      hint: '留空不启用',
                      width: 220,
                    ),
                    NetDropdown<int>(
                      label: 'QoS',
                      value: c.willQos,
                      width: 90,
                      items: const {0: '0', 1: '1', 2: '2'},
                      onChanged: (v) => setState(() => c.willQos = v),
                    ),
                    _check('保留', c.willRetain, (v) => c.willRetain = v),
                    SizedBox(
                      width: 480,
                      child: NetField(
                        controller: _willPayload,
                        label: '通知内容',
                        width: null,
                        maxLines: 2,
                      ),
                    ),
                  ]),
                ],
              ),
            ),
          ),
          Divider(height: 1, color: Theme.of(context).colorScheme.outline),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 8,
              children: [
                NetButton(
                  label: '取消',
                  primary: false,
                  onPressed: widget.onCancel,
                ),
                const SizedBox(width: 10),
                NetButton(
                  label: '保存',
                  primary: false,
                  onPressed: () => _submit(false),
                ),
                const SizedBox(width: 10),
                NetButton(
                  label: widget.isNew ? '保存并连接' : '保存并重新连接',
                  icon: Icons.link,
                  onPressed: () => _submit(true),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

enum _MsgFilter { all, received, sent }

class _SessionView extends StatefulWidget {
  final String? Function()? takeTopic;
  const _SessionView({
    this.takeTopic,
    super.key,
    required this.session,
    required this.history,
    required this.connections,
    required this.connectionRail,
    required this.topicsCollapsed,
    required this.onToggleTopics,
    required this.showTopics,
    required this.onToggleNames,
    required this.deviceCode,
    required this.onDeviceCode,
    required this.onConfigChanged,
    required this.onPublished,
  });

  final _MqttSession session;
  final List<String> history;
  final Widget connections;
  final Widget? connectionRail;
  final bool topicsCollapsed;
  final VoidCallback onToggleTopics;
  final bool showTopics;
  final VoidCallback onToggleNames;
  final String deviceCode;
  final ValueChanged<String> onDeviceCode;
  final VoidCallback onConfigChanged;
  final ValueChanged<String> onPublished;

  @override
  State<_SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<_SessionView> {
  _MqttSession get s => widget.session;
  late final _topic = TextEditingController(text: s.pubTopic);
  late final _payload = TextEditingController(text: s.pubPayload);
  final _feedKey = GlobalKey();
  var _channels = _ChannelFilter();
  final _collapsedGroups = <String?>{};
  String? get _device => _channels.device;

  void _filterDevice(String? code) => setState(() {
    _channels = _ChannelFilter(mode: _channels.mode, device: code);
  });

  void _checkFilter() {
    if (_device != null && !s.config.subs.any((sub) => sub.device == _device)) {
      _channels = _ChannelFilter(mode: _channels.mode);
    }
  }

  bool _publishing = false;

  @override
  void initState() {
    super.initState();
    _consumeDraft();
    _topic.addListener(() => s.pubTopic = _topic.text);
    _payload.addListener(() => s.pubPayload = _payload.text);
  }

  @override
  void dispose() {
    _topic.dispose();
    _payload.dispose();
    super.dispose();
  }

  Color? _colorFor(String topic) {
    for (final sub in s.config.subs) {
      if (sub.enabled && MqttLiteClient.topicMatches(sub.topic, topic)) {
        return sub.color;
      }
    }
    return null;
  }

  @override
  void didUpdateWidget(_SessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _consumeDraft();
  }

  void _consumeDraft() {
    final topic = widget.takeTopic?.call();
    if (topic == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _addSub(initial: topic);
    });
  }

  Future<void> _addSub({
    _MqttSub? editing,
    bool device = false,
    String? initial,
  }) async {
    final choice = await showDialog<_ChannelChoice>(
      context: context,
      animationStyle: AnimationStyle.noAnimation,
      builder: (_) => _ChannelDialog(
        initial: initial,
        editing: editing,
        device: device,
        code: _device ?? widget.deviceCode,
        existing: s.config.subs,
        color: _topicColors[s.config.subs.length % _topicColors.length],
      ),
    );
    if (!mounted || choice == null) return;
    if (choice.code != null) widget.onDeviceCode(choice.code!);
    final subs = s.config.subs;
    final pending = <_MqttSub>[];
    var aliasChanged = false;
    if (editing != null) {
      final next = choice.subs.single..enabled = editing.enabled;
      if (editing.topic == next.topic &&
          editing.qos == next.qos &&
          editing.error == null) {
        // 只编辑展示信息时保留原订阅确认状态，避免重复接收保留消息。
        editing.alias = next.alias;
        editing.color = next.color;
        widget.onConfigChanged();
        return;
      }
      if (editing.topic != next.topic && editing.enabled) {
        unawaited(s.unsubscribe(editing));
      }
      subs[subs.indexOf(editing)] = next;
      if (_channels.topics.contains(editing.topic)) {
        _channels = _channels.withTopics(
          _channels.topics.map((t) => t == editing.topic ? next.topic : t),
        );
      }
      if (next.enabled) pending.add(next);
    } else {
      final byName = {for (final sub in subs) sub.topic: sub};
      for (final item in choice.subs) {
        final previous = byName[item.topic];
        if (previous == null) {
          subs.add(item);
          pending.add(item);
        } else {
          if (choice.editedAliases.contains(item.topic) &&
              previous.alias != item.alias) {
            previous.alias = item.alias;
            aliasChanged = true;
          }
          if (!previous.enabled || previous.error != null) {
            previous.enabled = true;
            pending.add(previous);
          }
        }
      }
    }
    final changedTopics = editing == null ? pending : choice.subs;
    _collapsedGroups.removeAll(changedTopics.map((sub) => sub.device));
    if (_device != null && changedTopics.any((sub) => sub.device != _device)) {
      _channels = _ChannelFilter(mode: _channels.mode);
    }
    _checkFilter();
    for (final sub in pending) {
      s.config.removed.remove(sub.topic);
    }
    widget.onConfigChanged();
    if (pending.isEmpty && editing == null) {
      AppToast.show(context, aliasChanged ? '已更新频道别名' : '所选频道已添加');
      return;
    }
    if (!s.connected) {
      AppToast.show(context, '已保存，连接后自动订阅');
      return;
    }
    await s.subscribeAll(pending);
  }

  Future<void> _toggleSub(_MqttSub sub) async {
    sub.enabled = !sub.enabled;
    if (sub.enabled) s.config.removed.remove(sub.topic);
    final request = sub.enabled ? s.subscribe(sub) : s.unsubscribe(sub);
    widget.onConfigChanged();
    await request;
  }

  Future<void> _removeSub(_MqttSub sub) async {
    s.config.subs.remove(sub);
    _checkFilter();
    if (_channels.topics.contains(sub.topic)) {
      _channels = _channels.withTopics(
        _channels.topics.where((topic) => topic != sub.topic),
      );
    }
    final request = s.unsubscribe(sub);
    widget.onConfigChanged();
    await request;
  }

  Future<void> _publish() async {
    final topic = _topic.text.trim();
    if (topic.isEmpty) {
      AppToast.show(context, '请输入发布主题');
      return;
    }
    if (topic.contains('#') || topic.contains('+')) {
      AppToast.show(context, '发布主题不能包含通配符 + 或 #');
      return;
    }
    final input = _payload.text;
    List<int> payload;
    try {
      payload = s.pubFormat.encode(input);
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    setState(() => _publishing = true);
    try {
      await s.publish(topic, payload, s.pubQos, s.pubRetain);
      if (mounted) widget.onPublished(input);
    } catch (e) {
      if (mounted) AppToast.show(context, '发布失败：${errorText(e)}');
    }
    if (mounted) setState(() => _publishing = false);
  }

  void _analyze(List<MqttLogEntry> visible) {
    final snapshot = TrafficSnapshot(DateTime.now());
    for (final m in visible) {
      if (m.note == null) {
        snapshot.add(m.topic, m.time, m.outgoing, m.payload.length);
      }
    }
    if (snapshot.total.count == 0) {
      AppToast.show(context, '当前筛选没有可分析的消息');
      return;
    }
    ReportScope.read(
      context,
    )?.record('MQTT 消息分析', '${s.config.title}\n${snapshot.report}');
    showTraffic(context, snapshot);
  }

  void _formatJson() {
    try {
      jsonDecode(_payload.text);
      _payload.text = jsonTextSpan(_payload.text, false).toPlainText();
    } catch (_) {
      AppToast.show(context, '内容不是有效的 JSON');
    }
  }

  @override
  Widget build(BuildContext context) {
    // 分组只影响展示，保留配置中的订阅顺序和重连顺序。
    final groups = <String?, List<_MqttSub>>{};
    for (final sub in s.config.subs) {
      (groups[sub.device] ??= []).add(sub);
    }
    final devices = groups.keys.whereType<String>().toList()..sort();
    final grouped = devices.length > 1 && _device == null;
    final feed = _MqttFeed(
      showDeviceSn: grouped,
      aliases: {
        for (final sub in s.config.subs)
          if (sub.alias.isNotEmpty) sub.topic: sub.alias,
      },
      showTopics: widget.showTopics,
      key: _feedKey,
      messages: s.messages,
      live: true,
      channels: _channels.active ? _channels : null,
      subscriptions: s.config.subs,
      onClear: s.clear,
      onAnalyze: _analyze,
      colorFor: _colorFor,
      onReuse: (entry) => setState(() {
        s.showPublish = true;
        _topic.text = entry.topic;
        _payload.text = s.pubFormat.decode(entry.payload);
      }),
    );
    final main = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: !s.showPublish
              ? feed
              : NetSplit(
                  initial: 0.64,
                  minFirst: 110,
                  minSecond: 165,
                  first: feed,
                  second: _publishPanel(context),
                ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => setState(() => s.showPublish = !s.showPublish),
            icon: Icon(
              s.showPublish ? Icons.expand_more : Icons.expand_less,
              size: 18,
            ),
            label: Text(s.showPublish ? '收起发布面板' : '展开发布面板'),
          ),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (_, bounds) {
        // 只有展开的栏需要预留可拖动的分隔条。收起任一栏后立即把空间还给消息。
        const rail = ProtocolRail.width + NetSplit.collapsedGap;
        const messagesMin = 344.0;
        final topicsMin = widget.topicsCollapsed
            ? rail
            : 204.0 + NetSplit.handleExtent;
        final connectionsMin = widget.connectionRail != null
            ? rail
            : 136.0 + NetSplit.handleExtent;
        final width = max(
          bounds.maxWidth,
          connectionsMin + topicsMin + messagesMin,
        );
        return SingleChildScrollView(
          primary: false,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: width,
            child: NetSplit(
              axis: Axis.horizontal,
              initialExtent: (width * 0.17).clamp(146.0, 192.0),
              minFirst: 136,
              minSecond: topicsMin + messagesMin,
              first: widget.connections,
              collapsedFirst: widget.connectionRail,
              second: NetSplit(
                axis: Axis.horizontal,
                initialExtent: (width * 0.24).clamp(212.0, 292.0),
                minFirst: 204,
                minSecond: messagesMin,
                first: _subsPanel(context, groups, devices, grouped),
                collapsedFirst: widget.topicsCollapsed
                    ? ProtocolRail(label: '频道', onExpand: widget.onToggleTopics)
                    : null,
                second: main,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _channelControls(List<_MqttSub> subs) {
    final scheme = Theme.of(context).colorScheme;
    final mode = _channels.mode;
    final selected = _channels.topics;
    final highlight = _channels.excluding ? scheme.error : scheme.primary;
    Widget action(String label, VoidCallback onTap, {bool active = false}) {
      return Expanded(
        child: Semantics(
          button: true,
          selected: active,
          child: Material(
            animationDuration: Duration.zero,
            color: active
                ? highlight.withValues(alpha: 0.13)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
            child: InkWell(
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.transparent,
              onTap: onTap,
              child: SizedBox(
                height: 30,
                child: Center(
                  child: Text(
                    label,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: active ? FontWeight.bold : FontWeight.w500,
                      color: active ? highlight : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    void select(Iterable<String> topics) =>
        setState(() => _channels = _channels.withTopics(topics));
    final visible = subs.map((sub) => sub.topic);
    return Padding(
      padding: const EdgeInsets.fromLTRB(5, 2, 5, 4),
      child: Column(
        children: [
          Row(
            children: [
              for (final option in _ChannelMode.values)
                action(option.label, () {
                  if (mode != option) {
                    setState(() => _channels = _channels.changeMode(option));
                  }
                }, active: mode == option),
            ],
          ),
          if (mode != _ChannelMode.single)
            Row(
              children: [
                action('全选', () => select(visible)),
                action(
                  '反选',
                  () => select(
                    visible.where((topic) => !selected.contains(topic)),
                  ),
                ),
                action('清空', () => select(const [])),
              ],
            ),
        ],
      ),
    );
  }

  Widget _subsPanel(
    BuildContext context,
    Map<String?, List<_MqttSub>> groups,
    List<String> devices,
    bool grouped,
  ) {
    final all = s.config.subs;
    final subscribedCount = all.where((sub) => sub.confirmed).length;
    final subs = _device == null ? all : groups[_device] ?? const <_MqttSub>[];
    final scheme = Theme.of(context).colorScheme;
    return NetPanel(
      padding: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 4, 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '已订阅频道：$subscribedCount 个',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: widget.showTopics ? '优先显示别名' : '显示完整频道',
                  isSelected: widget.showTopics,
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.tag, size: 18),
                  selectedIcon: Icon(
                    Icons.tag,
                    size: 18,
                    color: scheme.primary,
                  ),
                  onPressed: widget.onToggleNames,
                ),
                IconButton(
                  tooltip: '添加订阅',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _addSub(),
                  icon: Icon(Icons.add, size: 19, color: scheme.primary),
                ),
                ProtocolCollapseButton('频道', widget.onToggleTopics),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                Expanded(
                  child: PopupMenuButton<String>(
                    tooltip: '按设备筛选',
                    popUpAnimationStyle: AnimationStyle.noAnimation,
                    enabled: devices.isNotEmpty,
                    initialValue: _device ?? '',
                    onSelected: (v) => _filterDevice(v.isEmpty ? null : v),
                    itemBuilder: (_) => [
                      const PopupMenuItem(value: '', child: Text('全部设备')),
                      for (final code in devices)
                        PopupMenuItem(value: code, child: Text(code)),
                    ],
                    child: Row(
                      children: [
                        Icon(
                          Icons.filter_list,
                          size: 15,
                          color: _device == null
                              ? scheme.onSurfaceVariant
                              : scheme.primary,
                        ),
                        const SizedBox(width: 3),
                        Expanded(
                          child: Text(
                            _device ?? '全部设备',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: _device == null
                                  ? scheme.onSurfaceVariant
                                  : scheme.primary,
                            ),
                          ),
                        ),
                        const Icon(Icons.arrow_drop_down, size: 17),
                      ],
                    ),
                  ),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    minimumSize: const Size(60, 32),
                  ),
                  onPressed: () => _addSub(device: true),
                  child: const Text('快速订阅设备', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ),
          if (subs.isNotEmpty) _channelControls(subs),
          const Divider(height: 1),
          Expanded(
            child: subs.isEmpty
                ? Center(
                    child: TextButton.icon(
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('添加订阅'),
                      onPressed: () => _addSub(),
                    ),
                  )
                : SelectionArea(
                    child: CustomScrollView(
                      key: PageStorageKey((
                        'mqtt-topics',
                        s.config.id,
                        _device,
                        grouped,
                      )),
                      primary: false,
                      slivers: [
                        if (grouped)
                          for (final code in <String?>[
                            ...devices,
                            if (groups.containsKey(null)) null,
                          ])
                            _deviceGroup(context, code, groups[code]!)
                        else
                          _channelRows(subs),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _channelRows(List<_MqttSub> subs, {bool grouped = false}) =>
      SliverPadding(
        padding: const EdgeInsets.all(5),
        sliver: SliverList.builder(
          itemCount: subs.length,
          itemBuilder: (context, i) =>
              _subItem(context, subs[i], grouped: grouped),
        ),
      );

  Widget _deviceGroup(BuildContext context, String? code, List<_MqttSub> subs) {
    final scheme = Theme.of(context).colorScheme;
    final name = code ?? '其他频道';
    final collapsed = _collapsedGroups.contains(code);
    final multi = _channels.mode != _ChannelMode.single;
    final selected = subs
        .where((s) => _channels.topics.contains(s.topic))
        .length;
    final all = selected == subs.length;
    final action = _channels.excluding ? '排除' : '选择';
    final color = _channels.excluding ? scheme.error : scheme.primary;

    return SliverMainAxisGroup(
      key: ValueKey(('mqtt-group', code)),
      slivers: [
        PinnedHeaderSliver(
          child: Material(
            color: scheme.surfaceContainerHigh,
            animationDuration: Duration.zero,
            child: Row(
              children: [
                Expanded(
                  child: Tooltip(
                    message: '${collapsed ? "展开" : "收起"} $name',
                    child: InkWell(
                      splashFactory: NoSplash.splashFactory,
                      onTap: () => setState(() {
                        if (collapsed) {
                          _collapsedGroups.remove(code);
                        } else {
                          _collapsedGroups.add(code);
                        }
                      }),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 8,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              collapsed
                                  ? Icons.chevron_right
                                  : Icons.expand_more,
                              size: 17,
                            ),
                            const SizedBox(width: 3),
                            Expanded(
                              child: Text(
                                name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 12,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                            const SizedBox(width: 3),
                            Text(
                              multi
                                  ? '$selected/${subs.length}'
                                  : '${subs.length}',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: selected > 0
                                    ? color
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (multi)
                  IconButton(
                    tooltip: '${all ? "取消$action" : action} $name 的所有频道',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        setState(() => _channels = _channels.toggleGroup(subs)),
                    icon: Icon(
                      all
                          ? Icons.check_box
                          : selected == 0
                          ? Icons.check_box_outline_blank
                          : Icons.indeterminate_check_box,
                      size: 17,
                      color: selected > 0 ? color : scheme.onSurfaceVariant,
                    ),
                  )
                else if (code != null)
                  IconButton(
                    tooltip: '只看 $code',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _filterDevice(code),
                    icon: Icon(
                      Icons.filter_alt_outlined,
                      size: 17,
                      color: scheme.primary,
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (!collapsed) _channelRows(subs, grouped: true),
      ],
    );
  }

  Widget _subItem(BuildContext context, _MqttSub sub, {required bool grouped}) {
    final scheme = Theme.of(context).colorScheme;
    final focused = _channels.topics.contains(sub.topic);
    final excluded = focused && _channels.excluding;
    final selectedColor = excluded ? scheme.error : scheme.primary;
    final foreground = excluded
        ? scheme.onErrorContainer
        : scheme.onPrimaryContainer;
    final count = s.countFor(sub.topic);
    final device = sub.device;
    final detail = device == null
        ? sub.topic
        : grouped && sub.topic.startsWith('device/$device/')
        ? sub.topic.substring('device/$device/'.length)
        : device;
    final title = widget.showTopics || sub.alias.isEmpty
        ? sub.topic
        : sub.alias;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        animationDuration: Duration.zero,
        color: excluded
            ? scheme.errorContainer
            : focused
            ? scheme.primaryContainer
            : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(
            color: focused ? selectedColor : Colors.transparent,
            width: 1.4,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          splashFactory: NoSplash.splashFactory,
          highlightColor: Colors.transparent,
          onTap: () => setState(() => _channels = _channels.toggle(sub.topic)),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 5, 0, 5),
            child: Row(
              children: [
                if (focused)
                  Icon(
                    excluded ? Icons.remove_circle : Icons.check_circle,
                    size: 16,
                    color: foreground,
                  )
                else
                  Icon(
                    _channels.mode == _ChannelMode.single
                        ? Icons.circle
                        : Icons.check_box_outline_blank,
                    color: sub.color,
                    size: _channels.mode == _ChannelMode.single ? 10 : 16,
                  ),
                const SizedBox(width: 6),
                Expanded(
                  child: Tooltip(
                    message: sub.topic,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: title == sub.topic ? 2 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: focused
                                ? FontWeight.w800
                                : FontWeight.w600,
                            fontSize: 13,
                            color: focused ? foreground : null,
                            decoration: sub.enabled
                                ? null
                                : TextDecoration.lineThrough,
                          ),
                        ),
                        Text(
                          sub.error ??
                              '${sub.enabled ? "QoS ${sub.qos}" : "已暂停"}${title == sub.topic ? "" : " · $detail"}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: sub.error != null
                                ? scheme.error
                                : focused
                                ? foreground
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Tooltip(
                  message: '当前保留的收发消息',
                  child: Container(
                    decoration: BoxDecoration(
                      color: focused
                          ? selectedColor
                          : scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      '$count',
                      key: ValueKey('count:${sub.topic}'),
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 11,
                        color: focused
                            ? (excluded ? scheme.onError : scheme.onPrimary)
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: '频道操作',
                  popUpAnimationStyle: AnimationStyle.noAnimation,
                  style: IconButton.styleFrom(
                    minimumSize: const Size(30, 34),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  iconSize: 17,
                  padding: EdgeInsets.zero,
                  onSelected: (v) {
                    switch (v) {
                      case 'edit':
                        _addSub(editing: sub);
                      case 'pause':
                        _toggleSub(sub);
                      case 'copy':
                        copyText(context, sub.topic);
                      case 'remove':
                        _removeSub(sub);
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'edit', child: Text('编辑订阅')),
                    PopupMenuItem(
                      value: 'pause',
                      child: Text(sub.enabled ? '暂停订阅' : '恢复订阅'),
                    ),
                    const PopupMenuItem(value: 'copy', child: Text('复制频道')),
                    const PopupMenuItem(
                      value: 'remove',
                      child: Text('取消订阅并删除'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _publishPanel(BuildContext context) {
    final topic = NetField(
      controller: _topic,
      label: '发布主题',
      hint: '示例：device/001/cmd',
      width: null,
    );
    final options = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        NetDropdown<int>(
          label: 'QoS',
          value: s.pubQos,
          width: 76,
          items: const {0: '0', 1: '1', 2: '2'},
          onChanged: (v) => setState(() => s.pubQos = v),
        ),
        const SizedBox(width: 8),
        NetDropdown<_PayloadFormat>(
          label: '格式',
          value: s.pubFormat,
          width: 112,
          items: {for (final f in _PayloadFormat.values) f: f.label},
          onChanged: (v) => setState(() => s.pubFormat = v),
        ),
        SizedBox(
          height: 40,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Checkbox(
                value: s.pubRetain,
                onChanged: (v) => setState(() => s.pubRetain = v!),
              ),
              const Text('Retain', style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
        if (s.pubFormat == _PayloadFormat.json)
          IconButton(
            tooltip: '格式化 JSON',
            onPressed: _formatJson,
            icon: const Icon(Icons.data_object, size: 18),
          ),
        PopupMenuButton<String>(
          tooltip: '发布历史',
          enabled: widget.history.isNotEmpty,
          icon: const Icon(Icons.history, size: 18),
          onSelected: (v) => setState(() => _payload.text = v),
          itemBuilder: (_) => [
            for (final h in widget.history)
              PopupMenuItem(
                value: h,
                child: SizedBox(
                  width: 320,
                  child: Text(
                    h.replaceAll('\n', ' '),
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
    return NetPanel(
      padding: 10,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final narrow = bounds.maxWidth < 600;
          return SingleChildScrollView(
            child: SizedBox(
              height: max(bounds.maxHeight, narrow ? 196.0 : 128.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (narrow) ...[
                    topic,
                    const SizedBox(height: 8),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: options,
                    ),
                  ] else
                    Row(
                      children: [
                        Expanded(child: topic),
                        const SizedBox(width: 8),
                        options,
                      ],
                    ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: CallbackShortcuts(
                            bindings: {
                              const SingleActivator(
                                LogicalKeyboardKey.enter,
                                meta: true,
                              ): _publish,
                              const SingleActivator(
                                LogicalKeyboardKey.enter,
                                control: true,
                              ): _publish,
                            },
                            child: TextField(
                              controller: _payload,
                              expands: true,
                              maxLines: null,
                              textAlignVertical: TextAlignVertical.top,
                              style: const TextStyle(
                                fontFamily: 'Menlo',
                                fontFamilyFallback: ['Consolas', 'monospace'],
                                fontSize: 12.5,
                              ),
                              decoration: InputDecoration(
                                hintText: switch (s.pubFormat) {
                                  _PayloadFormat.json => '示例：{"msg": "hello"}',
                                  _PayloadFormat.hex => '示例：01 03 00 00',
                                  _PayloadFormat.base64 => '示例：aGVsbG8=',
                                  _PayloadFormat.text => '消息内容',
                                },
                                contentPadding: const EdgeInsets.all(10),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Align(
                          alignment: Alignment.bottomCenter,
                          child: Tooltip(
                            message: '⌘/Ctrl + Enter',
                            child: NetButton(
                              label: '发布',
                              icon: Icons.send,
                              busy: _publishing,
                              onPressed: s.connected && !_publishing
                                  ? _publish
                                  : null,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
