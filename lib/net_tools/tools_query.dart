import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'dns_client.dart';
import 'domain_lookup.dart';
import '../ui/app_toast.dart';
import 'http_editor.dart';
import 'http_metrics.dart';
import 'http_chain.dart';
import 'http_request.dart';
import 'net_parsers.dart';
import 'net_probes.dart';
import 'net_system.dart';
import 'diagnostic_report.dart';
import 'net_ui.dart';
import 'probe_batch.dart';
import 'probe_log.dart';
import 'registration_lookup.dart';

class DnsTool extends StatefulWidget {
  const DnsTool({super.key});

  @override
  State<DnsTool> createState() => _DnsToolState();
}

class _DnsToolState extends State<DnsTool> {
  static const _system = '系统解析';
  final _name = TextEditingController();
  final _server = TextEditingController();
  DnsType _type = DnsType.a;
  List<String> _servers = const [];
  final _batch = ProbeBatch('3');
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
    _name.dispose();
    _server.dispose();
    super.dispose();
  }

  Future<void> _query({bool system = false}) async {
    final input = requireInput(context, _name, '域名或 IP');
    if (input == null || _busy) return;
    final isIp = InternetAddress.tryParse(input) != null;
    final type = isIp ? DnsType.ptr : _type;
    final server = _server.text.trim();
    if (!system && InternetAddress.tryParse(server) == null) {
      setState(
        () => _batch.status = const NetStatus.error('请填写有效的 DNS 服务器 IP'),
      );
      return;
    }
    final previous = _batch.status;
    final batchRows = <ProbeRow>[];
    int? answers;
    String transport = '—', records = '—';
    await _batch.start(
      context,
      refresh: () => setState(() {}),
      reset: () {
        _output = '';
        answers = null;
        transport = system ? '系统' : 'UDP';
        records = '—';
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
            TimingValue(TimingKind.dns, _batch.elapsedMs),
            '${_batch.timeout.parsed} ms',
            answers?.toString() ?? '—',
            transport,
            records,
            result.text,
          ],
          series:
              '$input · ${system ? _system : server} · ${system ? "A/AAAA" : type.label}',
          interrupted: !_batch.busy,
          detail: _output,
        );
        _dnsLog.prepend([row]);
        batchRows.add(row);
        ReportScope.read(context)?.history?.save(
          'DNS 查询',
          '$input · ${system ? _system : server} · 第 $round/$total 次\n${result.text}\n${_dnsLog.describe(row)}',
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
          transport = response.viaTcp ? 'UDP → TCP' : 'UDP';
          records = response.answers
              .map((r) => '${r.typeLabel} ${r.data} (TTL ${r.ttl})')
              .join(', ');
          out
            ..writeln(
              '服务器 $server · 类型 ${type.label} · 耗时 ${watch.elapsedMilliseconds} ms',
            )
            ..writeln(
              '状态 ${response.rcodeLabel}${response.viaTcp ? '（UDP 截断，已改用 TCP）' : ''}',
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
      );
    }
  }

  @override
  Widget build(BuildContext context) => NetToolFrame(
    title: 'DNS 查询',
    status: _batch.status ?? const NetStatus.idle("未查询"),
    description:
        '直接向指定 DNS 服务器发送查询，可查 A、AAAA、CNAME、MX、TXT、NS、SOA、SRV 等记录；输入 IP 自动做反向解析（PTR）。'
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
        width: 150,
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

/// 独立日志窗口没有网络工具页。先让用户核对请求，再在本窗口显示检测结果。
Future<void> showLogHttpTrace(
  BuildContext context,
  Map draft,
  ReportBook book,
  CurlParser? parseCurl,
) async {
  final RequestDraft initial;
  try {
    initial = RequestDraft.fromMap(draft);
  } on FormatException catch (error) {
    AppToast.show(context, error.message);
    return;
  }
  final request = await showDialog<ProbeRequest>(
    context: context,
    builder: (_) => HttpEditor(initial: initial, parseCurl: parseCurl),
  );
  if (!context.mounted || request == null) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialog) => Dialog.fullscreen(
      child: Column(
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () => Navigator.of(dialog).pop(),
              icon: const Icon(Icons.close, size: 16),
              label: const Text('返回 App端日志'),
            ),
          ),
          Expanded(
            child: ReportScope(
              book: book,
              child: HttpTool(parseCurl: parseCurl, initial: request),
            ),
          ),
        ],
      ),
    ),
  );
}

class HttpTool extends StatefulWidget {
  const HttpTool({super.key, this.parseCurl, this.initial});
  final ProbeRequest? initial;
  final CurlParser? parseCurl;

  @override
  State<HttpTool> createState() => HttpToolState();
}

class HttpToolState extends State<HttpTool> {
  final _url = TextEditingController();
  String _method = 'GET';
  final _batch = ProbeBatch('15');
  final _requests = HttpRequestLog();
  bool get _busy => _batch.busy;
  HttpTiming? _timing;
  String? _error;
  bool _secure = true;
  ProbeRequest? _imported;
  HttpChain? _chain;
  bool _confirming = false;
  @override
  void initState() {
    super.initState();
    if (widget.initial case final request?) _applyRequest(request);
  }

  void _applyRequest(ProbeRequest request) {
    _imported = request;
    _method = request.method;
    _url.text = request.uri.toString();
    _secure = request.uri.scheme == 'https';
    _batch.count.text = '1';
  }

  Future<void> edit({Map? fromLog}) async {
    if (_busy || _confirming) {
      AppToast.show(context, '请先停止当前检测');
      return;
    }
    try {
      final old = _imported;
      final initial = fromLog != null
          ? RequestDraft.fromMap(fromLog)
          : RequestDraft(
              _url.text,
              _method,
              old?.headerText ?? '',
              old?.body ?? '',
              [],
            );
      final result = await showDialog<ProbeRequest>(
        context: context,
        builder: (_) => HttpEditor(
          initial: initial,
          parseCurl: widget.parseCurl,
          follow: fromLog == null && old?.follow == true,
        ),
      );
      if (result == null || !mounted || _busy) return;
      setState(() {
        _clearRequest();
        _applyRequest(result);
      });
    } on FormatException catch (e) {
      if (mounted) AppToast.show(context, e.message);
    }
  }

  void _clearRequest() {
    _imported = null;
    _url.clear();
    _method = 'GET';
    _secure = true;
    _batch.clear();
    _error = null;
    _timing = null;
    _chain = null;
  }

  @override
  void dispose() {
    _batch.dispose();
    _url.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    if (_busy || _confirming) return;
    final ProbeRequest request;
    try {
      request = _imported ?? ProbeRequest(_url.text, method: _method);
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    final uri = request.uri;
    final method = request.method;
    if (!request.readOnly) {
      final count = _batch.count.read(context);
      if (count == null) return;
      _confirming = true;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('确认发送 $count 次 $method 请求？'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: SelectableText(
                '$uri\n\n请求头 ${request.headers.length} 项 · 正文 ${request.bytes.length} B\n该操作可能修改服务端数据。请确认目标环境和发送次数。',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认发送'),
            ),
          ],
        ),
      );
      _confirming = false;
      if (!mounted || ok != true) return;
    }
    final previous = _batch.status;
    final batchRows = <ProbeRow>[];
    await _batch.start(
      context,
      refresh: () => setState(() {}),
      reset: () {
        _secure = uri.scheme == 'https';
        _chain = HttpChain(request);
        _timing = null;
        _error = null;
      },
      onError: (message) {
        _error = '${_timing?.stage ?? "请求"} · $message';
      },
      onResult: (round, total, result) {
        final rows = _requests.capture(_chain!, round, total, result);
        batchRows.addAll(rows);
        ReportScope.read(context)?.history?.save(
          'HTTP / TLS',
          [
            '$method $uri · 第 $round/$total 次',
            result.text,
            '超时 ${_batch.timeout.parsed} ms · 间隔 ${_batch.interval.parsed} ms',
            _requests.tsv(rows),
            _chain!.trace,
          ].join('\n'),
        );
      },
      check: (attempt, timeout) async {
        final chain = _chain!;
        final timing = await chain.run(attempt, timeout, (t) {
          if (mounted && attempt.active) {
            setState(() => _timing = t);
          }
        });
        final code = int.tryParse(
          timing.statusLine?.split(' ').elementAtOrNull(1) ?? '',
        );
        if (code == null) throw const FormatException('无法识别 HTTP 状态码');
        final label =
            'HTTP $code · ${fmtMs(chain.elapsedMs)}${chain.hops.length > 1 ? " · ${chain.hops.length} 跳" : ""}';
        if (chain.stopped != null) {
          return NetStatus.warn('$label · ${chain.stopped}');
        }
        if (timing.capped) return NetStatus.warn('$label · 达到 4 MiB 读取上限');
        return code >= 400 ? NetStatus.warn(label) : NetStatus.ok(label);
      },
    );
    if (mounted && !_busy && _batch.status != previous) {
      ReportScope.read(context)?.record(
        'HTTP / TLS',
        '$method $uri\n${_batch.status?.text}\n${_requests.tsv(batchRows)}',
        archive: false,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = _timing;
    final cert = t?.certificate;
    return NetToolFrame(
      title: 'HTTP / TLS',
      status: _batch.checking && t != null
          ? NetStatus.running('${_batch.status?.text} · ${t.stage}')
          : _batch.status ?? const NetStatus.idle('未检查'),
      description: _imported == null
          ? '可导入 cURL、JSON 或从 App 端日志跟踪接口。点击问号查看口径。证书校验失败时停止发送。每跳一行，横向滚动查看全部耗时，点击行查看响应和链路。'
          : '$_method · 自定义请求头 ${_imported!.headers.length} 项 · 正文 ${_imported!.bytes.length} B · ${_imported!.follow ? "跟踪同源跳转" : "不跟随跳转"} · 指标显示当前一跳，完整过程见链路详情。',
      controls: [
        NetField(
          enabled: !_busy && _imported == null,
          controller: _url,
          label: 'URL',
          hint: '示例：https://www.example.com/',
          width: 360,
          onSubmitted: (_) => _run(),
        ),
        NetDropdown<String>(
          label: '方法',
          value: _method,
          width: 100,
          items: {
            for (final m
                in (_imported == null
                    ? const ['GET', 'HEAD']
                    : ProbeRequest.methods))
              m: m,
          },
          onChanged: _busy || _imported != null
              ? null
              : (v) => setState(() => _method = v),
        ),
        NetButton(
          label: _imported == null ? '导入接口' : '编辑接口',
          icon: Icons.input,
          primary: false,
          onPressed: _busy ? null : () => edit(),
        ),
        if (_imported != null)
          NetButton(
            label: '移除接口',
            primary: false,
            onPressed: _busy ? null : () => setState(_clearRequest),
          ),
        ..._batch.controls,
        NetButton(
          label: _busy
              ? '停止'
              : _imported == null
              ? '检查'
              : '发送并跟踪',
          icon: _busy ? Icons.stop : Icons.bolt,
          onPressed: _busy ? () => setState(_batch.stop) : _run,
        ),
        NetButton(
          label: '链路详情',
          icon: Icons.timeline,
          primary: false,
          onPressed: t == null
              ? null
              : () => showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('HTTP / TLS 链路详情'),
                    content: SizedBox(
                      width: 680,
                      height: 440,
                      child: NetTextBlock(
                        _chain!.trace,
                        lineState: NetLog.line,
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('关闭'),
                      ),
                    ],
                  ),
                ),
        ),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _busy || (_batch.status == null && _requests.rows.isEmpty)
              ? null
              : () => setState(() {
                  _batch.clear();
                  _requests.rows.clear();
                  _timing = null;
                  _chain = null;
                  _error = null;
                }),
        ),
      ],
      child: NetSplit(
        initial: 0.42,
        minFirst: 56,
        minSecond: 140,
        first: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error != null) NetBanner('请求失败：$_error'),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final metric in httpMetrics(t, secure: _secure))
                    NetStat(
                      metric.label,
                      metric.value,
                      color: metric.label == '状态' && t?.statusLine != null
                          ? netStateColor(
                              context,
                              NetLog.http(t!.statusLine!) ?? NetState.idle,
                            )
                          : null,
                      timing: metric.timing,
                      help: metric.help,
                    ),
                ],
              ),
              if (cert != null) ...[
                const SizedBox(height: 10),
                NetPanel(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t!.certificateError ?? '证书已通过系统校验',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: t.certificateError == null
                              ? const Color(0xFF22A06B)
                              : scheme.error,
                        ),
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        '主题：${cert.subject}\n颁发者：${cert.issuer}\n'
                        '有效期：${cert.startValidity.toLocal()} 至 ${cert.endValidity.toLocal()}'
                        '（剩余 ${cert.endValidity.difference(DateTime.now()).inDays} 天）'
                        '${t.alpn == null ? '' : '\nALPN：${t.alpn}'}',
                        style: const TextStyle(fontSize: 12, height: 1.5),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        second: ProbeLogTable(_requests, title: 'HTTP 请求日志'),
      ),
    );
  }
}

class WhoisTool extends StatefulWidget {
  const WhoisTool({super.key, this.service = const RegistrationLookup()});
  final RegistrationLookup service;

  @override
  State<WhoisTool> createState() => _WhoisToolState();
}

class _WhoisToolState extends State<WhoisTool> {
  final _query = TextEditingController();
  bool _busy = false;
  String _output = '';
  NetStatus _status = const NetStatus.idle('未查询');

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    if (_busy) return;
    final input = requireInput(context, _query, '域名、网址或 IP');
    if (input == null) return;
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
      final result = await widget.service.lookup(query);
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
      ReportScope.read(context)?.record('Whois', record);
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
