import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/app_support_paths.dart';
import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/network_history.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/trend_data.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/net_system.dart';
import 'health_engine.dart';

class HealthTool extends StatefulWidget {
  const HealthTool({super.key, this.onRunning});
  final ValueChanged<bool>? onRunning;
  @override
  State<HealthTool> createState() => _HealthToolState();
}

class _HealthToolState extends State<HealthTool> {
  final input = TextEditingController();
  final interval = NetNumber.time('间隔', '10', min: 1000, max: 3600000);
  final timeout = NetNumber.time('超时', '5', timeoutKey: 'health');
  final threshold = NetNumber('告警次数', '3', 1, 100, const [
    '1',
    '2',
    '3',
    '5',
    '10',
  ]);
  final plans = <String, Map>{};
  final file = AppSupportPaths.file('health_plans.json');
  bool dual = true, notify = false, saving = false, loaded = false;
  String local = '', notice = '', plan = '';
  HealthRun? run;
  Timer? timer;
  HistoryRun? session;
  HealthLedger ledger = HealthLedger(3);
  List<Observation> latest = [];
  DateTime? lastNotice;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final initialTimeout = timeout.text;
    try {
      if (await file.exists()) {
        final data = jsonDecode(await file.readAsString()) as Map;
        if (!mounted) return;
        final raw = data['plans'];
        if (raw is! Map) throw const FormatException('未找到有效方案');
        for (final e in raw.entries) {
          final item = e.value;
          if (item is Map &&
              [
                'input',
                'interval',
                'timeout',
                'threshold',
              ].every((field) => item[field] is String)) {
            plans[e.key as String] = item;
          } else {
            notice = '部分监测方案无效，已跳过';
          }
        }
        final key = data['last'];
        if (key is String &&
            plans.containsKey(key) &&
            input.text.isEmpty &&
            interval.text == '10' &&
            timeout.text == initialTimeout &&
            threshold.text == '3' &&
            dual &&
            !notify &&
            run == null) {
          _apply(key);
        }
      }
      loaded = true;
    } catch (e) {
      notice = '读取监测方案失败 · $e';
    }
    if (mounted) setState(() {});
  }

  void _apply(String key) {
    final p = plans[key]!;
    plan = key;
    input.text = p['input'];
    interval.text = p['interval'];
    timeout.text = p['timeout'];
    threshold.text = p['threshold'];
    dual = p['dual'] == true;
    notify = p['notify'] == true;
  }

  Future<void> _save() async {
    if (!_valid()) return;
    String name = plan;
    final key = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('保存监测方案'),
        content: SizedBox(
          width: 360,
          child: TextFormField(
            initialValue: plan,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '方案名称',
              helperText: '同名覆盖，地址和设置保存在本机',
            ),
            onChanged: (v) => name = v.trim(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, name),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (!mounted || key == null || key.isEmpty) return;
    setState(() => saving = true);
    try {
      final next = {
        ...plans,
        key: {
          'input': input.text,
          'interval': interval.text,
          'timeout': timeout.text,
          'threshold': threshold.text,
          'dual': dual,
          'notify': notify,
        },
      };
      await file.parent.create(recursive: true);
      final tmp = File(
        '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      await tmp.writeAsString(
        jsonEncode({'last': key, 'plans': next}),
        flush: true,
      );
      await tmp.rename(file.path);
      plans.addAll(next);
      plan = key;
      if (mounted) AppToast.show(context, '已保存 $key');
    } catch (e) {
      if (mounted) AppToast.show(context, '保存失败 · $e');
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  bool _valid({bool once = false}) {
    try {
      parseTargets(input.text);
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return false;
    }
    return timeout.read(context) != null &&
        (once ||
            (interval.read(context) != null &&
                threshold.read(context) != null));
  }

  Future<void> _notify() async {
    final now = DateTime.now();
    if (lastNotice != null && now.difference(lastNotice!).inSeconds < 60) {
      return;
    }
    lastNotice = now;
    try {
      final p = Platform.isMacOS
          ? await NetSystem.run('/usr/bin/osascript', [
              '-e',
              'display notification "监测目标状态发生变化，请查看告警记录" with title "调试工具"',
            ])
          : await NetSystem.run('powershell.exe', [
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              r'''Add-Type -AssemblyName System.Windows.Forms; Add-Type -AssemblyName System.Drawing; $n=New-Object System.Windows.Forms.NotifyIcon; $n.Icon=[System.Drawing.SystemIcons]::Information; $n.Visible=$true; $n.ShowBalloonTip(4000,'调试工具','监测目标状态发生变化，请查看告警记录','Info'); Start-Sleep -Seconds 5; $n.Dispose()''',
            ]);
      if (p.exitCode != 0) throw StateError('系统通知不可用');
    } catch (_) {
      if (mounted) setState(() => notice = '系统通知不可用，告警已记录在面板中');
    }
  }

  void _record(bool finished) {
    final book = ReportScope.read(context);
    if (ledger.rows.isEmpty || book == null) return;
    book.record(
      '网络体检',
      '$local\n${ledger.report}',
      run: session,
      finished: finished,
      observations: () => ledger.rows,
    );
  }

  void _start(bool once) {
    if (!_valid(once: once) || run != null) return;
    final targets = parseTargets(input.text);
    final gap = once ? Duration.zero : Duration(milliseconds: interval.parsed!);
    final limit = Duration(milliseconds: timeout.parsed!);
    final active = HealthRun();
    final current = HealthLedger(threshold.parsed ?? 3);
    session = HistoryRun();
    widget.onRunning?.call(true);
    setState(() {
      local = '';
      run = active;
      ledger = current;
      latest = [];
      notice = '';
    });
    DateTime? due;
    final checkpoint = Stopwatch()..start();
    Future<void> tick() async {
      if (active.stopped) return;
      final now = DateTime.now();
      final previous = due;
      final resumed =
          previous != null && now.difference(previous).inSeconds > 10;
      try {
        if (resumed) current.gap();
        final first = current.rounds == 0;
        final contextInfo = first || resumed || current.rounds % 10 == 0
            ? active.local().timeout(
                const Duration(seconds: 6),
                onTimeout: () => '本机信息读取超时',
              )
            : Future.value(local);
        final results = await active.check(targets, limit, dual: dual);
        final info = await contextInfo;
        if (!mounted || active.stopped) return;
        final before = current.alerts.lastOrNull;
        setState(() {
          latest = results;
          local = info;
          current.add(results);
        });
        if (!once && before != current.alerts.lastOrNull && notify) {
          unawaited(_notify());
        }
        if (once) {
          _stop();
          return;
        }
        if (first ||
            before != current.alerts.lastOrNull ||
            checkpoint.elapsed.inSeconds >= 30) {
          checkpoint.reset();
          _record(false);
        }
        due = DateTime.now().add(gap);
        timer = Timer(gap, tick);
      } catch (e) {
        if (!mounted || active.stopped) return;
        notice = '检测中断 · $e';
        _stop();
      }
    }

    tick();
  }

  void _stop() {
    timer?.cancel();
    run?.stop();
    _record(true);
    setState(() => run = null);
    widget.onRunning?.call(false);
  }

  @override
  void dispose() {
    timer?.cancel();
    run?.stop();
    for (final c in [input, interval, timeout, threshold]) {
      c.dispose();
    }
    super.dispose();
  }

  int bucket = 1;
  Widget _heat() {
    final buckets = <DateTime, List<Observation>>{};
    for (final r in ledger.rows) {
      final t = r.at;
      (buckets[DateTime(
                t.year,
                t.month,
                t.day,
                bucket == 1440 ? 0 : t.hour,
                bucket == 1 ? t.minute : 0,
              )] ??=
              [])
          .add(r);
    }
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: [
        for (final e
            in buckets.entries.toList().reversed.take(120).toList().reversed)
          Tooltip(
            message:
                '${trendStamp(e.key).substring(0, 16)} · 样本可用率 ${number(100 * e.value.where((r) => !r.failed).length / e.value.length)}% · 失败 ${e.value.where((r) => r.failed).length}/${e.value.length}',
            child: InkWell(
              onTap: () => showAnalysis(context, e.value),
              child: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(3),
                  color: netStateColor(
                    context,
                    e.value.every((r) => r.failed)
                        ? NetState.error
                        : e.value.any((r) => r.failed)
                        ? NetState.warn
                        : NetState.ok,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final busy = run != null;
    return NetToolFrame(
      title: '网络体检',
      description:
          '每行一个目标，域名默认 HTTPS。HTTP 用 HEAD 检查首个响应，HTTP 和 TCP 双栈各取首个地址。ws:// 和 wss:// 仅验证握手。间隔从本轮结束计起，系统通知最多每分钟一次。',
      selectableBody: false,
      minBodyHeight: 290,
      status: busy
          ? NetStatus.running('检测中 · ${ledger.rounds} 轮')
          : ledger.rows.isEmpty
          ? const NetStatus.idle('待检测')
          : NetStatus.idle('已结束 · ${ledger.rounds} 轮'),
      controls: [
        interval.field(enabled: !busy),
        timeout.field(enabled: !busy),
        threshold.field(enabled: !busy),
        FilterChip(
          label: const Text('双栈对比'),
          selected: dual,
          onSelected: busy ? null : (v) => setState(() => dual = v),
        ),
        FilterChip(
          label: const Text('系统通知'),
          selected: notify,
          onSelected: busy ? null : (v) => setState(() => notify = v),
        ),
        if (!busy)
          NetButton(
            label: '一键体检',
            icon: Icons.health_and_safety_outlined,
            onPressed: () => _start(true),
          ),
        NetButton(
          label: busy ? '停止' : '持续监测',
          icon: busy ? Icons.stop : Icons.monitor_heart_outlined,
          onPressed: busy ? _stop : () => _start(false),
        ),
        NetButton(
          label: '保存方案',
          primary: false,
          onPressed: busy || saving || !loaded ? null : _save,
        ),
        if (plans.isNotEmpty)
          PopupMenuButton<String>(
            enabled: !busy && !saving,
            onSelected: (v) => setState(() => _apply(v)),
            itemBuilder: (_) => [
              for (final name in plans.keys)
                PopupMenuItem(value: name, child: Text(name)),
            ],
            child: Text(plan.isEmpty ? '选择方案 ▾' : '$plan ▾'),
          ),
        if (ledger.rows.isNotEmpty) AnalysisButton(() => ledger.rows),
      ],
      child: ListView(
        padding: const EdgeInsets.only(top: 8),
        children: [
          TextField(
            controller: input,
            enabled: !busy,
            minLines: 2,
            maxLines: 5,
            decoration: const InputDecoration(
              labelText: '网址、主机或服务',
              hintText:
                  'https://example.com/health\nping://192.168.1.1\ntcp://localhost:8080',
              border: OutlineInputBorder(),
            ),
          ),
          if (notice.isNotEmpty)
            Text(
              notice,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (latest.isNotEmpty) ...[
            const SizedBox(height: 10),
            SelectableText(ledger.conclusion),
            for (final row in latest)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  row.failed ? Icons.error_outline : Icons.check_circle_outline,
                  color: netStateColor(
                    context,
                    row.failed ? NetState.error : NetState.ok,
                  ),
                ),
                title: Text(row.source),
                subtitle: Text(
                  '${row.facts["目标 IP"] ?? (row.source.startsWith("ws") ? "系统选址" : "未解析")} · ${row.status}  ${row.metrics.entries.map((e) => "${e.key} ${number(e.value)}").join(" · ")}',
                ),
                onTap: () => showAnalysis(
                  context,
                  ledger.rows.where((r) => r.source == row.source).toList(),
                ),
              ),
            const Divider(),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                NetDropdown<int>(
                  label: '可用率热力图',
                  value: bucket,
                  items: const {1: '按分钟', 60: '按小时', 1440: '按天'},
                  onChanged: (v) => setState(() => bucket = v),
                ),
                const Text('最近 120 个有采样的时段，悬停查看比例，点击查看明细'),
              ],
            ),
            const SizedBox(height: 10),
            _heat(),
            ExpansionTile(
              title: Text('告警与恢复 · ${ledger.alerts.length}'),
              children: [SelectableText(ledger.alerts.reversed.join('\n'))],
            ),
            ExpansionTile(
              title: const Text('本机网络与代理'),
              children: [SelectableText(local)],
            ),
          ],
        ],
      ),
    );
  }
}
