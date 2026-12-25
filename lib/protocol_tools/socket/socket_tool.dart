import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';
import '../../shared/hex_bytes.dart';
import '../../ui/app_toast.dart';
import '../protocol_layout.dart';

class _LogEntry {
  _LogEntry(this.direction, this.peer, {this.bytes, this.note})
    : time = DateTime.now();

  final DateTime time;

  /// `→` 发送，`←` 接收，`·` 状态。
  final String direction;
  final String peer;
  final List<int>? bytes;
  final String? note;
}

String _clock(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:'
    '${t.second.toString().padLeft(2, '0')}.${t.millisecond.toString().padLeft(3, '0')}';

String _socketBody(_LogEntry e, bool hex) {
  if (e.bytes == null) return e.note ?? '';
  return hex
      ? HexBytes.format(e.bytes!)
      : utf8.decode(e.bytes!, allowMalformed: true);
}

Widget _socketRow(BuildContext context, _LogEntry e, bool hex) {
  final scheme = Theme.of(context).colorScheme;
  final color = switch (e.direction) {
    '→' => scheme.primary,
    '←' => netStateColor(context, NetState.ok),
    _ => NetLog.noteColor(context, e.note ?? ''),
  };
  final body = _socketBody(e, hex);
  return SelectionArea(
    child: InkWell(
      onTap: () => copyText(context, body),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text:
                    '${_clock(e.time)} ${e.direction} ${e.peer}'
                    '${e.bytes == null ? '' : ' (${e.bytes!.length}B)'}  ',
                style: TextStyle(color: color, fontWeight: FontWeight.w600),
              ),
              TextSpan(
                text: body,
                style: e.note == null
                    ? null
                    : TextStyle(color: color, fontWeight: FontWeight.w500),
              ),
            ],
          ),
          style: const TextStyle(
            fontFamily: 'Menlo',
            fontFamilyFallback: ['Consolas', 'monospace'],
            fontSize: 12,
            height: 1.4,
          ),
        ),
      ),
    ),
  );
}

enum _SocketMode { tcpClient, tcpServer, udp }

class SocketTool extends StatefulWidget {
  const SocketTool({super.key});

  @override
  State<SocketTool> createState() => _SocketToolState();
}

class _SocketToolState extends State<SocketTool> {
  final _host = TextEditingController();
  final _port = TextEditingController(text: '8080');
  final _localPort = TextEditingController(text: '9000');
  final _payload = TextEditingController(text: 'hello');
  final _interval = NetNumber.time('发送间隔', '1', min: 10, max: 3600000);
  _SocketMode _mode = _SocketMode.tcpClient;
  bool _sendHex = false;
  bool _showHex = false;
  String _ending = '';
  bool _busy = false;
  bool _open = false;
  int _tx = 0;
  int _rx = 0;
  String? _failure;
  final _log = <_LogEntry>[];

  Socket? _client;
  ServerSocket? _server;
  final _peers = <Socket>[];
  Socket? _targetPeer;
  RawDatagramSocket? _udp;
  final _repeat = TimedSend();
  final _times = NetNumber('定时次数', '0', 1, 10000, const [
    '1',
    '3',
    '5',
    '10',
    '30',
    '100',
  ], zeroLabel: '持续');

  @override
  void dispose() {
    _release();
    _times.dispose();
    for (final c in [_host, _port, _localPort, _payload, _interval]) {
      c.dispose();
    }
    super.dispose();
  }

  void _add(_LogEntry entry) {
    if (!mounted) return;
    setState(() {
      _log.add(entry);
      if (_log.length > 2000) _log.removeRange(0, _log.length - 2000);
      if (entry.bytes != null) {
        entry.direction == '→'
            ? _tx += entry.bytes!.length
            : _rx += entry.bytes!.length;
      }
    });
  }

  void _note(String text, [String peer = '']) =>
      _add(_LogEntry('·', peer, note: text));

  String _name(Socket s) {
    try {
      return '${s.remoteAddress.address}:${s.remotePort}';
    } catch (_) {
      return '已断开';
    }
  }

  Future<void> _start() async {
    if (_busy || _open) return;
    if (_mode == _SocketMode.tcpClient &&
        requireInput(context, _host, '主机') == null) {
      return;
    }
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      switch (_mode) {
        case _SocketMode.tcpClient:
          final socket = await Socket.connect(
            _host.text.trim(),
            int.parse(_port.text.trim()),
            timeout: const Duration(seconds: 8),
          );
          if (!mounted) {
            socket.destroy();
            return;
          }
          _client = socket;
          final name = _name(socket);
          _note('已连接', name);
          socket.listen(
            (data) => _add(_LogEntry('←', name, bytes: data)),
            onError: (Object e) => _note('连接出错：$e', name),
            onDone: () {
              _note('对方关闭了连接', name);
              if (mounted && _client == socket) _close(silent: true);
            },
          );
        case _SocketMode.tcpServer:
          final server = await ServerSocket.bind(
            InternetAddress.anyIPv4,
            int.parse(_localPort.text.trim()),
          );
          if (!mounted) {
            await server.close();
            return;
          }
          _server = server;
          _note('开始监听 0.0.0.0:${server.port}');
          server.listen((socket) {
            if (!mounted || _server != server) {
              socket.destroy();
              return;
            }
            final name = _name(socket);
            setState(() => _peers.add(socket));
            _note('客户端接入', name);
            socket.listen(
              (data) => _add(_LogEntry('←', name, bytes: data)),
              onError: (Object e) => _note('连接出错：$e', name),
              onDone: () {
                _note('客户端断开', name);
                if (!mounted) return;
                setState(() {
                  _peers.remove(socket);
                  if (_targetPeer == socket) _targetPeer = null;
                });
              },
            );
          });
        case _SocketMode.udp:
          final local = int.tryParse(_localPort.text.trim()) ?? 0;
          final udp = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4,
            local,
          );
          if (!mounted) {
            udp.close();
            return;
          }
          udp.broadcastEnabled = true;
          _udp = udp;
          _note('UDP 已绑定 0.0.0.0:${udp.port}');
          udp.listen((event) {
            if (event != RawSocketEvent.read) return;
            final datagram = udp.receive();
            if (datagram == null) return;
            _add(
              _LogEntry(
                '←',
                '${datagram.address.address}:${datagram.port}',
                bytes: datagram.data,
              ),
            );
          });
      }
      setState(() => _open = true);
    } catch (e) {
      _note('启动失败：${errorText(e)}');
      if (mounted) setState(() => _failure = errorText(e));
    }
    if (mounted) setState(() => _busy = false);
  }

  void _close({bool silent = false}) {
    _release();
    if (!silent) _note('已关闭');
    if (mounted) setState(() => _open = false);
  }

  void _release() {
    _repeat.cancel();
    _client?.destroy();
    _client = null;
    for (final peer in _peers) {
      peer.destroy();
    }
    _peers.clear();
    _targetPeer = null;
    _server?.close();
    _server = null;
    _udp?.close();
    _udp = null;
  }

  List<int>? _encode() {
    try {
      final body = _sendHex
          ? HexBytes.parse(_payload.text)
          : utf8.encode(_payload.text);
      return [...body, ...utf8.encode(_ending)];
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return null;
    }
  }

  Future<bool> _send() async {
    final bytes = _encode();
    if (bytes == null) return false;
    try {
      switch (_mode) {
        case _SocketMode.tcpClient:
          final client = _client;
          if (client == null) return false;
          client.add(bytes);
          _add(_LogEntry('→', _name(client), bytes: bytes));
        case _SocketMode.tcpServer:
          final targets = _targetPeer == null
              ? List.of(_peers)
              : [_targetPeer!];
          if (targets.isEmpty) {
            AppToast.show(context, '还没有客户端接入');
            return false;
          }
          for (final peer in targets) {
            peer.add(bytes);
          }
          _add(
            _LogEntry(
              '→',
              _targetPeer == null
                  ? '全部 ${targets.length} 个客户端'
                  : _name(_targetPeer!),
              bytes: bytes,
            ),
          );
        case _SocketMode.udp:
          final udp = _udp;
          if (udp == null) return false;
          final host = requireInput(context, _host, '目标主机');
          if (host == null) return false;
          final address =
              InternetAddress.tryParse(host) ??
              (await InternetAddress.lookup(host)).first;
          if (!mounted || _udp != udp) return false;
          final port = int.parse(_port.text.trim());
          udp.send(bytes, address, port);
          _add(_LogEntry('→', '${address.address}:$port', bytes: bytes));
      }
      return true;
    } catch (e) {
      _note('发送失败：${errorText(e)}');
      return false;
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

  NetStatus get _status {
    if (_busy) return const NetStatus.running('正在建立连接');
    if (_failure != null) return NetStatus.error('启动失败：$_failure');
    if (!_open) return const NetStatus.idle('未连接');
    final repeat = !_repeat.active ? '' : ' · 定时发送中';
    return switch (_mode) {
      _SocketMode.tcpClient => NetStatus.ok(
        '已连接 ${_client == null ? '' : _name(_client!)}$repeat',
      ),
      _SocketMode.tcpServer =>
        _peers.isEmpty
            ? NetStatus.warn('监听中 · 端口 ${_server?.port ?? '-'} · 等待客户端接入')
            : NetStatus.ok(
                '监听中 · 端口 ${_server?.port ?? '-'} · ${_peers.length} 个客户端$repeat',
              ),
      _SocketMode.udp => NetStatus.ok('UDP 已绑定端口 ${_udp?.port ?? '-'}$repeat'),
    };
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final needsRemote =
        _mode == _SocketMode.tcpClient || _mode == _SocketMode.udp;
    final needsLocal =
        _mode == _SocketMode.tcpServer || _mode == _SocketMode.udp;
    return ProtocolFrame(
      title: 'TCP/UDP',
      stats: '发送 $_tx B · 接收 $_rx B',
      status: _status,
      description:
          'TCP 客户端 / 服务端与 UDP 收发调试，支持文本与 HEX、行尾和定时发送。'
          'UDP 模式已开启广播，可向 x.x.x.255 发送。作为服务端监听时，Windows 首次可能弹出防火墙提示。',
      action: _open
          ? NetButton(label: '关闭', icon: Icons.link_off, onPressed: _close)
          : NetButton(
              label: _mode == _SocketMode.tcpServer
                  ? '开始监听'
                  : _mode == _SocketMode.udp
                  ? '绑定'
                  : '连接',
              icon: Icons.link,
              busy: _busy,
              onPressed: _busy ? null : _start,
            ),
      controls: [
        NetDropdown<_SocketMode>(
          label: '模式',
          value: _mode,
          width: 140,
          items: const {
            _SocketMode.tcpClient: 'TCP 客户端',
            _SocketMode.tcpServer: 'TCP 服务端',
            _SocketMode.udp: 'UDP',
          },
          onChanged: _open || _busy ? null : (v) => setState(() => _mode = v),
        ),
        if (needsRemote) ...[
          NetField(
            controller: _host,
            label: _mode == _SocketMode.udp ? '目标主机' : '主机',
            hint: '示例：192.168.1.10',
            width: 180,
            enabled: !_busy && (!_open || _mode == _SocketMode.udp),
          ),
          NetField(
            controller: _port,
            label: _mode == _SocketMode.udp ? '目标端口' : '端口',
            width: 90,
            enabled: !_busy && (!_open || _mode == _SocketMode.udp),
          ),
        ],
        if (needsLocal)
          NetField(
            controller: _localPort,
            label: _mode == _SocketMode.udp ? '本地端口（0 随机）' : '监听端口',
            width: 140,
            enabled: !_busy && !_open,
          ),
      ],
      child: ProtocolMessages(
        repeating: _repeat.active,
        sender: _sendArea(),
        messages: NetPanel(
          padding: 0,
          child: ProtocolLogList<_LogEntry>(
            entries: _log,
            row: (e) => _socketRow(context, e, _showHex),
            format: (e) =>
                '[${_clock(e.time)}] ${e.direction} ${e.peer}\n${_socketBody(e, _showHex)}',
            toolbar: (selectButton) => Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '显示',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 8),
                SegmentedButton<bool>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                  segments: const [
                    ButtonSegment(value: false, label: Text('文本')),
                    ButtonSegment(value: true, label: Text('HEX')),
                  ],
                  selected: {_showHex},
                  onSelectionChanged: (v) => setState(() => _showHex = v.first),
                ),
                const SizedBox(width: 12),
                selectButton,
                TextButton.icon(
                  onPressed: _log.isEmpty && _tx == 0 && _rx == 0
                      ? null
                      : () => setState(() {
                          _log.clear();
                          _tx = 0;
                          _rx = 0;
                        }),
                  icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                  label: const Text('清除记录'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sendArea() => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: constraints.maxHeight),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SegmentedButton<bool>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                  segments: const [
                    ButtonSegment(value: false, label: Text('文本')),
                    ButtonSegment(value: true, label: Text('HEX')),
                  ],
                  selected: {_sendHex},
                  onSelectionChanged: (v) => setState(() => _sendHex = v.first),
                ),
                NetDropdown<String>(
                  label: '行尾',
                  value: _ending,
                  width: 100,
                  items: const {
                    '': '无',
                    '\n': 'LF',
                    '\r\n': 'CRLF',
                    '\r': 'CR',
                  },
                  onChanged: (v) => setState(() => _ending = v),
                ),
                if (_mode == _SocketMode.tcpServer)
                  NetDropdown<Socket?>(
                    key: ValueKey(_peers.length),
                    label: '发送给',
                    value: _targetPeer,
                    width: 200,
                    items: {null: '全部客户端', for (final p in _peers) p: _name(p)},
                    onChanged: (v) => setState(() => _targetPeer = v),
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
              ],
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: NetField(
                    controller: _payload,
                    label: _sendHex ? '发送内容（HEX，如 01 03 00 00）' : '发送内容',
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
          ],
        ),
      ),
    ),
  );
}
