import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../ui/app_toast.dart';
import 'net_parsers.dart';
import 'net_probes.dart';
import 'net_system.dart';
import 'diagnostic_report.dart';
import 'net_ui.dart';
import 'probe_attempt.dart';
import 'probe_log.dart';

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

/// 收发日志列表，供 Socket 与 MQTT 共用。
class _LogView extends StatelessWidget {
  const _LogView({required this.entries, required this.hex});

  final List<_LogEntry> entries;
  final bool hex;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return NetPanel(
      padding: 0,
      child: entries.isEmpty
          ? Center(
              child: Text(
                '暂无收发记录',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            )
          : ListView.builder(
              reverse: true,
              padding: const EdgeInsets.all(8),
              itemCount: entries.length,
              itemBuilder: (context, index) {
                final e = entries[entries.length - 1 - index];
                final color = switch (e.direction) {
                  '→' => scheme.primary,
                  '←' => netStateColor(context, NetState.ok),
                  _ => NetLog.noteColor(context, e.note ?? ''),
                };
                final body = e.bytes == null
                    ? e.note ?? ''
                    : hex
                    ? NetParsers.hex(e.bytes!)
                    : utf8.decode(e.bytes!, allowMalformed: true);
                return InkWell(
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
                            style: TextStyle(
                              color: color,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          TextSpan(
                            text: body,
                            style: e.note == null
                                ? null
                                : TextStyle(
                                    color: color,
                                    fontWeight: FontWeight.w500,
                                  ),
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
                );
              },
            ),
    );
  }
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
          ? NetParsers.hexBytes(_payload.text)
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
    return NetToolFrame(
      title: 'TCP / UDP 调试',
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
        Text(
          '发送 $_tx B · 接收 $_rx B',
          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '显示',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(width: 8),
              SegmentedButton<bool>(
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                segments: const [
                  ButtonSegment(value: false, label: Text('文本')),
                  ButtonSegment(value: true, label: Text('HEX')),
                ],
                selected: {_showHex},
                onSelectionChanged: (v) => setState(() => _showHex = v.first),
              ),
              const Spacer(),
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
          const SizedBox(height: 8),
          Expanded(
            child: NetSplit(
              initial: 0.68,
              minFirst: 100,
              minSecond: 120,
              first: _LogView(entries: _log, hex: _showHex),
              second: _sendArea(),
            ),
          ),
        ],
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

class SpeedTool extends StatefulWidget {
  const SpeedTool({super.key});

  @override
  State<SpeedTool> createState() => _SpeedToolState();
}

class _SpeedToolState extends State<SpeedTool> {
  final _download = TextEditingController();
  final _samples = NetNumber('延迟次数', '5', 1, 20, const [
    '1',
    '3',
    '5',
    '10',
    '20',
  ]);
  final _downloadMB = NetNumber('下载上限 MB', '50', 1, 100, const [
    '1',
    '5',
    '10',
    '20',
    '50',
    '100',
  ]);
  final _uploadMB = NetNumber('上传 MB', '20', 1, 50, const [
    '1',
    '5',
    '10',
    '20',
    '50',
  ]);
  final _duration = NetNumber.time(
    '下载时长',
    '12',
    min: 250,
    max: 120000,
    presets: const ['0.5', '1', '3', '5', '12', '20', '30', '60'],
  );
  final _iperfSeconds = NetNumber('单向时长（整秒）', '8', 1, 120, const [
    '3',
    '5',
    '8',
    '10',
    '30',
    '60',
  ]);
  ProbeAttempt? _attempt;
  NetProcesses? _iperfCommands;
  void _stopSpeed() {
    _cancel = true;
    _attempt?.cancel();
    _iperfCommands?.stop();
  }

  final _upload = TextEditingController();
  final _iperfHost = TextEditingController();
  final _down = <Offset>[];
  final _up = <Offset>[];
  double? _latency;
  double? _downMbps;
  double? _upMbps;
  String _phase = '';
  String? _error;
  bool _busy = false;
  bool _cancel = false;
  String? _iperf;
  String _iperfOutput = '';
  final _latencyLog = ProbeLog(const [
    ('序号', 72),
    ('状态', 102),
    ('开始时间', 180),
    ('方法', 92),
    ('往返耗时', 112),
    ('地址', 400),
  ]);
  String _testSetup = '';
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    NetSystem.which('iperf3').then((path) {
      if (mounted) setState(() => _iperf = path);
    });
  }

  @override
  void dispose() {
    _stopSpeed();
    _samples.dispose();
    _downloadMB.dispose();
    _uploadMB.dispose();
    _duration.dispose();
    _iperfSeconds.dispose();
    _download.dispose();
    _upload.dispose();
    _iperfHost.dispose();
    super.dispose();
  }

  Uri _endpoint(TextEditingController c, String fallback) {
    final text = c.text.trim();
    return Uri.parse(text.isEmpty ? fallback : text);
  }

  Future<void> _run() async {
    final samples = _samples.read(context);
    if (samples == null) return;
    final downMB = _downloadMB.read(context);
    if (downMB == null) return;
    final upMB = _uploadMB.read(context);
    if (upMB == null) return;
    final limitMs = _duration.read(context);
    if (limitMs == null) return;
    final limit = Duration(milliseconds: limitMs);
    setState(() {
      _busy = true;
      _cancel = false;
      _resetResults();
      _phase = '测量延迟';
    });
    try {
      final downUri = _download.text.trim().isEmpty
          ? Uri.parse(
              SpeedTest.defaultDownload,
            ).replace(queryParameters: {'bytes': '${downMB * 1000000}'})
          : Uri.parse(_download.text.trim());
      _testSetup =
          '开始时间 ${probeStamp(DateTime.now())} · 延迟 $samples 次\n下载 $downUri · 上限 $downMB MB · $limitMs ms\n上传 ${_upload.text.trim().isEmpty ? SpeedTest.defaultUpload : _upload.text.trim()} · $upMB MB';
      final latencyRun = _attempt = ProbeAttempt();
      final latency = await latencyRun.run(
        const Duration(seconds: 60),
        () => SpeedTest.latency(
          downUri,
          samples: samples,
          attempt: latencyRun,
          onSample: (i, time, method, uri, code, ms) {
            if (!mounted || !latencyRun.active) return;
            final result = 'HTTP $code';
            setState(
              () => _latencyLog.prepend([
                ProbeRow(NetLog.http(result) ?? NetState.idle, [
                  '#$i',
                  result,
                  probeStamp(time),
                  method,
                  logMs(ms),
                  uri.toString(),
                ]),
              ]),
            );
          },
        ),
      );
      if (!mounted || _cancel) return _finish();
      setState(() {
        _latency = latency;
        _phase = '下载测试';
      });
      final downRun = _attempt = ProbeAttempt();
      final down = await downRun.run(
        limit + const Duration(seconds: 8),
        () => SpeedTest.download(
          downUri,
          limit: limit,
          maxBytes: downMB * 1000000,
          attempt: downRun,
          cancelled: () => _cancel || !mounted,
          onSample: (s) {
            if (mounted && downRun.active) {
              setState(() => _down.add(Offset(s.seconds, s.mbps)));
            }
          },
        ),
      );
      if (!mounted || _cancel) return _finish();
      setState(() {
        _downMbps = down;
        _phase = '上传测试';
      });
      final upRun = _attempt = ProbeAttempt();
      final up = await upRun.run(
        const Duration(minutes: 2),
        () => SpeedTest.upload(
          _endpoint(_upload, SpeedTest.defaultUpload),
          totalBytes: upMB * 1000000,
          attempt: upRun,
          cancelled: () => _cancel || !mounted,
          onSample: (s) {
            if (mounted && upRun.active) {
              setState(() => _up.add(Offset(s.seconds, s.mbps)));
            }
          },
        ),
      );
      if (mounted) setState(() => _upMbps = up);
    } catch (e) {
      if (mounted && !_cancel) setState(() => _error = errorText(e));
    }
    _finish();
  }

  void _finish() {
    if (mounted) {
      setState(() {
        _busy = false;
        if (_cancel && _phase.isNotEmpty) {
          _cancelled = true;
          _iperfOutput = '';
        }
        _phase = '';
        _iperfCommands = null;
        _attempt = null;
      });
      ReportScope.read(context)?.record(
        '网速测试',
        [
          _status.text,
          _testSetup,
          if (_latency != null) '延迟中位数 ${fmtMs(_latency)}',
          if (_latencyLog.rows.isNotEmpty) _latencyLog.tsv(),
          for (final series in {'下载': _down, '上传': _up}.entries)
            if (series.value.isNotEmpty) ...[
              '${series.key}采样 · 已用秒数 / Mbps',
              for (final point in series.value)
                '${point.dx.toStringAsFixed(3)}\t${point.dy.toStringAsFixed(3)}',
            ],
          if (_iperfOutput.isNotEmpty) _iperfOutput,
        ].join('\n'),
      );
    }
  }

  void _clear() => setState(_resetResults);
  void _resetResults() {
    _latencyLog.rows.clear();
    _testSetup = '';
    _down.clear();
    _up.clear();
    _latency = _downMbps = _upMbps = null;
    _error = null;
    _cancelled = false;
    _iperfOutput = '';
  }

  NetStatus get _status {
    if (_busy) {
      return NetStatus.running(
        _phase.isEmpty ? 'iperf3 测试中' : '$_phase${_cancel ? ' · 正在停止' : ''}',
      );
    }
    if (_error != null) return NetStatus.error('测试失败：$_error');
    if (_cancelled) return const NetStatus.warn('已手动停止，结果不完整');
    if (_downMbps != null || _upMbps != null) {
      return NetStatus.ok('完成 · 下载 ${_mbps(_downMbps)} · 上传 ${_mbps(_upMbps)}');
    }
    if (_iperfOutput.isNotEmpty) return const NetStatus.ok('iperf3 测试完成');
    return const NetStatus.idle('未开始');
  }

  Future<void> _runIperf() async {
    final host = requireInput(context, _iperfHost, 'iperf3 服务器');
    if (_iperf == null || host == null) return;
    final seconds = _iperfSeconds.read(context);
    if (seconds == null) return;
    setState(() {
      _busy = true;
      _resetResults();
      _cancel = false;
      _testSetup =
          '开始时间 ${probeStamp(DateTime.now())} · iperf3 $host · $seconds 秒';
      _phase = 'iperf3 测试中';
      _iperfCommands = NetProcesses();
      _iperfOutput = '正在测试上传（本机 → 服务器）…';
    });
    String summary(String label, ProcessResult r) {
      try {
        final data = jsonDecode(r.stdout as String) as Map;
        if (data['error'] != null) {
          _error = data['error'].toString();
          return '$label：$_error';
        }
        final end = data['end'] as Map;
        final sent = end['sum_sent'] as Map;
        final received = end['sum_received'] as Map;
        return '$label：发送 ${(sent['bits_per_second'] / 1e6).toStringAsFixed(1)} Mbps，'
            '接收 ${(received['bits_per_second'] / 1e6).toStringAsFixed(1)} Mbps，'
            '重传 ${sent['retransmits'] ?? '-'}';
      } catch (_) {
        _error = 'iperf3 未返回有效结果';
        return '$label：解析失败\n${r.stdout}\n${r.stderr}';
      }
    }

    try {
      final up = await NetSystem.run(
        _iperf!,
        ['-c', host, '-t', '$seconds', '-J'],
        timeout: Duration(seconds: seconds + 22),
        processes: _iperfCommands,
      );
      if (!mounted || _cancel) return _finish();
      setState(() => _iperfOutput = '${summary('上传', up)}\n正在测试下载（服务器 → 本机）…');
      final down = await NetSystem.run(
        _iperf!,
        ['-c', host, '-t', '$seconds', '-R', '-J'],
        timeout: Duration(seconds: seconds + 22),
        processes: _iperfCommands,
      );
      if (!mounted || _cancel) return _finish();
      setState(
        () => _iperfOutput = '${summary('上传', up)}\n${summary('下载', down)}',
      );
    } catch (e) {
      if (mounted && !_cancel) {
        setState(() => _error = 'iperf3 运行失败：${errorText(e)}');
      }
    }
    _finish();
  }

  String _mbps(double? v) => v == null ? '—' : '${v.toStringAsFixed(1)} Mbps';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    const downColor = Color(0xFF22A06B);
    return NetToolFrame(
      title: '网速测试',
      status: _status,
      description:
          '通过 HTTP 下载与上传测量带宽（默认 Cloudflare，下载与上传按 MB 计，1 MB = 100 万字节，自定义地址需支持 HEAD 测延迟），结果受测速服务器位置影响。'
          '测局域网内两台设备之间的带宽时，建议在对端运行 iperf3 -s 后使用下方的 iperf3 测试。',
      controls: [
        NetField(
          controller: _download,
          label: '下载地址',
          hint: '留空使用 Cloudflare 测速',
          width: 340,
          enabled: !_busy,
        ),
        NetField(
          controller: _upload,
          label: '上传地址',
          hint: '留空使用 Cloudflare 测速',
          width: 260,
          enabled: !_busy,
        ),
        _samples.field(enabled: !_busy),
        _downloadMB.field(enabled: !_busy, width: 148),
        _uploadMB.field(enabled: !_busy),
        _duration.field(enabled: !_busy, width: 142),
        _busy
            ? NetButton(
                label: '停止',
                icon: Icons.stop,
                onPressed: _phase.isEmpty || _cancel
                    ? null
                    : () => setState(_stopSpeed),
              )
            : NetButton(label: '开始测速', icon: Icons.speed, onPressed: _run),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed:
              _busy ||
                  (_down.isEmpty &&
                      _up.isEmpty &&
                      _latency == null &&
                      _error == null &&
                      _iperfOutput.isEmpty)
              ? null
              : _clear,
        ),
      ],
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (_error != null) NetBanner('测试失败：$_error'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              NetStat('HTTP 延迟', fmtMs(_latency)),
              NetStat('下载', _mbps(_downMbps), color: downColor),
              NetStat('上传', _mbps(_upMbps), color: scheme.primary),
            ],
          ),
          const SizedBox(height: 12),
          NetPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '实时吞吐（Mbps）· 绿色下载 / 主题色上传',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                ThroughputChart(
                  series: {downColor: _down, scheme.primary: _up},
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                _iperf == null
                    ? 'iperf3：未在 PATH 中找到（可用 brew install iperf3 安装）'
                    : 'iperf3：$_iperf',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              NetField(
                controller: _iperfHost,
                label: 'iperf3 服务器',
                hint: '示例：192.168.1.10',
                width: 180,
                enabled: _iperf != null && !_busy,
              ),
              _iperfSeconds.field(
                enabled: _iperf != null && !_busy,
                width: 165,
              ),
              NetButton(
                label: 'iperf3 测试',
                icon: Icons.compare_arrows,
                primary: false,
                onPressed: _iperf == null || _busy ? null : _runIperf,
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_latencyLog.rows.isNotEmpty)
            SizedBox(
              height: 220,
              child: ProbeLogTable(_latencyLog, title: 'HTTP 延迟采样'),
            ),
          if (_iperfOutput.isNotEmpty)
            SizedBox(
              height: 180,
              child: NetTextBlock(
                _iperfOutput,
                lineState: NetLog.line,
                onClear: _busy ? null : () => setState(() => _iperfOutput = ''),
              ),
            ),
        ],
      ),
    );
  }
}
