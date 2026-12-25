import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/net_parsers.dart';
import '../core/net_probes.dart';
import '../core/net_system.dart';
import '../core/probe_batch.dart';
import '../logs/probe_log.dart';
import 'dns_client.dart';
import 'domain_lookup.dart';
import 'registration_lookup.dart';

class DnsTool extends StatefulWidget {
  final TextEditingController? target;
  const DnsTool({super.key, this.target});

  @override
  State<DnsTool> createState() => _DnsToolState();
}

class _DnsToolState extends State<DnsTool> {
  static const _system = '系统解析';
  late final _name = widget.target ?? TextEditingController();
  final _server = TextEditingController();
  DnsType _type = DnsType.a;
  List<String> _servers = const [];
  final _batch = ProbeBatch('3', timeoutKey: 'dns');
  final _dnsLog = ProbeLog(const [
    ('轮次', 76),
    ('结果', 94),
    ('开始时间', 181),
    ('查询目标', 206),
    ('类型', 82),
    ('DNS 服务器', 164),
    ('耗时', 112),
    ('超时', 100),
    ('应答数', 78),
    ('传输', 95),
    ('应答与 TTL', 340),
    ('结果说明', 324),
  ]);
  bool get _busy => _batch.busy;
  String _output = '';
  final _commands = NetProcesses();
  @override
  void initState() {
    super.initState();
    NetSystem.dnsServers(processes: _commands).then((servers) {
      if (!mounted) return;
      setState(() {
        _servers = servers;
        if (_server.text.isEmpty) {
          _server.text = servers.isEmpty ? '223.5.5.5' : servers.first;
        }
      });
    });
  }

  @override
  void dispose() {
    _commands.stop();
    _batch.dispose();
    if (widget.target == null) _name.dispose();
    _server.dispose();
    super.dispose();
  }

  Future<void> _query({bool system = false}) async {
    final input = requireInput(context, _name, '域名或 IP');
    if (input == null || _busy) return;
    final isIp = InternetAddress.tryParse(input) != null;
    final type = isIp ? DnsType.ptr : _type;
    final server = _server.text.trim();
    final encrypted = DnsClient.encryptedServer(server);
    final method = encrypted == null
        ? 'UDP'
        : encrypted.scheme == 'https'
        ? 'DoH'
        : 'DoT';
    if (!system &&
        encrypted == null &&
        InternetAddress.tryParse(server) == null) {
      setState(
        () => _batch.status = const NetStatus.error(
          '请填写 DNS 服务器 IP、https://主机/dns-query 或 tls://主机',
        ),
      );
      return;
    }
    final previous = _batch.status;
    final batchRows = <ProbeRow>[];
    int? answers;
    String transport = '—', records = '—';
    String? answerSet, ttls;
    int? minTtl;
    await _batch.start(
      context,
      refresh: () => setState(() {}),
      reset: () {
        _output = '';
        answers = null;
        transport = system ? '系统' : method;
        records = '—';
        answerSet = null;
        ttls = null;
        minTtl = null;
      },
      onResult: (round, total, result) {
        final state = NetLog.status(result);
        final row = ProbeRow(
          state,
          [
            '$round/$total',
            !_batch.busy
                ? '已停止'
                : state == NetState.timeout
                ? '超时'
                : state == NetState.error
                ? '失败'
                : state == NetState.ok
                ? '成功'
                : '提醒',
            probeStamp(_batch.startedAt),
            input,
            system ? 'A/AAAA' : type.label,
            system ? _system : server,
            TimingValue(
              TimingKind.dns,
              _batch.elapsedMs,
              measuredOnFailure: answers != null,
            ),
            '${_batch.timeout.parsed} ms',
            answers?.toString() ?? '—',
            transport,
            records,
            result.text,
          ],
          series:
              '$input · ${system ? _system : server} · ${system ? "A/AAAA" : type.label}',
          interrupted: !_batch.busy,
          facts: {
            '轮次': '$round',
            '传输': transport,
            if (answerSet != null) '应答集': answerSet!,
            if (ttls != null) '各记录 TTL': ttls!,
          },
          metrics: {
            if (minTtl != null) '最低 TTL 秒': minTtl!.toDouble(),
            if (answers != null) '记录数 条': answers!.toDouble(),
          },
          detail: _output,
        );
        _dnsLog.prepend([row]);
        batchRows.add(row);
        ReportScope.read(context)?.history?.save(
          'DNS 查询',
          '$input · ${system ? _system : server} · 第 $round/$total 次\n${result.text}\n${_dnsLog.describe(row)}',
          observations: () => _dnsLog.observations(subset: [row]),
          trends: () => _dnsLog.trends(subset: [row]),
        );
      },
      onError: (e) => _output = '查询失败：$e',
      check: (attempt, timeout) async {
        final name = !system && isIp ? DnsCodec.reverseName(input) : input;
        final watch = Stopwatch()..start();
        final out = StringBuffer();
        NetStatus status;
        if (system) {
          final addresses = await InternetAddress.lookup(name);
          if (!attempt.active) throw StateError('已停止');
          answers = addresses.length;
          answerSet = (addresses.map((a) => a.address).toSet().toList()..sort())
              .join('\n');
          records = addresses.map((e) => e.address).join(', ');
          out
            ..writeln('$_system（操作系统解析器，含 hosts 文件与缓存）')
            ..writeln('耗时 ${watch.elapsedMilliseconds} ms')
            ..writeln();
          for (final a in addresses) {
            out.writeln(
              '${a.type == InternetAddressType.IPv6 ? 'AAAA' : 'A   '}  ${a.address}',
            );
          }
          status = NetStatus.ok(
            '系统解析 · ${addresses.length} 个地址 · ${watch.elapsedMilliseconds} ms${addresses.isEmpty ? '' : ' · ${addresses.first.address}'}',
          );
        } else {
          final response = await DnsClient.query(
            name,
            type,
            server,
            timeout: timeout,
            attempt: attempt,
          );
          if (!attempt.active) throw StateError('已停止');
          answers = response.answers.length;
          if (response.rcode == 0) {
            answerSet = ([
              for (final r in response.answers)
                '${r.name} ${r.typeLabel} ${r.data}',
            ]..sort()).join('\n');
            ttls = ([
              for (final r in response.answers)
                '${r.name} ${r.data} · ${r.ttl} 秒',
            ]..sort()).join('\n');
            if (response.answers.isNotEmpty) {
              minTtl = response.answers
                  .map((r) => r.ttl)
                  .reduce((a, b) => a < b ? a : b);
            }
          }
          transport = encrypted != null
              ? method
              : response.viaTcp
              ? 'UDP → TCP'
              : 'UDP';
          records = response.answers
              .map((r) => '${r.typeLabel} ${r.data} (TTL ${r.ttl})')
              .join(', ');
          out
            ..writeln(
              '服务器 $server · $transport · 类型 ${type.label} · 耗时 ${watch.elapsedMilliseconds} ms',
            )
            ..writeln(
              '状态 ${response.rcodeLabel}${encrypted == null && response.viaTcp ? '（UDP 截断，已改用 TCP）' : ''}',
            )
            ..writeln();
          void section(String title, List<DnsRecord> records) {
            if (records.isEmpty) return;
            out.writeln('—— $title ——');
            for (final r in records) {
              out.writeln(
                '${r.typeLabel.padRight(6)} ${r.name}  TTL ${r.ttl}\n       ${r.data}',
              );
            }
            out.writeln();
          }

          section('应答', response.answers);
          section('授权', response.authority);
          section('附加', response.additional);
          if (response.answers.isEmpty) out.writeln('没有应答记录');
          final summary =
              '${response.rcodeLabel} · ${response.answers.length} 条应答 · ${watch.elapsedMilliseconds} ms${response.answers.isEmpty ? '' : ' · ${response.answers.first.data}'}';
          status = response.rcode != 0
              ? NetStatus.error(summary)
              : response.answers.isEmpty
              ? NetStatus.warn(summary)
              : NetStatus.ok(summary);
        }
        if (attempt.active) _output = out.toString();
        return status;
      },
    );
    if (mounted && !_busy && _batch.status != previous) {
      ReportScope.read(context)?.record(
        'DNS 查询',
        '$input · ${system ? '系统解析' : server}\n${_batch.status?.text}\n${_dnsLog.tsv(batchRows)}',
        archive: false,
        observations: () => _dnsLog.observations(subset: batchRows),
      );
    }
  }

  @override
  Widget build(BuildContext context) => NetToolFrame(
    title: 'DNS 查询',
    modeBusy: _busy,
    status: _batch.status ?? const NetStatus.idle("未查询"),
    description:
        '服务器可填 IP、https://主机/dns-query（DoH）或 tls://主机（DoT），可查 A、AAAA、CNAME、MX、TXT、NS、SOA、SRV 等记录；输入 IP 自动做反向解析（PTR）。'
        '系统解析会使用 hosts 和缓存。次数大于 1 时逐次查询，间隔从上轮结束算起。',
    controls: [
      NetField(
        controller: _name,
        enabled: !_busy,
        label: '域名或 IP',
        hint: '示例：www.example.com',
        width: 260,
        onSubmitted: (_) => _query(),
      ),
      NetDropdown<DnsType>(
        label: '记录类型',
        value: _type,
        width: 110,
        items: {for (final t in DnsType.values) t: t.label},
        onChanged: _busy ? null : (v) => setState(() => _type = v),
      ),
      NetField(
        enabled: !_busy,
        controller: _server,
        label: 'DNS 服务器',
        hint: 'IP / https:// / tls://',
        width: 197,
      ),
      PopupMenuButton<String>(
        enabled: !_busy,
        tooltip: '常用服务器',
        icon: const Icon(Icons.arrow_drop_down_circle_outlined, size: 18),
        onSelected: (v) => setState(() => _server.text = v),
        itemBuilder: (_) => [
          for (final s in _servers)
            PopupMenuItem(value: s, child: Text('$s（本机配置）')),
          for (final s in publicDnsServers.entries)
            PopupMenuItem(value: s.key, child: Text('${s.key}（${s.value}）')),
        ],
      ),
      ..._batch.controls,
      NetButton(
        label: _busy ? '停止' : '查询',
        icon: _busy ? Icons.stop : Icons.search,
        onPressed: _busy ? () => setState(_batch.stop) : _query,
      ),
      if (_dnsLog.rows.isNotEmpty) AnalysisButton(_dnsLog.observations),
      NetButton(
        label: _system,
        primary: false,
        onPressed: _busy ? null : () => _query(system: true),
      ),
    ],
    child: ProbeLogTable(
      _dnsLog,
      title: 'DNS 日志',
      onClear: _busy || _dnsLog.rows.isEmpty
          ? null
          : () => setState(() {
              _output = '';
              _dnsLog.rows.clear();
              _batch.clear();
            }),
    ),
  );
}

class WhoisTool extends StatefulWidget {
  const WhoisTool({super.key, this.service = const RegistrationLookup()});
  final RegistrationLookup service;

  @override
  State<WhoisTool> createState() => _WhoisToolState();
}

class _WhoisToolState extends State<WhoisTool> {
  final _timeout = NetNumber.time(
    '查询超时',
    '15',
    max: 120000,
    timeoutKey: 'registration',
  );
  final _query = TextEditingController();
  bool _busy = false;
  String _output = '';
  NetStatus _status = const NetStatus.idle('未查询');

  @override
  void dispose() {
    _timeout.dispose();
    _query.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    if (_busy) return;
    final input = requireInput(context, _query, '域名、网址或 IP');
    if (input == null) return;
    final ms = _timeout.read(context);
    if (ms == null) return;
    final String query;
    try {
      query = registrationHost(input);
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    setState(() {
      _busy = true;
      _output = '';
      _status = NetStatus.running('正在查询 $query');
    });
    String output;
    NetStatus status;
    try {
      final result = await widget.service.lookup(
        query,
        timeout: Duration(milliseconds: ms),
      );
      final isIp = InternetAddress.tryParse(query) != null;
      output = [
        '来源：${result.server}',
        if (query != result.target) '查询主机：$query',
        '${isIp ? "查询 IP" : "注册域名"}：${result.target}',
        '',
        result.text,
      ].join('\n');
      status = NetStatus.ok('已查询 ${result.target}');
    } catch (e) {
      final reason = e is TimeoutException
          ? '查询超时，请稍后重试'
          : e is SocketException
          ? '无法连接注册服务，请检查网络后重试'
          : errorText(e);
      output = '查询失败：$reason';
      status = NetStatus.error(output);
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _output = output;
        _status = status;
      });
      final record = status.state == NetState.error
          ? '$query · $output'
          : '$query · ${status.text}\n$output';
      ReportScope.read(context)?.record('Whois', '$record\n查询超时 $ms ms');
    }
  }

  @override
  Widget build(BuildContext context) => NetToolFrame(
    title: 'Whois',
    status: _status,
    description:
        '查询域名或 IP 的公开注册信息。输入子域名时会显示对应的注册域名。域名优先使用 HTTPS 查询，IP 使用 WHOIS。',
    controls: [
      NetField(
        controller: _query,
        label: '域名、网址或 IP',
        enabled: !_busy,
        hint: '示例：hub.biqu3d.com',
        width: 260,
        onSubmitted: (_) => _run(),
      ),
      _timeout.field(enabled: !_busy, width: 149),
      NetButton(
        label: '查询',
        icon: Icons.search,
        busy: _busy,
        onPressed: _busy ? null : _run,
      ),
    ],
    child: NetTextBlock(
      _output,
      lineState: (index, line) => index == 0 ? NetLog.line(index, line) : null,
      placeholder: _busy ? '正在查询注册信息…' : '查询结果显示在这里',
      onClear: () => setState(() {
        _output = '';
        _status = const NetStatus.idle('未查询');
      }),
    ),
  );
}

class PortScanTool extends StatefulWidget {
  const PortScanTool({super.key});

  @override
  State<PortScanTool> createState() => _PortScanToolState();
}

class _PortScanToolState extends State<PortScanTool> {
  final _host = TextEditingController();
  final _ports = TextEditingController(text: commonPortSpec);
  int _timeout = 800;
  bool _banner = true;
  bool _busy = false;
  int _done = 0;
  int _total = 0;
  final _open = <PortResult>[];
  String? _error;
  int _generation = 0;

  @override
  void dispose() {
    _generation++;
    _host.dispose();
    _ports.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    final host = requireInput(context, _host, '主机或 IP');
    if (host == null) return;
    List<int> ports;
    try {
      ports = NetParsers.ports(_ports.text);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
      _open.clear();
      _done = 0;
      _total = ports.length;
    });
    try {
      final addresses = await InternetAddress.lookup(host);
      final target = addresses.first;
      await runPool<int>(ports, 128, (port) async {
        final result = await PortScanner.probe(
          target.address,
          port,
          timeout: Duration(milliseconds: _timeout),
          banner: _banner,
        );
        if (!mounted || generation != _generation) return;
        setState(() {
          _done++;
          if (result != null) {
            _open
              ..add(result)
              ..sort((a, b) => a.port.compareTo(b.port));
          }
        });
      }, shouldStop: () => !mounted || generation != _generation);
    } catch (e) {
      if (mounted) setState(() => _error = errorText(e));
    }
    if (mounted && generation == _generation) {
      setState(() => _busy = false);
      _saveSummary(_error ?? '完成');
    }
  }

  void _saveSummary(String state) {
    ReportScope.read(context)?.history?.save(
      '端口扫描',
      '$state · 已检查 $_done / $_total · 开放 ${_open.length} 个',
    );
  }

  @override
  Widget build(BuildContext context) {
    final status = _busy
        ? NetStatus.running('正在扫描 · $_done / $_total · 开放 ${_open.length} 个')
        : _error != null
        ? NetStatus.error(_error!)
        : _total == 0
        ? const NetStatus.idle('未扫描')
        : _done < _total
        ? NetStatus.warn('已停止 · 检查 $_done / $_total · 开放 ${_open.length} 个')
        : _open.isEmpty
        ? NetStatus.warn('完成 · $_total 个端口均未开放')
        : NetStatus.ok('完成 · 开放 ${_open.length} / $_total 个');
    return NetToolFrame(
      title: '端口扫描',
      status: status,
      description: '用 TCP 连接探测端口是否开放，可读取服务主动发送的欢迎信息（如 SSH、FTP）。只扫描你有权测试的设备。',
      controls: [
        NetField(
          controller: _host,
          label: '主机或 IP',
          hint: '示例：192.168.1.10',
          width: 200,
          enabled: !_busy,
        ),
        NetField(
          controller: _ports,
          label: '端口（如 22,80,8000-8100）',
          width: 360,
          enabled: !_busy,
        ),
        PopupMenuButton<String>(
          tooltip: '端口预设',
          enabled: !_busy,
          icon: const Icon(Icons.list_alt, size: 18),
          onSelected: (v) => setState(() => _ports.text = v),
          itemBuilder: (_) => const [
            PopupMenuItem(value: commonPortSpec, child: Text('常用服务')),
            PopupMenuItem(value: '1-1024', child: Text('知名端口 1-1024')),
            PopupMenuItem(
              value: '80,443,1883,8080,8883,3232,8266',
              child: Text('IoT 设备常用'),
            ),
            PopupMenuItem(value: '1-65535', child: Text('全部端口（较慢）')),
          ],
        ),
        NetDropdown<int>(
          label: '超时',
          value: _timeout,
          width: 100,
          items: const {300: '300 ms', 800: '800 ms', 2000: '2 秒'},
          onChanged: _busy ? null : (v) => setState(() => _timeout = v),
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(
              value: _banner,
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _banner = v ?? true),
            ),
            const Text('读取欢迎信息', style: TextStyle(fontSize: 13)),
            const TimingHelp(kinds: [TimingKind.rtt]),
          ],
        ),
        _busy
            ? NetButton(
                label: '停止',
                icon: Icons.stop,
                onPressed: () => setState(() {
                  _generation++;
                  _busy = false;
                  _saveSummary('手动停止');
                }),
              )
            : NetButton(label: '扫描', icon: Icons.radar, onPressed: _scan),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _busy || _total == 0
              ? null
              : () => setState(() {
                  _open.clear();
                  _total = _done = 0;
                  _error = null;
                }),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy) ...[
            LinearProgressIndicator(value: _total == 0 ? 0 : _done / _total),
            const SizedBox(height: 8),
          ],
          Expanded(
            child: NetTable(
              columns: const ['端口', '服务', '连接耗时', '欢迎信息'],
              cellColor: (i, c) =>
                  c == 2 ? TimingKind.rtt.color(context, _open[i].ms) : null,
              flex: const [1, 2, 2, 6],
              rows: [
                for (final r in _open)
                  ['${r.port}', r.service, fmtMs(r.ms), r.banner ?? ''],
              ],
              empty: _busy ? '扫描中…' : '没有发现开放端口',
            ),
          ),
        ],
      ),
    );
  }
}
