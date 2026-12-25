import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/network_history.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/net_system.dart';
import '../http/tools_compare.dart';
import '../trace/req_trace.dart';
import 'network_lab.dart';

enum LabMode {
  http(
    '连接对比',
    '对同一网址连续发两次 HEAD，比较实际协议、连接复用和首字节耗时。每次请求单独计时。HTTPS 会另测 HTTP/2。可选静态代理，代理也会收到目标地址，不执行 PAC。',
  ),
  mtu('路径 MTU', '对指定 IPv4 目标发送禁止分片的 ICMP 包，检查 576 至 1500 B 的范围。超时不等于需要分片。'),
  traffic('流量监控', '按网卡字节计数差值计算速率。首轮建立基线，接口重新连接后重新计数。进程数据仅在系统提供时展示。'),
  wifi('Wi-Fi 质量', '连续记录系统提供的信号、信道与协商速率。可选填网关，同轮比较 Ping 与信号变化。Ping 超时仅用于参考主机。');

  const LabMode(this.title, this.help);
  final String title, help;
}

class NetworkLabTool extends StatefulWidget {
  const NetworkLabTool(this.mode, {super.key, this.onRunning});
  final LabMode mode;
  final ValueChanged<bool>? onRunning;
  @override
  State<NetworkLabTool> createState() => _LabState();
}

class _LabState extends State<NetworkLabTool> {
  final target = TextEditingController(), proxy = TextEditingController();
  late final interval = NetNumber.time(
    '间隔',
    widget.mode == LabMode.wifi ? '15' : '2',
    min: widget.mode == LabMode.wifi ? 5000 : 1000,
    max: 3600000,
  );
  late final timeout = switch (widget.mode) {
    LabMode.http => NetNumber.time(
      '请求超时',
      '10',
      max: 120000,
      timeoutKey: 'connection',
    ),
    LabMode.mtu => NetNumber.time('单次超时', '1.5', timeoutKey: 'mtu'),
    LabMode.wifi => NetNumber.time('Ping 超时', '1', timeoutKey: 'wifiPing'),
    LabMode.traffic => NetNumber.time('读取超时', '8', timeoutKey: 'traffic'),
  };
  final rows = <Observation>[];
  final totals = <String, (int, int)>{};
  List<Observation> current = [];
  String message = '', label = '';
  bool processes = false;
  NetProcesses? run;
  HistoryRun? session;
  Timer? timer;
  bool get ongoing =>
      widget.mode == LabMode.traffic || widget.mode == LabMode.wifi;
  @override
  void dispose() {
    run?.stop();
    timer?.cancel();
    target.dispose();
    proxy.dispose();
    interval.dispose();
    timeout.dispose();
    super.dispose();
  }

  Future<void> _system() async {
    final scheme = Uri.tryParse(target.text)?.scheme == 'http'
        ? 'http'
        : 'https';
    final info = await systemProxy(scheme: scheme);
    if (!mounted || run != null) return;
    final value = proxyAddress(info ?? '', scheme);
    if (value == null) {
      AppToast.show(context, '未找到可用的静态代理，支持手动输入代理 URL');
      return;
    }
    setState(() => proxy.text = value);
  }

  Future<Observation> _wifi(
    String host,
    NetProcesses proc,
    String? previous,
    Duration limit,
  ) async {
    final text = await NetSystem.wifiDetails(processes: proc);
    final metrics = wifiMetrics(text);
    final fields = <String, String>{};
    for (final line in const LineSplitter().convert(text)) {
      final m = RegExp(
        r'^\s*(SSID|BSSID|Band|频段|State|状态|Radio type|无线电类型|PHY Mode|Channel|信道)\s*[:：]\s*(.+)$',
        caseSensitive: false,
      ).firstMatch(line);
      if (m != null) fields[m[1]!] = m[2]!.trim();
    }
    final macName = RegExp(
      r'(?:Current Network Information|当前网络信息)[:：]\s*\n\s*([^\n]+)[:：]',
    ).firstMatch(text)?.group(1);
    if (macName != null) fields['SSID'] = macName;
    final identity = [
      fields['SSID'],
      fields['BSSID'],
      fields['状态'] ?? fields['State'],
    ].whereType<String>().join(' · ');
    if (identity.isNotEmpty) {
      fields['无线连接'] = identity;
      if (previous != null && previous != identity) {
        fields['事件'] = '无线连接变化 · $previous → $identity';
      }
    }
    final ping = host.isEmpty || proc.stopped
        ? null
        : await NetSystem.pingOnce(host, processes: proc, timeout: limit);
    if (ping != null) {
      fields['Ping'] = ping.commandFailed || ping.resolutionFailed
          ? '无法判断'
          : ping.ok
          ? '成功'
          : '失败';
      if (ping.ms != null) metrics['往返耗时 ms'] = ping.ms!;
    }
    final weak =
        (metrics['RSSI dBm'] ?? 0) < -75 || (metrics['信号 %'] ?? 100) < 40;
    final noSignal =
        !metrics.containsKey('RSSI dBm') && !metrics.containsKey('信号 %');
    final readFailed = text.startsWith('读取失败');
    final failed = readFailed || (ping != null && !ping.ok);
    if (failed) {
      fields['异常阶段'] = readFailed
          ? '无线信息读取'
          : ping?.resolutionFailed == true
          ? 'DNS'
          : ping?.commandFailed == true
          ? '本机命令'
          : 'ICMP';
    }
    return Observation(
      DateTime.now(),
      'Wi-Fi',
      readFailed
          ? '无线信息读取失败'
          : ping?.resolutionFailed == true
          ? '参考主机解析失败'
          : ping?.commandFailed == true
          ? '本机 Ping 执行失败'
          : failed
          ? '参考目标未响应'
          : noSignal
          ? '系统未提供信号指标'
          : weak
          ? '信号偏弱'
          : '已采样',
      metrics: metrics,
      facts: fields,
      detail: [if (ping != null) ping.line, text].join('\n'),
      failed: failed,
      warn: weak || noSignal,
    );
  }

  void _save(bool done) {
    if (rows.isEmpty) return;
    final summary = [
      label,
      message,
      for (final r in current) '${r.source}  ${r.status}  ${_summary(r)}',
    ].join('\n');
    ReportScope.read(context)?.record(
      widget.mode.title,
      summary,
      observations: () => rows,
      run: session,
      finished: done,
    );
  }

  void _stop() {
    timer?.cancel();
    run?.stop();
    if (!ongoing && rows.isEmpty) message = '已停止';
    _save(true);
    setState(() => run = null);
    widget.onRunning?.call(false);
  }

  void _start() {
    final text = target.text.trim();
    final mode = widget.mode;
    final delay = ongoing ? interval.read(context) : null;
    if (ongoing && delay == null) return;
    final usesTimeout = mode != LabMode.wifi || text.isNotEmpty;
    final ms = usesTimeout ? timeout.read(context) : 1000;
    if (ms == null) return;
    final limit = Duration(milliseconds: ms);
    Uri? uri;
    String? route;
    try {
      if (mode == LabMode.http) {
        uri = parseEndpoint(text);
        if (proxy.text.trim().isNotEmpty) {
          route = proxyAddress(proxy.text.trim(), uri.scheme);
          if (route == null) throw const FormatException('请使用不含凭据的静态代理 URL');
        }
      } else if (mode == LabMode.mtu ||
          mode == LabMode.wifi && text.isNotEmpty) {
        if (text.isEmpty ||
            text.startsWith('-') ||
            RegExp(r'[\s/]').hasMatch(text)) {
          throw const FormatException('请填写主机名或 IP');
        }
      }
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    final proc = NetProcesses();
    session = HistoryRun();
    final clock = Stopwatch()..start();
    Counters? previous;
    int? last;
    String? wifi;
    widget.onRunning?.call(true);
    setState(() {
      run = proc;
      label =
          '${mode.title} $text${usesTimeout ? ' · ${timeout.label} $ms ms' : ''}';
      message = '正在读取…';
      rows.clear();
      totals.clear();
      current = [];
    });
    Future<void> read() async {
      final batch = <Observation>[];
      String note = '';
      try {
        switch (mode) {
          case LabMode.http:
            batch.addAll(
              await compareConnections(
                uri!,
                proc,
                proxy: route,
                timeout: limit,
              ),
            );
            note = '已完成 · ${batch.length} 项';
          case LabMode.mtu:
            batch.addAll(await mtuCheck(text, proc, timeout: limit));
            note = batch.last.status;
          case LabMode.wifi:
            final snapshot = await _wifi(text, proc, wifi, limit);
            if (proc.stopped) return;
            wifi = snapshot.facts['无线连接'];
            batch.add(snapshot);
            note = snapshot.status;
          case LabMode.traffic:
            final data = await readCounters(proc, processes, timeout: limit);
            if (proc.stopped) return;
            final at = clock.elapsedMicroseconds;
            if (previous == null) {
              note = '已取得基线，等待下一次采样';
            } else {
              final seconds = (at - last!) / 1000000;
              final rates = trafficRates(
                previous!,
                data,
                seconds,
                totals: totals,
              );
              final sorted = rates.entries.toList()
                ..sort(
                  (a, b) => (b.value.$1 + b.value.$2).compareTo(
                    a.value.$1 + a.value.$2,
                  ),
                );
              int count = 0;
              for (final e in sorted) {
                if (e.key.startsWith('进程 · ') &&
                    (e.value == (0.0, 0.0) || count++ >= 15)) {
                  continue;
                }
                final sum = totals[e.key]!;
                batch.add(
                  Observation(
                    DateTime.now(),
                    e.key,
                    '已采样',
                    metrics: {
                      '接收 KiB/s': e.value.$1 / 1024,
                      '发送 KiB/s': e.value.$2 / 1024,
                    },
                    facts: {
                      '累计接收': '${number(sum.$1 / 1048576)} MiB',
                      '累计发送': '${number(sum.$2 / 1048576)} MiB',
                    },
                  ),
                );
              }
              note =
                  '${batch.length} 项 · 实际间隔 ${number(seconds)} 秒${processes && !data.keys.any((k) => k.startsWith("进程 · ")) ? " · 进程计数不可用" : ""}';
            }
            previous = data;
            last = at;
        }
      } catch (e) {
        if (!mounted || proc.stopped) return;
        note = '读取失败 · $e';
        batch.add(Observation(DateTime.now(), label, note, failed: true));
      }
      if (!mounted || proc.stopped) return;
      setState(() {
        message = note;
        current = batch;
        rows.addAll(batch);
        if (rows.length > 8000) rows.removeRange(0, rows.length - 8000);
      });
      if (delay == null) {
        _stop();
        return;
      }
      _save(false);
      timer = Timer(Duration(milliseconds: delay), read);
    }

    read();
  }

  String _summary(Observation r) => [
    for (final e in r.metrics.entries) '${e.key}  ${number(e.value)}',
    for (final e in r.facts.entries) '${e.key}  ${e.value}',
    if (r.detail.isNotEmpty && widget.mode == LabMode.http) r.detail,
  ].join('    ');
  @override
  Widget build(BuildContext context) {
    final mode = widget.mode;
    final busy = run != null;
    return NetToolFrame(
      title: mode.title,
      description: mode.help,
      selectableBody: false,
      minBodyHeight: 210,
      status: busy
          ? NetStatus.running(message)
          : NetStatus.idle(message.isEmpty ? '待检测' : message),
      controls: [
        if (mode != LabMode.traffic)
          NetField(
            controller: target,
            label: mode == LabMode.http
                ? '网址'
                : mode == LabMode.wifi
                ? '参考主机（可选）'
                : 'IPv4 或域名',
            enabled: !busy,
            width: 256,
            onSubmitted: (_) {
              if (!busy) _start();
            },
          ),
        if (mode == LabMode.http) ...[
          NetField(
            controller: proxy,
            label: '代理 URL（可选）',
            width: 212,
            enabled: !busy,
          ),
          NetButton(
            label: '读取系统代理',
            primary: false,
            onPressed: busy ? null : _system,
          ),
        ],
        if (ongoing) interval.field(enabled: !busy),
        timeout.field(enabled: !busy, width: 150),
        if (mode == LabMode.traffic && Platform.isMacOS)
          FilterChip(
            label: const Text('进程流量 Top 15'),
            selected: processes,
            onSelected: busy ? null : (v) => setState(() => processes = v),
          ),
        NetButton(
          label: busy
              ? '停止'
              : ongoing
              ? '开始监测'
              : '开始检测',
          icon: busy ? Icons.stop : Icons.play_arrow,
          onPressed: busy ? _stop : _start,
        ),
        if (rows.isNotEmpty) AnalysisButton(() => rows),
      ],
      child: ListView(
        children: [
          if (mode == LabMode.traffic && Platform.isWindows)
            const Text('当前按网卡统计。进程连接与地址请查看「进程连接」。'),
          if (current.isEmpty) Text(message.isEmpty ? mode.help : message),
          for (final r in current)
            ListTile(
              leading: Icon(
                r.failed ? Icons.error_outline : Icons.timeline,
                color: netStateColor(
                  context,
                  r.failed
                      ? NetState.error
                      : r.warn
                      ? NetState.warn
                      : NetState.ok,
                ),
              ),
              title: Text('${r.source} · ${r.status}'),
              subtitle: Text(_summary(r)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => showAnalysis(
                context,
                rows.where((v) => v.source == r.source).toList(),
              ),
            ),
          if (mode == LabMode.wifi && current.isNotEmpty)
            SelectableText(current.last.detail),
        ],
      ),
    );
  }
}
