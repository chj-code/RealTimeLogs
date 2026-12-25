import 'dart:convert';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';

class TopicTraffic {
  int received = 0, sent = 0, rxBytes = 0, txBytes = 0, recent = 0;
  int get count => received + sent;
  int get bytes => rxBytes + txBytes;
  String get rate => (recent / 60).toStringAsFixed(3);
  void add(bool outgoing, int size, bool inWindow) {
    if (outgoing) {
      sent++;
      txBytes += size;
    } else {
      received++;
      rxBytes += size;
    }
    if (inWindow) recent++;
  }
}

class TrafficSnapshot {
  TrafficSnapshot(this.time);
  final DateTime time;
  final byTopic = <String, TopicTraffic>{};
  final total = TopicTraffic();
  void add(String topic, DateTime timestamp, bool outgoing, int bytes) {
    final age = time.difference(timestamp);
    final recent = !age.isNegative && age < const Duration(seconds: 60);
    total.add(outgoing, bytes, recent);
    (byTopic[topic] ??= TopicTraffic()).add(outgoing, bytes, recent);
  }

  List<MapEntry<String, TopicTraffic>> get sorted =>
      byTopic.entries.toList()
        ..sort((a, b) => b.value.count.compareTo(a.value.count));
  String get report => [
    '统计时间 ${time.toLocal().toIso8601String()} · 当前筛选结果 · 载荷字节数',
    '收 ${total.received} 条 / ${total.rxBytes} B · 发 ${total.sent} 条 / ${total.txBytes} B · 最近 60 秒 ${total.rate} 条/秒',
    '主题  |  收  |  发  |  总载荷 B  |  最近 60 秒 条/秒',
    for (final e in sorted)
      '${e.key}  |  ${e.value.received}  |  ${e.value.sent}  |  ${e.value.bytes}  |  ${e.value.rate}',
  ].join('\n');
}

Future<void> showTraffic(BuildContext context, TrafficSnapshot data) {
  final rows = data.sorted;
  final total = data.total;
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('MQTT 消息分析'),
      content: SizedBox(
        width: 700,
        height: 490,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '按打开时的筛选结果统计，最多保留 5,000 条记录。流量仅计载荷，频率按保留记录中最近 60 秒的条数计算。',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                NetStat('接收', '${total.received} 条 · ${total.rxBytes} B'),
                NetStat('发送', '${total.sent} 条 · ${total.txBytes} B'),
                NetStat('最近 60 秒', '${total.rate} 条/秒'),
                NetStat('主题', '${rows.length}'),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: ListView.separated(
                itemCount: rows.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final e = rows[i], v = e.value;
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: SelectableText(
                      e.key,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    subtitle: Text(
                      '收 ${v.received} · 发 ${v.sent} · ${v.bytes} B · ${v.rate} 条/秒',
                    ),
                    trailing: Text(
                      '${(v.count * 100 / total.count).toStringAsFixed(1)}%',
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => copyText(ctx, data.report),
          child: const Text('复制统计'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('完成'),
        ),
      ],
    ),
  );
}

void showMessageJson(BuildContext context, List<int> bytes) {
  try {
    final value = jsonDecode(utf8.decode(bytes));
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('JSON 结构'),
        content: SizedBox(
          width: 640,
          height: 450,
          child: JsonBranch(label: '根节点', value: value),
        ),
        actions: [
          TextButton(
            onPressed: () => copyText(
              ctx,
              const JsonEncoder.withIndent('  ').convert(value),
            ),
            child: const Text('复制 JSON'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  } on FormatException {
    AppToast.show(context, '这条消息不是有效的 UTF-8 JSON');
  }
}

/// 只为当前展开的层级生成行，长数组交给 ListView 惰性构建。
class JsonBranch extends StatefulWidget {
  const JsonBranch({super.key, required this.label, required this.value});
  final String label;
  final Object? value;
  @override
  State<JsonBranch> createState() => _JsonBranchState();
}

class _JsonBranchState extends State<JsonBranch> {
  late final _root = _Node(widget.label, widget.value, 0)..open = true;
  @override
  Widget build(BuildContext context) {
    final rows = _root.visible.toList();
    return ListView.builder(
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final node = rows[i];
        final value = node.value;
        final indent = (node.depth * 16.0).clamp(0.0, 128.0);
        final size = switch (value) {
          Map m => '对象 · ${m.length}',
          List l => '数组 · ${l.length}',
          _ => null,
        };
        return Padding(
          padding: EdgeInsets.only(left: indent),
          child: size == null
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(24, 6, 0, 6),
                  child: SelectableText(
                    '${node.label}  =  ${jsonEncode(value)}',
                  ),
                )
              : InkWell(
                  onTap: () => setState(() => node.open = !node.open),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        Icon(
                          node.open ? Icons.expand_more : Icons.chevron_right,
                        ),
                        Expanded(
                          child: Text(
                            node.label,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                        Text(
                          size,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        );
      },
    );
  }
}

class _Node {
  _Node(this.label, this.value, this.depth);
  final String label;
  final Object? value;
  final int depth;
  bool open = false;
  late final List<_Node> children = switch (value) {
    Map m => [
      for (final e in m.entries) _Node(e.key.toString(), e.value, depth + 1),
    ],
    List l => [for (final (i, v) in l.indexed) _Node('[$i]', v, depth + 1)],
    _ => [],
  };
  Iterable<_Node> get visible sync* {
    yield this;
    if (open) {
      for (final child in children) {
        yield* child.visible;
      }
    }
  }
}
