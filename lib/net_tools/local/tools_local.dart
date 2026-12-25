import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/app_support_paths.dart';
import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../shared/lan_address.dart';
import '../../ui/app_toast.dart';
import '../core/net_parsers.dart';
import '../core/net_probes.dart';
import '../core/net_system.dart';
import 'lan_devices.dart';

class LocalInfoTool extends StatefulWidget {
  const LocalInfoTool({super.key});

  @override
  State<LocalInfoTool> createState() => _LocalInfoToolState();
}

class _LocalInfoToolState extends State<LocalInfoTool> {
  final _snapshots = <Observation>[];
  List<NetworkInterface> _interfaces = const [];
  String? _gateway;
  List<String> _dns = const [];
  String? _publicIp;
  final _publicTimeout = NetNumber.time(
    '公网 IP 超时',
    '6',
    timeoutKey: 'publicIp',
  );
  String _wifi = '';
  bool _loading = false;
  bool _publicBusy = false;
  bool _wifiBusy = false;
  String? _error;
  final _commands = NetProcesses();

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _commands.stop();
    _publicTimeout.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait([
        NetworkInterface.list(includeLinkLocal: true),
        NetSystem.defaultGateway(processes: _commands),
        NetSystem.dnsServers(processes: _commands),
      ]);
      if (!mounted) return;
      setState(() {
        _interfaces = results[0] as List<NetworkInterface>;
        _gateway = results[1] as String?;
        _dns = results[2] as List<String>;
      });
    } catch (e) {
      if (mounted) setState(() => _error = errorText(e));
    }
    if (!mounted) return;
    setState(() => _loading = false);
    _snapshots.add(
      Observation(
        DateTime.now(),
        '本机',
        _error ?? '已读取',
        failed: _error != null,
        facts: {
          if (_error == null) ...{
            '默认网关': _gateway ?? '未获取',
            'DNS': _dns.join(', '),
            '网卡': ([
              for (final c in _interfaces)
                '${c.name} · ${(c.addresses.map((a) => a.address).toList()..sort()).join(", ")}',
            ]..sort()).join('\n'),
          },
        },
      ),
    );
    if (_snapshots.length > 200) _snapshots.removeAt(0);
    ReportScope.read(context)?.record(
      '本机网络',
      _error ??
          [
            '默认网关  ${_gateway ?? "未获取"} · DNS  ${_dns.join(", ")}',
            for (final card in _interfaces)
              '${card.name}  ${card.addresses.map((a) => a.address).join(", ")}',
          ].join('\n'),
      observations: () => [_snapshots.last],
    );
  }

  Future<void> _lookupPublic() async {
    final ms = _publicTimeout.read(context);
    if (ms == null) return;
    setState(() => _publicBusy = true);
    String text;
    try {
      final result = await PublicIp.lookup(timeout: Duration(milliseconds: ms));
      text = '${result.ip}（来源 ${result.source}）';
    } catch (e) {
      text = '获取失败：${errorText(e)}';
    }
    if (mounted) {
      setState(() {
        _publicBusy = false;
        _publicIp = text;
      });
      ReportScope.read(context)?.record('公网 IP', '$text\n每个服务超时 $ms ms');
    }
  }

  Future<void> _loadWifi() async {
    setState(() => _wifiBusy = true);
    final text = await NetSystem.wifiDetails();
    if (mounted) {
      setState(() {
        _wifiBusy = false;
        _wifi = text.isEmpty ? '未读取到 Wi-Fi 信息（可能未连接无线网络）' : text;
      });
      ReportScope.read(context)?.record('Wi-Fi 信息', _wifi);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final rows = <List<String>>[];
    for (final iface in _interfaces) {
      if (iface.name.startsWith('lo') ||
          iface.name.toLowerCase().contains('loopback')) {
        continue;
      }
      for (final address in iface.addresses) {
        if (address.isLoopback) continue;
        final lan = LanAddress(address.address, iface.name);
        rows.add([
          iface.name,
          address.type == InternetAddressType.IPv6 ? 'IPv6' : 'IPv4',
          address.address,
          [
            if (address.isLinkLocal) '链路本地',
            if (address.type == InternetAddressType.IPv4 && lan.isPrivate)
              '局域网',
            if (lan.isVirtual) '虚拟 / VPN',
          ].join(' · '),
        ]);
      }
    }
    final summary = [
      '默认网关：${_gateway ?? '未知'}',
      'DNS 服务器：${_dns.isEmpty ? '未知' : _dns.join('，')}',
      '公网 IP：${_publicIp ?? '点击「查询公网 IP」获取'}',
      '主机名：${Platform.localHostname}',
    ].join('\n');
    final table = NetTable(
      columns: const ['网卡', '类型', '地址', '说明'],
      flex: const [2, 1, 5, 3],
      rows: rows,
    );
    return NetToolFrame(
      title: '本机网络',
      minBodyHeight: 265,
      description:
          '查看网卡地址、默认网关、DNS 服务器和公网出口 IP。查询公网 IP 会访问外部服务，最多依次尝试 3 个服务，每个服务单独计时。',
      status: _error != null
          ? NetStatus.error('读取失败：$_error')
          : _loading
          ? const NetStatus.running('正在读取网卡信息')
          : _publicBusy || _wifiBusy
          ? NetStatus.running(_publicBusy ? '正在查询公网 IP' : '正在读取 Wi-Fi')
          : _gateway == null
          ? NetStatus.warn('${rows.length} 个地址 · 未找到默认网关')
          : NetStatus.ok('${rows.length} 个地址 · 网关 $_gateway'),
      controls: [
        NetButton(
          label: '刷新',
          icon: Icons.refresh,
          busy: _loading,
          onPressed: _loading ? null : _refresh,
        ),
        if (_snapshots.isNotEmpty) AnalysisButton(() => _snapshots),
        _publicTimeout.field(enabled: !_publicBusy, width: 168),
        NetButton(
          label: '查询公网 IP',
          icon: Icons.public,
          primary: false,
          busy: _publicBusy,
          onPressed: _publicBusy ? null : _lookupPublic,
        ),
        NetButton(
          label: '读取 Wi-Fi 信息',
          icon: Icons.wifi,
          primary: false,
          busy: _wifiBusy,
          onPressed: _wifiBusy ? null : _loadWifi,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NetPanel(
            child: SelectableText(
              summary,
              style: const TextStyle(fontSize: 13, height: 1.6),
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: _wifi.isEmpty
                ? table
                : NetSplit(
                    initial: 0.55,
                    first: table,
                    second: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SelectionArea(
                          child: Text(
                            'Wi-Fi（系统原始输出，macOS 未授予定位权限时 SSID 可能被隐藏）',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Expanded(
                          child: NetTextBlock(
                            _wifi,
                            onClear: () => setState(() => _wifi = ''),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _ConnRow {
  _ConnRow(this.connection, this.firstSeen);

  NetConnection connection;
  final int firstSeen;
  int? closedAt;
}

/// 仿 TCPView：手动开启监听后定时刷新本机连接，新出现标绿、刚关闭标红。
class ConnectionsTool extends StatefulWidget {
  const ConnectionsTool({
    super.key,
    required this.active,
    this.snapshot = NetSystem.connections,
  });
  final Future<List<NetConnection>> Function() snapshot;

  final bool active;

  @override
  State<ConnectionsTool> createState() => _ConnectionsToolState();
}

class _ConnectionsToolState extends State<ConnectionsTool> {
  static const _newColor = Color(0xFF22C55E);
  final _filter = TextEditingController();
  final _rows = <String, _ConnRow>{};
  int _round = 0;
  String _protocol = '全部';
  String _state = '全部';
  final _interval = NetNumber.time('刷新间隔', '2', min: 500, max: 3600000);
  int _refreshMs = 2000;
  bool _monitoring = false;
  bool _hideLoopback = false;
  bool _loading = false;
  String? _error;
  String? _selectedKey;
  DateTime? _updatedAt;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _filter.addListener(_filterChanged);
  }

  void _filterChanged() => setState(() {});

  @override
  void didUpdateWidget(covariant ConnectionsTool oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _syncTimer();
  }

  /// 只在开启监听且页面可见时刷新，避免后台反复拉起 lsof / netstat。
  void _syncTimer() {
    _timer?.cancel();
    _timer = null;
    if (_monitoring && widget.active) {
      _timer = Timer.periodic(
        Duration(milliseconds: _refreshMs),
        (_) => _refresh(),
      );
    }
  }

  void _setMonitoring(bool on) {
    if (on) {
      final ms = _interval.read(context);
      if (ms == null) return;
      _refreshMs = ms;
    }
    setState(() => _monitoring = on);
    _syncTimer();
    if (on) _refresh();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _interval.dispose();
    _filter.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final list = await widget.snapshot();
      if (!mounted) return;
      final round = ++_round;
      final current = {for (final c in list) c.key: c};
      setState(() {
        _error = null;
        _updatedAt = DateTime.now();
        for (final entry in current.entries) {
          final existing = _rows[entry.key];
          if (existing == null || existing.closedAt != null) {
            _rows[entry.key] = _ConnRow(entry.value, round);
          } else {
            // 连接键不含 TCP 状态和进程名。保留首次出现轮次，更新本轮快照。
            existing.connection = entry.value;
          }
        }
        for (final row in _rows.values) {
          if (!current.containsKey(row.connection.key)) row.closedAt ??= round;
        }
        _rows.removeWhere(
          (_, row) => row.closedAt != null && round - row.closedAt! >= 2,
        );
      });
    } catch (e) {
      if (mounted) setState(() => _error = errorText(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _clear() => setState(() {
    _rows.clear();
    _round = 0;
    _selectedKey = null;
    _updatedAt = null;
  });

  bool _isLoopback(String endpoint) =>
      endpoint.startsWith('127.') ||
      endpoint.startsWith('[::1]') ||
      endpoint.startsWith('::1');

  List<_ConnRow> get _visible {
    final keyword = _filter.text.trim().toLowerCase();
    final list = _rows.values.where((row) {
      final c = row.connection;
      if (_protocol != '全部' && !c.protocol.startsWith(_protocol)) return false;
      if (_state == 'LISTEN' && c.state != 'LISTEN' && c.state != 'LISTENING') {
        return false;
      }
      if (_state == 'ESTABLISHED' && c.state != 'ESTABLISHED') return false;
      if (_hideLoopback &&
          _isLoopback(c.local) &&
          (c.remote.isEmpty || _isLoopback(c.remote))) {
        return false;
      }
      if (keyword.isEmpty) return true;
      return '${c.process} ${c.pid} ${c.local} ${c.remote} ${c.state}'
          .toLowerCase()
          .contains(keyword);
    }).toList();
    list.sort((a, b) {
      final p = a.connection.process.toLowerCase().compareTo(
        b.connection.process.toLowerCase(),
      );
      return p != 0 ? p : a.connection.local.compareTo(b.connection.local);
    });
    return list;
  }

  Future<void> _kill(NetConnection c) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('结束进程'),
        content: Text(
          '确定结束「${c.process.isEmpty ? '未知进程' : c.process}」（PID ${c.pid}）？未保存的数据会丢失。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              '结束',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ok = c.pid != pid && Process.killPid(c.pid);
    AppToast.show(context, ok ? '已发送结束信号' : '无法结束该进程（可能需要更高权限或已退出）');
    unawaited(_refresh());
  }

  NetStatus get _status {
    if (_error != null) return NetStatus.error('读取失败：$_error');
    if (_monitoring && !widget.active) {
      return const NetStatus.warn('监听已暂停（页面不可见）');
    }
    if (_monitoring) {
      return NetStatus.running(
        '监听中 · 每 ${netSeconds(_refreshMs)} 秒刷新 · ${_rows.length} 条',
      );
    }
    if (_loading) return const NetStatus.running('正在读取');
    if (_rows.isNotEmpty) {
      return NetStatus.idle('未监听 · 显示 ${_fmtTime(_updatedAt)} 的快照');
    }
    return const NetStatus.idle('未开启监听');
  }

  String _fmtTime(DateTime? t) => t == null
      ? '-'
      : '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final rows = _visible;
    final selectedIndex = rows.indexWhere(
      (r) => r.connection.key == _selectedKey,
    );
    final selected = selectedIndex < 0 ? null : rows[selectedIndex].connection;
    final tcp = _rows.values
        .where((r) => r.connection.protocol.startsWith('TCP'))
        .length;
    Widget legend(Color color, String text) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.35),
            border: Border.all(color: color),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          text,
          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
        ),
      ],
    );
    return NetToolFrame(
      title: '网络连接',
      description: Platform.isMacOS
          ? '列出本机 TCP / UDP 连接及所属进程。点击「开始监听」后定时刷新：绿色为新出现，红色为刚关闭。macOS 上只能看到当前用户的进程。'
          : '列出本机 TCP / UDP 连接及所属进程。点击「开始监听」后定时刷新：绿色为新出现，红色为刚关闭。系统服务的进程名可能需要管理员权限才能显示。',
      status: _status,
      controls: [
        _monitoring
            ? NetButton(
                label: '停止监听',
                icon: Icons.stop,
                onPressed: () => _setMonitoring(false),
              )
            : NetButton(
                label: '开始监听',
                icon: Icons.play_arrow,
                onPressed: () => _setMonitoring(true),
              ),
        _interval.field(enabled: !_monitoring, width: 145),
        NetButton(
          label: '刷新一次',
          icon: Icons.refresh,
          primary: false,
          busy: _loading && !_monitoring,
          onPressed: _loading ? null : _refresh,
        ),
        NetField(controller: _filter, label: '过滤（进程 / 端口 / 地址）', width: 220),
        NetDropdown<String>(
          label: '协议',
          value: _protocol,
          width: 100,
          items: const {'全部': '全部', 'TCP': 'TCP', 'UDP': 'UDP'},
          onChanged: (v) => setState(() => _protocol = v),
        ),
        NetDropdown<String>(
          label: '状态',
          value: _state,
          width: 120,
          items: const {'全部': '全部', 'LISTEN': '监听中', 'ESTABLISHED': '已建立'},
          onChanged: (v) => setState(() => _state = v),
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(
              value: _hideLoopback,
              onChanged: (v) => setState(() => _hideLoopback = v ?? false),
            ),
            const Text('隐藏本机回环', style: TextStyle(fontSize: 13)),
          ],
        ),
        NetButton(
          label: '结束进程',
          icon: Icons.close,
          primary: false,
          onPressed: selected == null ? null : () => _kill(selected),
        ),
        NetButton(
          label: '复制列表',
          icon: Icons.copy,
          primary: false,
          onPressed: rows.isEmpty
              ? null
              : () => copyText(
                  context,
                  [
                    '协议\t本地地址\t远端地址\t状态\tPID\t进程',
                    for (final r in rows)
                      [
                        r.connection.protocol,
                        r.connection.local,
                        r.connection.remote,
                        r.connection.state,
                        r.connection.pid,
                        r.connection.process,
                      ].join('\t'),
                  ].join('\n'),
                ),
        ),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _rows.isEmpty ? null : _clear,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectionArea(
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _rows.isEmpty
                        ? '暂无数据'
                        : '共 ${_rows.length} 条（TCP $tcp，UDP ${_rows.length - tcp}），当前显示 ${rows.length} 条 · 更新于 ${_fmtTime(_updatedAt)}',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                legend(_newColor, '新出现'),
                const SizedBox(width: 12),
                legend(scheme.error, '刚关闭'),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: NetTable(
              columns: const ['协议', '本地地址', '远端地址', '状态', 'PID', '进程'],
              flex: const [1, 4, 4, 2, 1, 3],
              selected: selectedIndex < 0 ? null : selectedIndex,
              onRowTap: (i) =>
                  setState(() => _selectedKey = rows[i].connection.key),
              rowColors: [
                for (final r in rows)
                  r.closedAt != null
                      ? scheme.error.withValues(alpha: 0.16)
                      : r.firstSeen > 1 && _round - r.firstSeen < 2
                      ? _newColor.withValues(alpha: 0.16)
                      : null,
              ],
              rows: [
                for (final r in rows)
                  [
                    r.connection.protocol,
                    r.connection.local,
                    r.connection.remote,
                    r.connection.state,
                    '${r.connection.pid}',
                    r.connection.process,
                  ],
              ],
              empty: _rows.isNotEmpty
                  ? '没有符合筛选条件的连接'
                  : _loading
                  ? '正在读取连接…'
                  : _monitoring
                  ? '当前没有连接'
                  : '点击「开始监听」持续查看本机网络连接，或「刷新一次」获取快照',
            ),
          ),
        ],
      ),
    );
  }
}

class LanScanTool extends StatefulWidget {
  const LanScanTool({super.key});

  @override
  State<LanScanTool> createState() => _LanScanToolState();
}

class _LanScanToolState extends State<LanScanTool> {
  final _range = TextEditingController();
  final _devices = <String, LanDevice>{};
  bool _mdns = true;
  bool _ssdp = true;
  bool _identify = true;
  bool _busy = false;
  int _done = 0;
  int _total = 0;
  String? _error;
  String _phase = '';
  int _generation = 0;
  String? _selectedIp;
  LanKind? _kindFilter;

  @override
  void initState() {
    super.initState();
    NetworkInterface.list().then((interfaces) {
      final candidates = LanAddress.sorted([
        for (final i in interfaces)
          for (final a in i.addresses) LanAddress(a.address, i.name),
      ]);
      if (!mounted || candidates.isEmpty || _range.text.isNotEmpty) return;
      final parts = candidates.first.address.split('.');
      setState(() => _range.text = '${parts.take(3).join('.')}.1-254');
    });
  }

  @override
  void dispose() {
    _generation++;
    _range.dispose();
    super.dispose();
  }

  LanDevice _device(String ip) => _devices.putIfAbsent(ip, () => LanDevice(ip));

  /// 被拒绝连接也说明主机在线，适合不回 ping 的设备。
  static Future<bool> _tcpAlive(String ip) async {
    for (final port in const [80, 443, 22, 445, 62078]) {
      try {
        final socket = await Socket.connect(
          ip,
          port,
          timeout: const Duration(milliseconds: 350),
        );
        socket.destroy();
        return true;
      } on SocketException catch (e) {
        final code = e.osError?.errorCode;
        if (code == 61 || code == 111 || code == 10061) return true;
      }
    }
    return false;
  }

  /// 发现任务的结果先转成值，扫描被停止时不会出现未处理异常。
  static Future<Object> _settle<T extends Object>(Future<T> future) =>
      future.then<Object>((v) => v, onError: (Object e) => e);

  Future<void> _scan() async {
    final spec = requireInput(context, _range, '地址范围');
    if (spec == null) return;
    List<String> targets;
    try {
      targets = NetParsers.ipv4Range(spec);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    final generation = ++_generation;
    bool stale() => !mounted || generation != _generation;
    setState(() {
      _busy = true;
      _error = null;
      _devices.clear();
      _selectedIp = null;
      _done = 0;
      _total = targets.length;
      _phase = 'Ping 与端口探测';
    });
    final inRange = targets.toSet();
    final mdns = _mdns ? _settle(MdnsDiscovery.discover()) : null;
    final ssdp = _ssdp ? _settle(SsdpDiscovery.discover()) : null;
    final gateway = _settle(NetSystem.defaultGateway().then((g) => g ?? ''));
    await runPool<String>(targets, 64, (ip) async {
      final ping = await NetSystem.pingOnce(
        ip,
        timeout: const Duration(milliseconds: 700),
      );
      final alive = ping.ok || await _tcpAlive(ip);
      if (stale()) return;
      setState(() {
        _done++;
        if (alive) {
          _device(ip)
            ..ms = ping.ms
            ..sources.add(ping.ok ? 'Ping' : 'TCP');
        }
      });
    }, shouldStop: stale);
    if (stale()) return;
    setState(() => _phase = '读取 ARP 表');
    try {
      final arp = await NetSystem.arpTable();
      if (stale()) return;
      setState(() {
        for (final entry in arp.entries) {
          if (!inRange.contains(entry.key)) continue;
          _device(entry.key)
            ..mac = entry.value
            ..sources.add('ARP');
        }
      });
    } catch (_) {}
    final gatewayIp = await gateway;
    if (gatewayIp is String && _devices.containsKey(gatewayIp)) {
      _devices[gatewayIp]!.isGateway = true;
    }
    final errors = <String>[];
    if (mdns != null) {
      setState(() => _phase = '等待 mDNS 响应');
      final found = await mdns;
      if (stale()) return;
      setState(() {
        if (found is! Map<String, MdnsService>) {
          errors.add(errorText(found));
          return;
        }
        for (final service in found.values) {
          if (!inRange.contains(service.address)) continue;
          final d = _device(service.address)..sources.add('mDNS');
          d.services.addAll(service.services.map(MdnsService.shortService));
          d.name ??= service.displayName;
        }
      });
    }
    if (ssdp != null) {
      setState(() => _phase = '等待 SSDP 响应');
      final found = await ssdp;
      if (stale()) return;
      setState(() {
        if (found is! Map<String, Map<String, String>>) {
          errors.add('SSDP：${errorText(found)}');
          return;
        }
        for (final entry in found.entries) {
          if (!inRange.contains(entry.key)) continue;
          final d = _device(entry.key)..sources.add('SSDP');
          d.ssdp.addAll(entry.value);
          d.name ??=
              entry.value['friendlyname'] ?? entry.value['devname.bambu.com'];
        }
      });
    }
    if (stale()) return;
    setState(() => _phase = '反向解析主机名');
    await runPool<LanDevice>(
      _devices.values.where((h) => h.name == null).toList(),
      16,
      (device) async {
        try {
          final result = await InternetAddress(
            device.ip,
          ).reverse().timeout(const Duration(milliseconds: 1500));
          if (result.host != device.ip && !stale()) {
            setState(() => device.name = result.host);
          }
        } catch (_) {}
      },
      shouldStop: stale,
    );
    if (stale()) return;
    for (final d in _devices.values) {
      d.classify();
    }
    if (_identify) {
      final list = _devices.values.toList();
      setState(() {
        _phase = '识别设备类型';
        _done = 0;
        _total = list.length;
      });
      await runPool<LanDevice>(list, 8, (device) async {
        await LanIdentify.identify(device);
        if (!stale()) setState(() => _done++);
      }, shouldStop: stale);
    }
    if (!stale()) {
      setState(() {
        _busy = false;
        _phase = '';
        _done = _total;
        if (errors.isNotEmpty) _error = errors.join('\n');
      });
      _saveSummary(errors.isEmpty ? '完成' : '有 ${errors.length} 项异常');
    }
  }

  void _saveSummary(String state) {
    ReportScope.read(
      context,
    )?.history?.save('局域网扫描', '$state · 共 ${_devices.length} 台设备');
  }

  void _stop() => setState(() {
    _saveSummary('手动停止');
    _generation++;
    _busy = false;
    _phase = '';
  });

  void _clear() => setState(() {
    _devices.clear();
    _selectedIp = null;
    _total = _done = 0;
    _error = null;
    _kindFilter = null;
  });

  int _ipOrder(String ip) =>
      ip.split('.').fold(0, (v, p) => v * 256 + (int.tryParse(p) ?? 0));

  @override
  Widget build(BuildContext context) {
    final all = _devices.values.toList()
      ..sort((a, b) => _ipOrder(a.ip).compareTo(_ipOrder(b.ip)));
    final kinds = {for (final d in all) d.kind};
    final devices = _kindFilter == null
        ? all
        : all.where((d) => d.kind == _kindFilter).toList();
    final selected = _devices[_selectedIp];
    final selectedIndex = selected == null ? -1 : devices.indexOf(selected);
    final status = _busy
        ? NetStatus.running(
            '$_phase · ${_total == 0 ? '' : '$_done / $_total · '}已发现 ${all.length} 台',
          )
        : _error != null && all.isEmpty
        ? NetStatus.error(_error!)
        : _total > 0
        ? NetStatus.ok(
            '发现 ${all.length} 台设备'
            '${all.where((d) => d.kind != LanKind.unknown).isEmpty ? '' : '，已识别 ${all.where((d) => d.kind != LanKind.unknown).length} 台'}',
          )
        : const NetStatus.idle('未扫描');
    return NetToolFrame(
      title: '局域网扫描',
      minBodyHeight: 290,
      minBodyWidth: 360 + 340 + NetSplit.handleExtent,
      description:
          '并发 ping 网段，不回 ping 的设备再用 TCP 探测；读取 ARP 补充 MAC，通过 mDNS、SSDP 发现设备名与服务，再按开放端口和网页指纹识别打印机、3D 打印机、摄像头、NAS 等。'
          '选中设备后可在右侧执行通用操作。首次访问局域网时 macOS 可能弹出“本地网络”权限，需要允许。',
      status: status,
      controls: [
        NetField(
          controller: _range,
          label: '地址范围',
          hint: '192.168.1.1-254 或 192.168.1.0/24',
          width: 260,
          enabled: !_busy,
        ),
        for (final (label, value, setter) in [
          ('mDNS', _mdns, (bool v) => _mdns = v),
          ('SSDP', _ssdp, (bool v) => _ssdp = v),
          ('识别设备类型', _identify, (bool v) => _identify = v),
        ])
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Checkbox(
                value: value,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => setter(v ?? true)),
              ),
              Text(label, style: const TextStyle(fontSize: 13)),
            ],
          ),
        _busy
            ? NetButton(label: '停止', icon: Icons.stop, onPressed: _stop)
            : NetButton(
                label: '扫描',
                icon: Icons.travel_explore,
                onPressed: _scan,
              ),
        NetDropdown<LanKind?>(
          key: ValueKey(kinds.length),
          label: '类型',
          value: kinds.contains(_kindFilter) ? _kindFilter : null,
          width: 140,
          items: {
            null: '全部类型',
            for (final k in LanKind.values)
              if (kinds.contains(k)) k: k.label,
          },
          onChanged: (v) => setState(() => _kindFilter = v),
        ),
        const TimingHelp(kinds: [TimingKind.rtt]),
        NetButton(
          label: '复制结果',
          icon: Icons.copy,
          primary: false,
          onPressed: all.isEmpty
              ? null
              : () => copyText(
                  context,
                  [
                    'IP\t类型\t名称\tMAC\t开放端口\t服务\t延迟',
                    for (final d in all)
                      [
                        d.ip,
                        d.kindLabel,
                        d.displayName,
                        d.mac ?? '',
                        (d.openPorts.toList()..sort()).join(','),
                        d.services.join(' '),
                        fmtMs(d.ms),
                      ].join('\t'),
                  ].join('\n'),
                ),
        ),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _busy || all.isEmpty ? null : _clear,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_error != null && all.isNotEmpty)
            NetBanner(
              _error!,
              state: NetState.warn,
              onClose: () => setState(() => _error = null),
            ),
          if (_busy) ...[
            LinearProgressIndicator(value: _total == 0 ? null : _done / _total),
            const SizedBox(height: 8),
          ],
          Expanded(
            child: NetSplit(
              axis: Axis.horizontal,
              initial: 0.56,
              minFirst: 360,
              minSecond: 340,
              first: NetTable(
                columns: const ['IP', '类型', '名称', 'MAC', '端口 / 服务', '延迟'],
                cellColor: (i, c) => c == 5
                    ? TimingKind.rtt.color(context, devices[i].ms)
                    : null,
                flex: const [5, 4, 4, 4, 4, 2],
                selected: selectedIndex < 0 ? null : selectedIndex,
                onRowTap: (i) => setState(() => _selectedIp = devices[i].ip),
                rows: [
                  for (final d in devices)
                    [
                      '${d.ip}${d.isGateway ? '（网关）' : ''}',
                      d.identified || d.kind != LanKind.unknown
                          ? d.kindLabel
                          : '—',
                      d.displayName,
                      d.mac == null
                          ? ''
                          : '${d.mac}${d.randomMac ? '（随机）' : ''}',
                      [
                        ...(d.openPorts.toList()..sort()).map((p) => '$p'),
                        ...d.services,
                      ].join(' '),
                      fmtMs(d.ms),
                    ],
                ],
                empty: _busy ? '扫描中…' : '点击扫描查找局域网设备',
              ),
              second: selected == null
                  ? const _DeviceHint()
                  : _DeviceDetail(
                      key: ValueKey(selected.ip),
                      device: selected,
                      onChanged: () => setState(() {}),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DeviceHint extends StatelessWidget {
  const _DeviceHint();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SelectionArea(
      child: NetPanel(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.devices_other_outlined,
                size: 40,
                color: scheme.primary,
              ),
              const SizedBox(height: 10),
              const Text(
                '选择左侧设备',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Text(
                '可查看识别依据，并执行打印机状态、3D 打印机状态、\nSNMP、HTTP 请求、TCP / UDP 发送、端口探测等操作。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceDetail extends StatefulWidget {
  const _DeviceDetail({
    super.key,
    required this.device,
    required this.onChanged,
  });

  final LanDevice device;
  final VoidCallback onChanged;

  @override
  State<_DeviceDetail> createState() => _DeviceDetailState();
}

class _DeviceDetailState extends State<_DeviceDetail> {
  LanDevice get d => widget.device;
  late LanAction _action = _actions.first;
  final _fields = <String, TextEditingController>{};
  bool _running = false;
  bool _identifying = false;
  String _output = '';
  NetStatus? _result;

  /// 针对该设备类型的专用操作排在前面，通用操作随后。
  List<LanAction> get _actions => [
    ...lanActions.where((a) => a.appliesTo != null && a.available(d)),
    ...lanActions.where((a) => a.appliesTo == null),
  ];

  @override
  void initState() {
    super.initState();
    _resetFields();
  }

  @override
  void dispose() {
    for (final c in _fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _resetFields() {
    for (final c in _fields.values) {
      c.dispose();
    }
    _fields.clear();
    for (final p in _action.params) {
      _fields[p.key] = TextEditingController(text: p.initialValue(d));
    }
  }

  Future<void> _run() async {
    final action = _action;
    setState(() {
      _running = true;
      _result = NetStatus.running('正在执行「${action.label}」');
    });
    final started = DateTime.now();
    String output;
    NetStatus result;
    try {
      output = await action.run(d, {
        for (final e in _fields.entries) e.key: e.value.text,
      });
      final ms = DateTime.now().difference(started).inMilliseconds;
      result = NetStatus.ok('「${action.label}」完成 · $ms ms');
    } catch (e) {
      output = '失败：${errorText(e)}';
      result = NetStatus.error('「${action.label}」失败');
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _output = output;
      _result = result;
    });
    widget.onChanged();
  }

  Future<void> _reidentify() async {
    setState(() => _identifying = true);
    await LanIdentify.identify(d);
    if (!mounted) return;
    setState(() {
      _identifying = false;
      if (!_actions.contains(_action)) _action = _actions.first;
    });
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final actions = _actions;
    final ports = d.openPorts.toList()..sort();
    final info = <(String, String)>[
      if (d.mac != null) ('MAC', '${d.mac}${d.randomMac ? '（随机地址）' : ''}'),
      if (d.ms != null) ('延迟', fmtMs(d.ms)),
      ('发现方式', d.sources.join(' / ')),
      if (d.ssdp['manufacturer'] != null || d.ssdp['modelname'] != null)
        (
          'UPnP',
          [
            d.ssdp['manufacturer'],
            d.ssdp['modelname'],
            d.ssdp['modelnumber'],
          ].whereType<String>().join(' · '),
        ),
      if (d.ssdp['server'] != null) ('SSDP', d.ssdp['server']!),
      if (d.ssdp['devmodel.bambu.com'] != null)
        ('拓竹型号', d.ssdp['devmodel.bambu.com']!),
      for (final h in d.http.values)
        (
          'HTTP ${h.port}',
          [
            'HTTP ${h.status}',
            h.title,
            h.server,
          ].whereType<String>().join(' · '),
        ),
    ];
    return NetPanel(
      padding: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(d.kind.icon, color: scheme.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: SelectionArea(
                    key: ValueKey(d.ip),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          d.displayName.isEmpty ? d.ip : d.displayName,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '${d.ip}${d.isGateway ? ' · 网关' : ''} · ${d.kindLabel}',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                NetButton(
                  label: d.identified ? '重新识别' : '识别',
                  icon: Icons.manage_search,
                  primary: false,
                  busy: _identifying,
                  onPressed: _identifying ? null : _reidentify,
                ),
              ],
            ),
          ),
          Divider(height: 1, color: scheme.outline),
          Expanded(
            child: NetSplit(
              initial: 0.6,
              minFirst: 120,
              minSecond: 120,
              first: ListView(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                children: [
                  for (final (k, v) in info)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: 76,
                            child: Text(
                              k,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          Expanded(
                            child: SelectableText(
                              v,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (ports.isNotEmpty || d.services.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    SelectionArea(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final p in ports)
                            _chip(
                              context,
                              '$p ${commonServices[p] ?? _extraPorts[p] ?? ''}'
                                  .trim(),
                              scheme.primary,
                            ),
                          for (final s in d.services)
                            _chip(context, s, scheme.tertiary),
                        ],
                      ),
                    ),
                  ] else if (!d.identified)
                    SelectionArea(
                      child: Text(
                        '尚未探测端口，点击「识别」获取更多信息。',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  const SizedBox(height: 14),
                  SelectionArea(
                    child: Text(
                      '操作',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final a in actions)
                        ChoiceChip(
                          avatar: Icon(a.icon, size: 15),
                          label: Text(
                            a.label,
                            style: const TextStyle(fontSize: 12),
                          ),
                          visualDensity: VisualDensity.compact,
                          selected: a == _action,
                          onSelected: _running
                              ? null
                              : (_) => setState(() {
                                  _action = a;
                                  _resetFields();
                                }),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SelectionArea(
                    child: Text(
                      _action.description,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.45,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  LayoutBuilder(
                    builder: (context, constraints) => Wrap(
                      spacing: 8,
                      runSpacing: 10,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        for (final p in _action.params)
                          NetField(
                            controller: _fields[p.key]!,
                            label: p.label,
                            hint: p.hint,
                            width: p.width ?? constraints.maxWidth,
                            obscure: p.obscure,
                            maxLines: p.lines,
                            onSubmitted: p.lines == 1 ? (_) => _run() : null,
                          ),
                        NetButton(
                          label: '执行',
                          icon: _action.icon,
                          busy: _running,
                          onPressed: _running ? null : _run,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              second: Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_result != null) ...[
                      Align(
                        alignment: Alignment.centerLeft,
                        child: SelectionArea(
                          child: NetStatusChip(_result!, compact: true),
                        ),
                      ),
                      const SizedBox(height: 6),
                    ],
                    Expanded(
                      child: NetTextBlock(
                        _output,
                        placeholder: '执行结果显示在这里',
                        onClear: () => setState(() {
                          _output = '';
                          _result = null;
                        }),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  static const _extraPorts = {
    322: 'RTSPS',
    515: 'LPD',
    631: 'IPP',
    990: 'FTPS',
    1883: 'MQTT',
    3232: 'ESP OTA',
    5000: 'HTTP',
    5001: 'HTTPS',
    6000: 'Video',
    7125: 'Moonraker',
    8008: 'Cast',
    8009: 'Cast',
    8123: 'HA',
    8266: 'ESP OTA',
    8883: 'MQTTS',
    8899: 'FlashForge',
    9100: 'RAW',
    9999: 'WS',
    62078: 'iPhone',
  };

  Widget _chip(BuildContext context, String text, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(5),
      border: Border.all(color: color.withValues(alpha: 0.4)),
    ),
    child: Text(text, style: TextStyle(fontSize: 11.5, color: color)),
  );
}

class WakeOnLanTool extends StatefulWidget {
  const WakeOnLanTool({super.key});

  @override
  State<WakeOnLanTool> createState() => _WakeOnLanToolState();
}

class _WakeOnLanToolState extends State<WakeOnLanTool> {
  static File get _store => AppSupportPaths.file('net_tools_wol.json');
  final _mac = TextEditingController();
  final _broadcast = TextEditingController(text: '255.255.255.255');
  final _port = TextEditingController(text: '9');
  List<String> _recent = const [];
  NetStatus _status = const NetStatus.idle('未发送');
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    try {
      _recent = (jsonDecode(_store.readAsStringSync()) as List).cast<String>();
    } catch (_) {}
  }

  @override
  void dispose() {
    _mac.dispose();
    _broadcast.dispose();
    _port.dispose();
    super.dispose();
  }

  void _persist() {
    try {
      _store.parent.createSync(recursive: true);
      _store.writeAsStringSync(jsonEncode(_recent));
    } catch (_) {}
  }

  Future<void> _send() async {
    setState(() {
      _sending = true;
      _status = const NetStatus.running('正在发送唤醒包');
    });
    try {
      final mac = NetParsers.mac(_mac.text);
      final port = int.tryParse(_port.text.trim()) ?? 9;
      await WakeOnLan.send(mac, broadcast: _broadcast.text.trim(), port: port);
      final normalized = mac
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join(':');
      _recent = [
        normalized,
        ..._recent.where((m) => m != normalized),
      ].take(10).toList();
      _persist();
      if (!mounted) return;
      final time = TimeOfDay.now().format(context);
      setState(() => _status = NetStatus.ok('$time 已向 $normalized 发送唤醒包'));
    } catch (e) {
      if (mounted) {
        setState(() => _status = NetStatus.error('发送失败：${errorText(e)}'));
      }
    }
    if (mounted) setState(() => _sending = false);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return NetToolFrame(
      title: '网络唤醒',
      selectableBody: true,
      description:
          '向目标网卡发送 Wake-on-LAN 魔术包（UDP 广播，连发 3 次）。目标机需在 BIOS 和网卡设置中开启网络唤醒，通常只能唤醒同一局域网内的设备。',
      status: _status,
      controls: [
        NetField(
          controller: _mac,
          label: 'MAC 地址',
          width: 200,
          hint: 'aa:bb:cc:dd:ee:ff',
          onSubmitted: (_) => _send(),
        ),
        NetField(controller: _broadcast, label: '广播地址', width: 160),
        NetField(controller: _port, label: '端口', width: 80),
        NetButton(
          label: '发送唤醒包',
          icon: Icons.power_settings_new,
          busy: _sending,
          onPressed: _sending ? null : _send,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '最近使用',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(width: 8),
              if (_recent.isNotEmpty)
                TextButton.icon(
                  onPressed: () {
                    setState(() => _recent = const []);
                    _persist();
                  },
                  icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                  label: const Text('清除记录'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (_recent.isEmpty)
            Text(
              '暂无记录',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final mac in _recent)
                InputChip(
                  label: Text(mac, style: const TextStyle(fontSize: 12)),
                  onPressed: () => setState(() => _mac.text = mac),
                  deleteIcon: const Icon(Icons.close, size: 14),
                  onDeleted: () {
                    setState(
                      () => _recent = _recent.where((m) => m != mac).toList(),
                    );
                    _persist();
                  },
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            '提示：可在「局域网扫描」结果中复制设备 MAC。若跨网段唤醒，需要路由器支持定向广播，并把广播地址改为目标网段的广播地址（如 192.168.2.255）。',
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
