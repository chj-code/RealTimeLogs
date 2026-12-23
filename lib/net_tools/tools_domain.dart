import 'package:flutter/material.dart';

import '../ui/app_toast.dart';
import 'diagnostic_report.dart';
import 'domain_lookup.dart';
import 'net_ui.dart';
import 'probe_batch.dart';
import 'probe_log.dart';

class DomainTool extends StatefulWidget {
  const DomainTool({super.key, this.resolve = resolveDomain});
  final DomainResolver resolve;
  @override
  State<DomainTool> createState() => _DomainToolState();
}

class _DomainToolState extends State<DomainTool> {
  static const _title = '域名查 IP';
  final _input = TextEditingController();
  final _servers = TextEditingController();
  final _batch = ProbeBatch('5');
  final _all = <String, Set<String>>{};
  String _host = '';
  final _rounds = <String>[];

  @override
  void dispose() {
    _input.dispose();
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
        }
        current = DomainRound(servers);
      },
      check: (attempt, timeout) async {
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
        final text = [
          '$host · 第 $round/$total 次 · ${probeStamp(_batch.startedAt)}',
          status.text,
          '本轮并行查询 ${logMs(_batch.elapsedMs)} · 超时 ${_batch.timeout.parsed} ms',
          for (final source in current.pending) '未完成 · ${source.label}',
          for (final row in current.timings.entries)
            '${current.errors.containsKey(row.key)
                ? "失败"
                : current.empty.contains(row.key)
                ? "无地址"
                : "成功"} · ${row.key} · ${logMs(row.value)} · ${current.errors[row.key] ?? current.records[row.key]?.join(", ") ?? "—"}',
        ].join('\n');
        _rounds.insert(0, text);
        ReportScope.read(context)?.history?.save(_title, text);
      },
    );
    if (mounted && started) {
      ReportScope.read(context)?.record(_title, _report, archive: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _batch.busy;
    return NetToolFrame(
      title: _title,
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
