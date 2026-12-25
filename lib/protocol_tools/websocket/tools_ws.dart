import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/app_support_paths.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../shared/hex_bytes.dart';
import '../../ui/app_toast.dart';
import '../protocol_layout.dart';
import 'ws_lite.dart';

enum _WsMode { client, server }

enum _LogFilter { all, data, control }

enum _SendType { text, json, hex }

enum _View { text, json, hex }

class _HeaderRow {
  _HeaderRow([String key = '', String value = '', this.enabled = true])
    : key = TextEditingController(text: key),
      value = TextEditingController(text: value);

  final TextEditingController key;
  final TextEditingController value;
  bool enabled;

  void dispose() {
    key.dispose();
    value.dispose();
  }
}

class _WsLog {
  _WsLog({
    required this.incoming,
    required this.kind,
    this.payload,
    this.peer = '',
    this.note,
    this.rttMs,
    this.closeCode,
  }) : time = DateTime.now();

  final DateTime time;
  final bool? incoming;

  /// 操作码；系统提示为 -1。
  final int kind;
  final Uint8List? payload;
  final String peer;
  final String? note;
  final double? rttMs;
  final int? closeCode;

  bool get isData => kind == WsOpcode.text || kind == WsOpcode.binary;
}

String _bytes(int n) => n < 1024
    ? '$n B'
    : n < 1024 * 1024
    ? '${(n / 1024).toStringAsFixed(1)} KB'
    : '${(n / 1024 / 1024).toStringAsFixed(1)} MB';

String _clock(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:'
    '${t.second.toString().padLeft(2, '0')}.${t.millisecond.toString().padLeft(3, '0')}';

/// WebSocket 调试：自定义请求头与子协议、PING / PONG 往返、关闭码、本地服务端。
class WebSocketTool extends StatefulWidget {
  const WebSocketTool({super.key});

  @override
  State<WebSocketTool> createState() => _WebSocketToolState();
}

class _WebSocketToolState extends State<WebSocketTool> {
  static File get _store => AppSupportPaths.file('net_tools_ws.json');

  _WsMode _mode = _WsMode.client;
  final _url = TextEditingController();
  final _port = TextEditingController(text: '8765');
  final _protocols = TextEditingController();
  final _headers = <_HeaderRow>[];
  final _autoPing = NetNumber.time(
    '定时 PING',
    '0',
    min: 100,
    max: 3600000,
    zeroLabel: '关闭',
  );
  final _payload = TextEditingController();
  final _pingPayload = TextEditingController();
  final _interval = NetNumber.time('发送间隔', '1', min: 10, max: 3600000);
  final _closeReason = TextEditingController();
  final _search = TextEditingController();
  final _history = <String>[];
  bool _autoPong = true;
  bool _allowBadCertificate = false;
  bool _autoReconnect = false;
  int _closeCode = 1000;

  bool _busy = false;
  WsConnection? _client;
  WsServer? _server;
  final _peers = <WsConnection, WsHandshake>{};
  WsConnection? _target;
  WsHandshake? _handshake;
  String? _failure;
  bool _userClosed = false;
  Timer? _reconnect;
  final _repeat = TimedSend();
  final _times = NetNumber('定时次数', '0', 1, 10000, const [
    '1',
    '3',
    '5',
    '10',
    '30',
    '100',
  ], zeroLabel: '持续');

  final _log = <_WsLog>[];
  _LogFilter _filter = _LogFilter.all;
  bool? _settingsCollapsed;
  final _settingsTab = <_WsMode, int>{};
  _View _view = _View.text;
  _SendType _sendType = _SendType.text;
  int _inCount = 0, _outCount = 0, _inBytes = 0, _outBytes = 0;
  final _rtts = <double>[];

  bool get _open => _client != null || _server != null;

  @override
  void initState() {
    super.initState();
    try {
      final data = jsonDecode(_store.readAsStringSync()) as Map;
      _url.text = data['url'] as String? ?? '';
      _protocols.text = data['protocols'] as String? ?? '';
      _port.text = '${data['port'] ?? 8765}';
      _autoPing.text = '${data['autoPing'] ?? 0}';
      _autoPong = data['autoPong'] as bool? ?? true;
      _allowBadCertificate = data['allowBadCertificate'] as bool? ?? false;
      _autoReconnect = data['autoReconnect'] as bool? ?? false;
      for (final h in (data['headers'] as List? ?? const [])) {
        final m = (h as Map).cast<String, dynamic>();
        _headers.add(
          _HeaderRow(
            m['key'] as String? ?? '',
            m['value'] as String? ?? '',
            m['enabled'] as bool? ?? true,
          ),
        );
      }
      _history.addAll((data['history'] as List? ?? const []).cast<String>());
    } catch (_) {}
    if (_headers.isEmpty) _headers.add(_HeaderRow());
  }

  void _save() {
    try {
      _store.parent.createSync(recursive: true);
      _store.writeAsStringSync(
        jsonEncode({
          'url': _url.text.trim(),
          'protocols': _protocols.text.trim(),
          'port': int.tryParse(_port.text.trim()) ?? 8765,
          'autoPing': (_autoPing.parsed ?? 0) / 1000,
          'autoPong': _autoPong,
          'allowBadCertificate': _allowBadCertificate,
          'autoReconnect': _autoReconnect,
          'headers': [
            for (final h in _headers)
              if (h.key.text.trim().isNotEmpty)
                {
                  'key': h.key.text.trim(),
                  'value': h.value.text,
                  'enabled': h.enabled,
                },
          ],
          'history': _history.take(20).toList(),
        }),
      );
    } catch (_) {}
  }

  @override
  void dispose() {
    _userClosed = true;
    _reconnect?.cancel();
    _repeat.cancel();
    _client?.destroy();
    for (final p in _peers.keys) {
      p.destroy();
    }
    _server?.close();
    for (final c in [
      _url,
      _port,
      _protocols,
      _autoPing,
      _payload,
      _pingPayload,
      _interval,
      _times,
      _closeReason,
      _search,
    ]) {
      c.dispose();
    }
    for (final h in _headers) {
      h.dispose();
    }
    super.dispose();
  }

  void _add(_WsLog entry) {
    if (!mounted) return;
    setState(() {
      _log.add(entry);
      if (_log.length > 3000) _log.removeRange(0, _log.length - 3000);
      final size = entry.payload?.length ?? 0;
      if (entry.isData) {
        if (entry.incoming == true) {
          _inCount++;
          _inBytes += size;
        } else {
          _outCount++;
          _outBytes += size;
        }
      }
      if (entry.rttMs != null) {
        _rtts.add(entry.rttMs!);
        if (_rtts.length > 100) _rtts.removeAt(0);
      }
    });
  }

  void _note(String text, [String peer = '']) =>
      _add(_WsLog(incoming: null, kind: -1, note: text, peer: peer));

  List<String> get _protocolList => _protocols.text
      .split(',')
      .map((p) => p.trim())
      .where((p) => p.isNotEmpty)
      .toList();

  Duration? get _pingInterval {
    final ms = _autoPing.parsed;
    return ms == null || ms == 0 ? null : Duration(milliseconds: ms);
  }

  void _attach(WsConnection c, String peer) {
    c.setAutoPing(_pingInterval);
    c.events.listen((e) {
      switch (e) {
        case WsMessageEvent(:final opcode, :final payload, :final incoming):
          _add(
            _WsLog(
              incoming: incoming,
              kind: opcode,
              payload: payload,
              peer: peer,
            ),
          );
        case WsControlEvent(
          :final opcode,
          :final payload,
          :final incoming,
          :final rttMs,
        ):
          _add(
            _WsLog(
              incoming: incoming,
              kind: opcode,
              payload: payload,
              peer: peer,
              rttMs: rttMs,
            ),
          );
        case WsCloseEvent(:final code, :final reason, :final incoming):
          _add(
            _WsLog(
              incoming: incoming,
              kind: WsOpcode.close,
              payload: Uint8List.fromList(utf8.encode(reason)),
              peer: peer,
              closeCode: code,
            ),
          );
        case WsDoneEvent(:final error):
          _onDone(c, peer, error);
      }
    });
  }

  void _onDone(WsConnection c, String peer, String? error) {
    if (!mounted) return;
    if (_server != null) {
      _note(error == null ? '客户端断开' : '客户端断开：$error', peer);
      setState(() {
        _peers.remove(c);
        if (_target == c) _target = null;
      });
      return;
    }
    if (_client != c) return;
    _note(error == null ? '连接已关闭' : '连接断开：$error', peer);
    setState(() {
      _client = null;
      _repeat.cancel();
      if (error != null) _failure = error;
    });
    if (_autoReconnect && !_userClosed && _mode == _WsMode.client) {
      _note('5 秒后自动重连');
      _reconnect?.cancel();
      _reconnect = Timer(const Duration(seconds: 5), () {
        if (mounted &&
            !_open &&
            !_userClosed &&
            _autoReconnect &&
            _mode == _WsMode.client) {
          _start();
        }
      });
    }
  }

  void _cancelReconnect({bool user = true}) {
    _reconnect?.cancel();
    _reconnect = null;
    if (user) _userClosed = true;
  }

  Map<String, String> get _headerMap => {
    for (final h in _headers)
      if (h.enabled && h.key.text.trim().isNotEmpty)
        h.key.text.trim(): h.value.text.trim(),
  };

  Future<void> _start() async {
    if (_autoPing.read(context) == null) return;
    _reconnect?.cancel();
    if (_mode == _WsMode.client) {
      final url = requireInput(context, _url, 'WebSocket 地址');
      if (url == null) return;
      final uri = Uri.tryParse(url);
      if (uri == null || (uri.scheme != 'ws' && uri.scheme != 'wss')) {
        AppToast.show(context, '地址需以 ws:// 或 wss:// 开头');
        return;
      }
      setState(() {
        _busy = true;
        _failure = null;
        _userClosed = false;
        _handshake = null;
      });
      try {
        final (c, handshake) = await WsClient.connect(
          uri,
          headers: _headerMap,
          protocols: _protocolList,
          allowBadCertificate: _allowBadCertificate,
          autoPong: _autoPong,
        );
        if (!mounted) {
          c.destroy();
          return;
        }
        setState(() {
          _client = c;
          _handshake = handshake;
          _history
            ..remove(url)
            ..insert(0, url);
        });
        _note(
          '已连接 ${c.peer}'
          '${handshake.protocol == null ? '' : ' · 子协议 ${handshake.protocol}'}'
          '${handshake.extensions == null ? '' : ' · 扩展 ${handshake.extensions}'}',
        );
        _attach(c, c.peer);
        _save();
      } on WsHandshakeException catch (e) {
        _note(e.message);
        if (mounted) {
          setState(() {
            _failure = e.message;
            _handshake = e.handshake;
          });
        }
      } catch (e) {
        _note('连接失败：${errorText(e)}');
        if (mounted) setState(() => _failure = errorText(e));
      }
      if (mounted) setState(() => _busy = false);
      return;
    }

    final port = int.tryParse(_port.text.trim());
    if (port == null || port <= 0 || port > 65535) {
      AppToast.show(context, '请输入 1-65535 的端口');
      return;
    }
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      final server = await WsServer.bind(port, protocols: _protocolList);
      server.clients.listen((client) {
        final (c, handshake) = client;
        if (!mounted) return c.destroy();
        setState(() => _peers[c] = handshake);
        final ua = handshake.headers['user-agent'];
        _note(
          '客户端接入 ${handshake.request.split('\r\n').first}'
          '${ua == null ? '' : ' · $ua'}',
          c.peer,
        );
        c.autoPong = _autoPong;
        _attach(c, c.peer);
      });
      setState(() => _server = server);
      _note('开始监听 ws://0.0.0.0:${server.port}/（任意路径）');
      _save();
    } catch (e) {
      _note('监听失败：${errorText(e)}');
      if (mounted) setState(() => _failure = errorText(e));
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _stop() async {
    _userClosed = true;
    _reconnect?.cancel();
    _repeat.cancel();
    final client = _client;
    if (client != null) {
      await client.close(_closeCode, _closeReason.text.trim());
    }
    final server = _server;
    if (server != null) {
      for (final p in _peers.keys.toList()) {
        await p.close(1001, '服务端停止');
      }
      await server.close();
      _note('已停止监听');
      if (mounted) {
        setState(() {
          _server = null;
          _peers.clear();
          _target = null;
        });
      }
    }
    if (mounted) setState(() {});
  }

  List<WsConnection> get _targets => _client != null
      ? [_client!]
      : _target != null
      ? [_target!]
      : _peers.keys.toList();

  bool _guardTargets() {
    if (_targets.isNotEmpty) return true;
    AppToast.show(context, _server != null ? '还没有客户端接入' : '尚未连接');
    return false;
  }

  bool _send() {
    if (!_guardTargets()) return false;
    final text = _payload.text;
    try {
      switch (_sendType) {
        case _SendType.text:
          for (final t in _targets) {
            t.sendText(text);
          }
        case _SendType.json:
          final compact = jsonEncode(jsonDecode(text));
          for (final t in _targets) {
            t.sendText(compact);
          }
        case _SendType.hex:
          final bytes = HexBytes.parse(text);
          for (final t in _targets) {
            t.sendBinary(bytes);
          }
      }
      return true;
    } on FormatException catch (e) {
      _repeat.cancel();
      setState(() {});
      AppToast.show(
        context,
        _sendType == _SendType.json ? 'JSON 格式错误：${e.message}' : e.message,
      );
    } catch (e) {
      _note('发送失败：${errorText(e)}');
    }
    return false;
  }

  void _ping() {
    if (!_guardTargets()) return;
    try {
      final body = _pingPayload.text.isEmpty
          ? null
          : utf8.encode(_pingPayload.text);
      for (final t in _targets) {
        t.ping(body);
      }
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
    } catch (e) {
      _note('PING 失败：${errorText(e)}');
    }
  }

  void _pong() {
    if (!_guardTargets()) return;
    try {
      for (final t in _targets) {
        t.pong(utf8.encode(_pingPayload.text));
      }
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
    } catch (e) {
      _note('PONG 失败：${errorText(e)}');
    }
  }

  void _toggleRepeat(bool on) {
    _repeat.cancel();
    if (on) {
      final ms = _interval.read(context);
      if (ms == null) return;
      final times = _times.read(context);
      if (times == null) return;
      _repeat.start(Duration(milliseconds: ms), times, _send, () {
        if (mounted) setState(() {});
      });
    }
    setState(() {});
  }

  void _applyAutoPing() {
    if (_autoPing.read(context) == null) return;
    for (final c in [?_client, ..._peers.keys]) {
      c.setAutoPing(_pingInterval);
    }
    _save();
  }

  void _clear() => setState(() {
    _log.clear();
    _inCount = _outCount = _inBytes = _outBytes = 0;
    _rtts.clear();
  });

  NetStatus get _status {
    if (_busy) {
      return NetStatus.running(_mode == _WsMode.client ? '正在握手' : '正在启动监听');
    }
    if (_client != null) {
      final rtt = _rtts.isEmpty ? '' : ' · RTT ${fmtMs(_rtts.last)}';
      return NetStatus.ok('已连接 ${_client!.peer}$rtt');
    }
    if (_server != null) {
      return _peers.isEmpty
          ? NetStatus.warn('监听中 · 端口 ${_server!.port} · 等待客户端')
          : NetStatus.ok('监听中 · 端口 ${_server!.port} · ${_peers.length} 个客户端');
    }
    if (_reconnect?.isActive ?? false) return const NetStatus.warn('等待自动重连');
    if (_failure != null) return NetStatus.error(_failure!);
    return const NetStatus.idle('未连接');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final avg = _rtts.isEmpty
        ? null
        : _rtts.reduce((a, b) => a + b) / _rtts.length;
    return ProtocolFrame(
      title: 'WebSocket',
      stats: [
        '收 $_inCount · ${_bytes(_inBytes)}',
        '发 $_outCount · ${_bytes(_outBytes)}',
        if (_rtts.isNotEmpty) 'RTT ${fmtMs(_rtts.last)} · 平均 ${fmtMs(avg)}',
        if (_server != null) '客户端 ${_peers.length}',
      ].join('    '),
      status: _status,
      description:
          'WebSocket 客户端与本地服务端：自定义请求头和子协议，查看握手请求与响应头；'
          '手动或定时发送 PING 并测量 PONG 往返，可选自动回应 PONG；支持文本、JSON、二进制（HEX）和指定关闭码。',
      action: _open
          ? NetButton(
              label: _client != null ? '断开' : '停止监听',
              icon: Icons.link_off,
              onPressed: _stop,
            )
          : (_reconnect?.isActive ?? false)
          ? NetButton(
              label: '取消重连',
              icon: Icons.link_off,
              onPressed: () => setState(_cancelReconnect),
            )
          : NetButton(
              label: _mode == _WsMode.client ? '连接' : '开始监听',
              icon: Icons.link,
              busy: _busy,
              onPressed: _busy ? null : _start,
            ),
      controls: [
        NetDropdown<_WsMode>(
          label: '模式',
          value: _mode,
          width: 136,
          items: const {_WsMode.client: '客户端', _WsMode.server: '本地服务端'},
          onChanged: _open || _busy
              ? null
              : (v) => setState(() {
                  _cancelReconnect(user: false);
                  _mode = v;
                }),
        ),
        if (_mode == _WsMode.client)
          NetField(
            controller: _url,
            label: 'ws:// 或 wss:// 地址',
            hint: '示例：wss://echo.example.com/ws',
            width: 340,
            enabled: !_open && !_busy,
            onSubmitted: (_) => _start(),
          )
        else
          NetField(
            controller: _port,
            label: '监听端口',
            width: 100,
            enabled: !_open && !_busy,
          ),
        NetField(
          controller: _protocols,
          label: '子协议（逗号分隔）',
          hint: '示例：mqtt, v2.json',
          width: 170,
          enabled: !_open && !_busy,
        ),
        if (_mode == _WsMode.client && _history.isNotEmpty && !_open)
          PopupMenuButton<String>(
            tooltip: '最近连接',
            icon: const Icon(Icons.history, size: 20),
            itemBuilder: (_) => [
              for (final h in _history) PopupMenuItem(value: h, child: Text(h)),
            ],
            onSelected: (v) => setState(() => _url.text = v),
          ),
      ],
      child: LayoutBuilder(
        builder: (context, bounds) {
          final collapsed = _settingsCollapsed ?? bounds.maxWidth < 680;
          return SingleChildScrollView(
            primary: false,
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: bounds.maxWidth.clamp(
                collapsed ? 370.0 : 620.0,
                double.infinity,
              ),
              child: NetSplit(
                axis: Axis.horizontal,
                initialExtent: 296,
                minFirst: 264,
                minSecond: 340,
                first: _sidePanel(scheme),
                collapsedFirst: collapsed
                    ? ProtocolRail(
                        label: '设置',
                        onExpand: () =>
                            setState(() => _settingsCollapsed = false),
                      )
                    : null,
                second: ProtocolMessages(
                  repeating: _repeat.active,
                  messages: _logPanel(scheme),
                  sender: _sendPanel(scheme),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _sidePanel(ColorScheme scheme) {
    final tabs = [
      if (_mode == _WsMode.client) ...[
        ('请求头', _headersTab(scheme)),
        ('握手', _handshakeTab(scheme)),
      ] else
        ('客户端', _peersTab(scheme)),
      ('选项', _optionsTab(scheme)),
    ];
    return NetPanel(
      padding: 0,
      child: DefaultTabController(
        key: ValueKey(_mode),
        length: tabs.length,
        initialIndex: _settingsTab[_mode] ?? 0,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TabBar(
                    labelPadding: const EdgeInsets.symmetric(horizontal: 2),
                    isScrollable: false,
                    labelStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                    dividerColor: scheme.outline.withValues(alpha: 0.5),
                    tabs: [
                      for (final (label, _) in tabs)
                        Tab(text: label, height: 38),
                    ],
                  ),
                ),
                Builder(
                  builder: (context) => ProtocolCollapseButton('设置', () {
                    _settingsTab[_mode] = DefaultTabController.of(
                      context,
                    ).index;
                    setState(() => _settingsCollapsed = true);
                  }),
                ),
              ],
            ),
            Expanded(
              child: TabBarView(children: [for (final (_, body) in tabs) body]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _headersTab(ColorScheme scheme) => ListView(
    padding: const EdgeInsets.all(10),
    children: [
      Text(
        '握手时附加的请求头，常用于 Authorization、Cookie、Origin。'
        'Upgrade、Sec-WebSocket-Key 等由工具自动生成；填写 Host 或 User-Agent 会覆盖默认值。',
        style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
      ),
      const SizedBox(height: 8),
      for (final h in _headers)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              SizedBox(
                width: 28,
                child: Checkbox(
                  value: h.enabled,
                  visualDensity: VisualDensity.compact,
                  onChanged: _open
                      ? null
                      : (v) {
                          setState(() => h.enabled = v ?? true);
                          _save();
                        },
                ),
              ),
              Expanded(
                flex: 2,
                child: NetField(
                  controller: h.key,
                  label: '名称',
                  hint: 'Authorization',
                  width: null,
                  enabled: !_open,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 3,
                child: NetField(
                  controller: h.value,
                  label: '值',
                  hint: 'Bearer …',
                  width: null,
                  enabled: !_open,
                ),
              ),
              IconButton(
                tooltip: '删除',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 16),
                onPressed: _open
                    ? null
                    : () {
                        setState(() {
                          _headers.remove(h);
                          h.dispose();
                          if (_headers.isEmpty) _headers.add(_HeaderRow());
                        });
                        _save();
                      },
              ),
            ],
          ),
        ),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          TextButton.icon(
            onPressed: _open
                ? null
                : () => setState(() => _headers.add(_HeaderRow())),
            icon: const Icon(Icons.add, size: 16),
            label: const Text('添加请求头'),
          ),
          for (final (k, v) in const [
            ('Authorization', 'Bearer '),
            ('Origin', 'https://'),
            ('Cookie', ''),
          ])
            ActionChip(
              visualDensity: VisualDensity.compact,
              label: Text(k, style: const TextStyle(fontSize: 12)),
              onPressed: _open
                  ? null
                  : () => setState(() {
                      final empty = _headers
                          .where((h) => h.key.text.trim().isEmpty)
                          .firstOrNull;
                      if (empty != null) {
                        empty.key.text = k;
                        empty.value.text = v;
                      } else {
                        _headers.add(_HeaderRow(k, v));
                      }
                    }),
            ),
        ],
      ),
    ],
  );

  Widget _handshakeTab(ColorScheme scheme) {
    final h = _handshake;
    if (h == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            '连接后在这里查看握手请求与服务器响应头',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }
    final ok = h.status == 101;
    final response = [
      'HTTP/1.1 ${h.status} ${h.reason}',
      for (final e in h.headers.entries) '${e.key}: ${e.value}',
    ].join('\n');
    return ListView(
      padding: const EdgeInsets.all(10),
      children: [
        Row(
          children: [
            NetStatusChip(
              ok
                  ? NetStatus.ok('HTTP ${h.status} 协议切换成功')
                  : NetStatus.error('HTTP ${h.status} ${h.reason}'),
              compact: true,
            ),
            const Spacer(),
            IconButton(
              tooltip: '复制请求与响应',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.copy, size: 16),
              onPressed: () =>
                  copyText(context, '${h.request.trim()}\n\n$response'),
            ),
          ],
        ),
        if (ok) ...[
          const SizedBox(height: 6),
          Text(
            '子协议：${h.protocol ?? '（未协商）'}\n扩展：${h.extensions ?? '（无）'}',
            style: const TextStyle(fontSize: 12, height: 1.5),
          ),
        ],
        const SizedBox(height: 10),
        _codeBlock(scheme, '请求', h.request.trim().replaceAll('\r\n', '\n')),
        const SizedBox(height: 10),
        _codeBlock(scheme, '响应', response),
      ],
    );
  }

  Widget _codeBlock(ColorScheme scheme, String title, String text) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        title,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: scheme.primary,
        ),
      ),
      const SizedBox(height: 4),
      Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(6),
        ),
        child: SelectableText(
          text,
          style: const TextStyle(
            fontFamily: 'Menlo',
            fontFamilyFallback: ['Consolas', 'monospace'],
            fontSize: 11.5,
            height: 1.45,
          ),
        ),
      ),
    ],
  );

  Widget _peersTab(ColorScheme scheme) {
    if (_peers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            _server == null ? '开始监听后，其他设备可连接 ws://本机IP:端口/ 任意路径' : '等待客户端接入…',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(8),
      children: [
        ListTile(
          dense: true,
          selected: _target == null,
          leading: const Icon(Icons.groups_outlined, size: 18),
          title: Text('全部客户端（${_peers.length}）'),
          onTap: () => setState(() => _target = null),
        ),
        for (final MapEntry(key: c, value: h) in _peers.entries)
          ListTile(
            dense: true,
            selected: _target == c,
            leading: const Icon(Icons.devices_outlined, size: 18),
            title: Text(c.peer),
            subtitle: Text(
              [
                h.request.split('\r\n').first.split(' ').elementAtOrNull(1),
                h.headers['sec-websocket-protocol'],
                h.headers['user-agent'],
              ].whereType<String>().join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: IconButton(
              tooltip: '断开该客户端',
              icon: const Icon(Icons.link_off, size: 16),
              onPressed: () => c.close(_closeCode, _closeReason.text.trim()),
            ),
            onTap: () => setState(() => _target = c),
          ),
      ],
    );
  }

  Widget _optionsTab(ColorScheme scheme) {
    Widget check(String label, String tip, bool value, ValueChanged<bool> on) =>
        CheckboxListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: value,
          title: Text(label, style: const TextStyle(fontSize: 13)),
          subtitle: Text(tip, style: const TextStyle(fontSize: 11)),
          onChanged: (v) {
            on(v ?? false);
            _save();
          },
        );
    return ListView(
      padding: const EdgeInsets.all(10),
      children: [
        Row(
          children: [
            _autoPing.field(
              enabled: true,
              width: 170,
              onSubmitted: (_) => _applyAutoPing(),
            ),
            const SizedBox(width: 8),
            NetButton(label: '应用', primary: false, onPressed: _applyAutoPing),
          ],
        ),
        const SizedBox(height: 6),
        check('自动回应 PONG', '关闭后可观察服务端的心跳超时行为', _autoPong, (v) {
          setState(() => _autoPong = v);
          for (final c in [?_client, ..._peers.keys]) {
            c.autoPong = v;
          }
        }),
        if (_mode == _WsMode.client) ...[
          check(
            '断线自动重连',
            '异常断开后 5 秒重连，手动断开不重连',
            _autoReconnect,
            (v) => setState(() {
              _autoReconnect = v;
              if (!v) _cancelReconnect(user: false);
            }),
          ),
          check(
            '跳过证书校验',
            '用于 wss 自签证书的设备',
            _allowBadCertificate,
            (v) => setState(() => _allowBadCertificate = v),
          ),
        ],
        const SizedBox(height: 10),
        Text(
          '关闭连接',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: scheme.primary,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            NetDropdown<int>(
              label: '关闭码',
              value: _closeCode,
              width: 170,
              items: {
                for (final c in const [1000, 1001, 1008, 1011, 4000])
                  c: '$c ${c == 4000 ? '自定义' : wsCloseLabel(c)}',
              },
              onChanged: (v) => setState(() => _closeCode = v),
            ),
            NetField(controller: _closeReason, label: '原因（可选）', width: 170),
          ],
        ),
      ],
    );
  }

  List<_WsLog> get _visibleLog {
    final q = _search.text.trim().toLowerCase();
    return [
      for (final e in _log)
        if ((_filter == _LogFilter.all ||
                (_filter == _LogFilter.data && e.isData) ||
                (_filter == _LogFilter.control && !e.isData && e.kind != -1)) &&
            (q.isEmpty ||
                _body(e).toLowerCase().contains(q) ||
                e.peer.contains(q)))
          e,
    ];
  }

  String _body(_WsLog e) {
    if (e.note != null) return e.note!;
    final p = e.payload ?? Uint8List(0);
    if (e.kind == WsOpcode.close) {
      final reason = utf8.decode(p, allowMalformed: true);
      return '${e.closeCode ?? '-'} ${wsCloseLabel(e.closeCode)}'
          '${reason.isEmpty ? '' : ' · $reason'}';
    }
    if (_view == _View.hex ||
        (e.kind == WsOpcode.binary && _view == _View.text)) {
      return p.isEmpty ? '' : HexBytes.format(p);
    }
    final text = utf8.decode(p, allowMalformed: true);
    if (_view == _View.json) {
      try {
        return const JsonEncoder.withIndent('  ').convert(jsonDecode(text));
      } catch (_) {}
    }
    return text;
  }

  Widget _logPanel(ColorScheme scheme) {
    final entries = _visibleLog;
    return NetPanel(
      padding: 0,
      child: ProtocolLogList<_WsLog>(
        entries: entries,
        empty: _log.isEmpty ? '暂无收发记录' : '没有匹配的记录',
        row: (e) => _entry(scheme, e),
        format: (e) {
          final direction = e.kind == -1
              ? '事件'
              : '${e.incoming == true ? "接收" : "发送"} ${WsOpcode.label(e.kind)}';
          return '[${_clock(e.time)}] $direction ${e.peer}\n${_body(e)}';
        },
        toolbar: (selectButton) => Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            primary: false,
            child: Row(
              spacing: 8,
              children: [
                SegmentedButton<_LogFilter>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                  segments: const [
                    ButtonSegment(value: _LogFilter.all, label: Text('全部')),
                    ButtonSegment(value: _LogFilter.data, label: Text('消息')),
                    ButtonSegment(
                      value: _LogFilter.control,
                      label: Text('控制帧'),
                    ),
                  ],
                  selected: {_filter},
                  onSelectionChanged: (v) => setState(() => _filter = v.first),
                ),
                SizedBox(
                  width: 170,
                  height: 34,
                  child: TextField(
                    controller: _search,
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(fontSize: 12),
                    decoration: const InputDecoration(
                      isDense: true,
                      prefixIcon: Icon(Icons.search, size: 16),
                      hintText: '搜索内容',
                      border: OutlineInputBorder(),
                      contentPadding: EdgeInsets.symmetric(vertical: 8),
                    ),
                  ),
                ),
                NetDropdown<_View>(
                  label: '显示',
                  value: _view,
                  width: 100,
                  items: const {
                    _View.text: '文本',
                    _View.json: 'JSON',
                    _View.hex: 'HEX',
                  },
                  onChanged: (v) => setState(() => _view = v),
                ),
                selectButton,
                TextButton.icon(
                  onPressed: _log.isEmpty ? null : _clear,
                  icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                  label: const Text('清除'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _entry(ColorScheme scheme, _WsLog e) {
    final body = _body(e);
    if (e.kind == -1) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Text(
          '${_clock(e.time)}  ${e.peer.isEmpty ? '' : '${e.peer}  '}$body',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            color: NetLog.noteColor(context, body),
          ),
        ),
      );
    }
    final ok = netStateColor(context, NetState.ok);
    final warn = netStateColor(context, NetState.warn);
    final color = switch (e.kind) {
      WsOpcode.ping || WsOpcode.pong => warn,
      WsOpcode.close =>
        e.closeCode == 1000 || e.closeCode == 1001
            ? scheme.onSurfaceVariant
            : scheme.error,
      _ => e.incoming == true ? ok : scheme.primary,
    };
    final incoming = e.incoming == true;
    final size = e.payload?.length ?? 0;
    final card = Container(
      constraints: const BoxConstraints(maxWidth: 640),
      margin: const EdgeInsets.symmetric(vertical: 3),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border(
          left: incoming ? BorderSide(color: color, width: 3) : BorderSide.none,
          right: incoming
              ? BorderSide.none
              : BorderSide(color: color, width: 3),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  WsOpcode.label(e.kind),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: color,
                  ),
                ),
              ),
              Text(
                '${incoming ? '← 收到' : '→ 发出'} · ${_clock(e.time)} · $size B'
                '${e.peer.isEmpty || _server == null ? '' : ' · ${e.peer}'}',
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
              if (e.rttMs != null) ...[
                Text(
                  'RTT ${fmtMs(e.rttMs)}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: ok,
                  ),
                ),
              ],
            ],
          ),
          if (body.isNotEmpty) ...[
            const SizedBox(height: 4),
            SelectableText(
              body.length > 20000 ? '${body.substring(0, 20000)}…' : body,
              style: const TextStyle(
                fontFamily: 'Menlo',
                fontFamilyFallback: ['Consolas', 'monospace'],
                fontSize: 12,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
    return Align(
      alignment: incoming ? Alignment.centerLeft : Alignment.centerRight,
      child: SelectionArea(
        child: GestureDetector(
          onDoubleTap: body.isEmpty ? null : () => copyText(context, body),
          child: card,
        ),
      ),
    );
  }

  Widget _sendPanel(ColorScheme scheme) {
    final target = _server == null
        ? null
        : _target == null
        ? '全部 ${_peers.length} 个客户端'
        : _target!.peer;
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.only(top: 8),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight - 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SegmentedButton<_SendType>(
                    showSelectedIcon: false,
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                    ),
                    segments: const [
                      ButtonSegment(value: _SendType.text, label: Text('文本')),
                      ButtonSegment(value: _SendType.json, label: Text('JSON')),
                      ButtonSegment(
                        value: _SendType.hex,
                        label: Text('二进制 HEX'),
                      ),
                    ],
                    selected: {_sendType},
                    onSelectionChanged: (v) =>
                        setState(() => _sendType = v.first),
                  ),
                  if (_sendType == _SendType.json)
                    IconButton(
                      tooltip: '格式化 JSON',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.data_object, size: 18),
                      onPressed: () {
                        try {
                          _payload.text = const JsonEncoder.withIndent(
                            '  ',
                          ).convert(jsonDecode(_payload.text));
                        } on FormatException catch (e) {
                          AppToast.show(context, 'JSON 格式错误：${e.message}');
                        }
                      },
                    ),
                  _interval.field(enabled: !_repeat.active, width: 145),
                  _times.field(enabled: !_repeat.active, width: 120),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Checkbox(
                        value: _repeat.active,
                        onChanged: _open
                            ? (v) => _toggleRepeat(v ?? false)
                            : null,
                      ),
                      const Text('定时发送', style: TextStyle(fontSize: 13)),
                    ],
                  ),
                  if (target != null)
                    Text(
                      '发送给：$target',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.enter, meta: true):
                      _send,
                  const SingleActivator(
                    LogicalKeyboardKey.enter,
                    control: true,
                  ): _send,
                },
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: NetField(
                        controller: _payload,
                        label: switch (_sendType) {
                          _SendType.text => '消息内容（⌘/Ctrl+Enter 发送）',
                          _SendType.json => 'JSON（发送前压缩为一行）',
                          _SendType.hex => 'HEX，如 01 02 0A FF',
                        },
                        width: null,
                        maxLines: 3,
                      ),
                    ),
                    const SizedBox(width: 10),
                    NetButton(
                      label: '发送',
                      icon: Icons.send,
                      onPressed: _open ? _send : null,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  NetField(
                    controller: _pingPayload,
                    label: 'PING / PONG 载荷',
                    hint: '留空自动编号',
                    width: 200,
                  ),
                  NetButton(
                    label: 'PING',
                    icon: Icons.network_ping,
                    primary: false,
                    onPressed: _open ? _ping : null,
                  ),
                  NetButton(
                    label: 'PONG',
                    icon: Icons.reply,
                    primary: false,
                    onPressed: _open ? _pong : null,
                  ),
                  Text(
                    '控制帧载荷最多 125 字节',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
