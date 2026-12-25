import 'dart:io';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/trend_data.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/probe_batch.dart';
import '../logs/probe_log.dart';
import 'domain_lookup.dart';

class DomainTool extends StatefulWidget {
  final TextEditingController? target;
  const DomainTool({super.key, this.target, this.resolve});
  final DomainResolver? resolve;
  @override
  State<DomainTool> createState() => _DomainToolState();
}

class _DomainToolState extends State<DomainTool> {
  static const _title = '域名查 IP';
  late final _input = widget.target ?? TextEditingController();
  final _servers = TextEditingController();
  final _batch = ProbeBatch('5', timeoutKey: 'domain');
  final _all = <String, Set<String>>{};
  String _host = '';
  final _rounds = <String>[];
  final _data = <Observation>[];

  @override
  void dispose() {
    if (widget.target == null) _input.dispose();
    _servers.dispose();
    _batch.dispose();
    super.dispose();
  }

  void _addServer(String ip) {
    try {
      _servers.text = domainServers('${_servers.text},$ip').join(', ');
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
    }
  }

  String _summary(Map<String, Set<String>> rows) {
    final v6 = rows.keys.where((ip) => ip.contains(':')).length;
    return '共 ${rows.length} 个 IP · IPv4 ${rows.length - v6} · IPv6 $v6';
  }

  String _addresses(Map<String, Set<String>> rows) => [
    for (final v6 in [false, true])
      for (final row in rows.entries)
        if (row.key.contains(':') == v6)
          '${v6 ? "IPv6" : "IPv4"}   ${row.key}    ${row.value.join("、")}',
  ].join('\n');

  String get _report => [
    '$_host · ${_summary(_all)}',
    if (_all.isNotEmpty) _addresses(_all),
    ..._rounds,
  ].join('\n\n');

  Future<String?> _hosts(String host) async {
    try {
      final file = File(
        Platform.isWindows
            ? '${Platform.environment["SystemRoot"] ?? r"C:\Windows"}\\System32\\drivers\\etc\\hosts'
            : '/etc/hosts',
      );
      if (await file.length() > 4 * 1024 * 1024) return 'hosts 文件较大，已跳过检查';
      final hits = <String>{};
      for (final line in await file.readAsLines()) {
        final fields = line
            .split('#')
            .first
            .trim()
            .toLowerCase()
            .split(RegExp(r'\s+'));
        if (fields.skip(1).contains(host.toLowerCase()) &&
            InternetAddress.tryParse(fields.first) != null) {
          hits.add(fields.first);
        }
      }
      return hits.isEmpty
          ? null
          : 'hosts 包含 $host → ${hits.join(", ")}，系统解析可能受本机配置影响';
    } catch (_) {
      return '无法核对本机 hosts 文件';
    }
  }

  Future<void> _query() async {
    if (_batch.busy) return;
    final String host;
    final List<String> servers;
    try {
      host = domainHost(_input.text);
      servers = domainServers(_servers.text);
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    late DomainRound current;
    String? hosts;
    var started = false;

    await _batch.start(
      context,
      refresh: () => setState(() {}),
      reset: () {
        if (!started) {
          started = true;
          _all.clear();
          _host = host;
          _rounds.clear();
          _data.clear();
        }
        current = DomainRound(servers);
      },
      check: (attempt, timeout) async {
        if (_rounds.isEmpty && widget.resolve == null) {
          hosts = await _hosts(host);
          if (!attempt.active) throw StateError('已停止');
        }
        await current.run(host, timeout, attempt, widget.resolve);
        final summary = _summary(current.addresses);
        if (current.errors.isNotEmpty) {
          if (current.addresses.isNotEmpty) {
            return NetStatus.warn('部分查询失败 · $summary');
          }
          return NetStatus.error('查询失败 · ${current.errors.values.first}');
        }
        return current.addresses.isEmpty
            ? const NetStatus.warn('没有查到 IP 地址')
            : NetStatus.ok('成功 · $summary');
      },
      onError: (_) {}, // 超时和手动停止同样由 onResult 归档已收到的结果。
      onResult: (round, total, status) {
        for (final row in current.addresses.entries) {
          (_all[row.key] ??= {}).addAll(row.value);
        }
        final sets = <String, Set<String>>{};
        for (final e in current.records.entries) {
          if (!current.errors.containsKey(e.key)) {
            (sets[e.key.split(' · ').first] ??= {}).addAll(e.value);
          }
        }
        final text = [
          '$host · 第 $round/$total 次 · ${probeStamp(_batch.startedAt)}',
          status.text,
          ?hosts,
          if (sets.length > 1) ...[
            if (current.errors.isNotEmpty || current.pending.isNotEmpty)
              '部分来源未完成，仅列出已收到的地址'
            else if (sets.values.every(
              (ips) =>
                  ips.length == sets.values.first.length &&
                  ips.containsAll(sets.values.first),
            ))
              '各来源地址一致'
            else
              '不同来源返回的地址有差异，可能与调度、缓存或本机 hosts 有关',
            for (final e in sets.entries)
              '${e.key}    ${e.value.isEmpty ? "无地址" : e.value.join(", ")}',
          ],
          '本轮并行查询 ${logMs(_batch.elapsedMs)} · 超时 ${_batch.timeout.parsed} ms',
          for (final source in current.pending) ...[
            '未完成 · ${source.label}',
            for (final step in current.steps[source.label] ?? const <String>[])
              '    $step',
          ],
          for (final row in current.timings.entries) ...[
            '${current.errors.containsKey(row.key)
                ? "失败"
                : current.empty.contains(row.key)
                ? "无地址"
                : "成功"} · ${row.key} · ${logMs(row.value)} · ${current.errors[row.key] ?? current.records[row.key]?.join(", ") ?? "—"}',
            for (final step in current.steps[row.key] ?? const <String>[])
              '    $step',
          ],
        ].join('\n');
        _rounds.insert(0, text);
        final offset = _data.length;
        final points = <TrendPoint>[];
        for (final key in {
          ...current.timings.keys,
          ...current.pending.map((e) => e.label),
        }) {
          final ms = current.timings[key];
          final error = current.errors[key];
          final ips = current.records[key]?.toList() ?? <String>[];
          ips.sort();
          final label =
              error ??
              (ms == null
                  ? '未完成'
                  : ips.isEmpty
                  ? '无地址'
                  : '成功');
          final source = '$host · $key';
          final failed = error != null || ms == null;
          points.add(
            TrendPoint(
              _batch.startedAt,
              source,
              {'查询耗时': TimingValue(TimingKind.dns, ms)},
              status: label,
              failed: failed,
            ),
          );
          _data.add(
            Observation(
              _batch.startedAt,
              source,
              label,
              failed: failed,
              warn: !failed && ips.isEmpty,
              metrics: {'查询耗时 ms': ?ms},
              facts: {'轮次': '$round', if (!failed) '地址集': ips.join('\n')},
              detail: (current.steps[key] ?? const <String>[]).join('\n'),
            ),
          );
        }
        ReportScope.read(context)?.history?.save(
          _title,
          text,
          trends: () => points,
          observations: () => _data.sublist(offset),
        );
      },
    );
    if (mounted && started) {
      ReportScope.read(
        context,
      )?.record(_title, _report, archive: false, observations: () => _data);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _batch.busy;
    return NetToolFrame(
      title: _title,
      modeBusy: busy,
      description:
          '输入域名或网址，汇总本机系统和所填 DNS 服务器返回的 IPv4、IPv6 地址。多次查询自动去重。CDN 可能随地区和时间返回不同结果，仅显示本次查到的地址。',
      status: _batch.status ?? const NetStatus.idle('未查询'),
      controls: [
        NetField(
          controller: _input,
          label: '域名或网址',
          hint: 'www.example.com',
          width: 230,
          enabled: !busy,
          onSubmitted: (_) => _query(),
        ),
        NetField(
          controller: _servers,
          label: '额外 DNS（可选，逗号分隔）',
          hint: '留空仅用本机系统',
          width: 230,
          enabled: !busy,
          onSubmitted: (_) => _query(),
        ),
        PopupMenuButton<String>(
          enabled: !busy,
          tooltip: '添加常用 DNS 服务器',
          icon: const Icon(Icons.add_circle_outline, size: 19),
          onSelected: _addServer,
          itemBuilder: (_) => [
            for (final entry in publicDnsServers.entries)
              PopupMenuItem(
                value: entry.key,
                child: Text('${entry.value} · ${entry.key}'),
              ),
          ],
        ),
        ..._batch.controls,
        if (_data.isNotEmpty) AnalysisButton(() => _data),
        NetButton(
          label: busy ? '停止' : '查询 IP',
          icon: busy ? Icons.stop : Icons.search,
          onPressed: busy ? () => setState(_batch.stop) : _query,
        ),
        NetButton(
          label: '仅复制 IP',
          primary: false,
          icon: Icons.copy,
          onPressed: _all.isEmpty
              ? null
              : () => copyText(context, _all.keys.join('\n')),
        ),
      ],
      child: NetTextBlock(
        _host.isEmpty ? '' : _report,
        lineState: NetLog.line,
        placeholder: '查询后显示 IP 地址及其来源',
      ),
    );
  }
}
