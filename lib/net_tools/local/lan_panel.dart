import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';
import '../history/trend_dialog.dart';
import 'lan_diagnostics.dart';

Future<List<LanPeer>?> editLanPeers(BuildContext context, List<LanPeer> peers) {
  var text = peers.map((p) => '${p.label} ${p.ip}').join('\n');
  String? error;
  return showDialog<List<LanPeer>>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) => AlertDialog(
        title: const Text('参考设备'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '默认网关会自动加入。可另填最多 6 台平时能响应 Ping 的设备，每行一个 IP，别名可省略。清空后只对照默认网关。',
                ),
                const SizedBox(height: 14),
                TextFormField(
                  initialValue: text,
                  autofocus: true,
                  minLines: 4,
                  maxLines: 7,
                  decoration: InputDecoration(
                    labelText: '别名和 IP',
                    alignLabelWithHint: true,
                    hintText: '办公室 AP 192.168.1.2\n打印机 192.168.1.20',
                    errorText: error,
                    errorMaxLines: 2,
                  ),
                  onChanged: (value) => text = value,
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(78, 36)),
            onPressed: () {
              try {
                Navigator.pop(ctx, LanPeer.parse(text));
              } on FormatException catch (e) {
                update(() => error = e.message);
              }
            },
            child: const Text('确定'),
          ),
        ],
      ),
    ),
  );
}

class LanPanel extends StatelessWidget {
  const LanPanel(this.session, {super.key});
  final LanSession session;

  void _snapshots(BuildContext context) {
    final text = session.snapshots.join('\n\n');
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('故障快照'),
        content: SizedBox(
          width: 600,
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: const TextStyle(fontSize: 13, height: 1.6),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => copyText(ctx, text),
            child: const Text('复制快照'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return NetPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '内网诊断 · 第 ${session.rounds} 轮',
                style: theme.textTheme.titleSmall,
              ),
              NetButton(
                label: '对比趋势',
                icon: Icons.show_chart,
                primary: false,
                onPressed: session.nodes.isEmpty
                    ? null
                    : () => showTrends(
                        context,
                        '内网延迟对比',
                        session.log.trends(),
                        initialMetric: '往返耗时',
                      ),
              ),
              NetButton(
                label: '故障快照 ${session.snapshots.length}',
                icon: Icons.history,
                primary: false,
                onPressed: session.snapshots.isEmpty
                    ? null
                    : () => _snapshots(context),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            session.diagnosis,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: session.abnormal
                  ? netStateColor(context, NetState.warn)
                  : theme.colorScheme.onSurface,
            ),
          ),
          if (session.network case final network?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(network.summary, style: theme.textTheme.bodySmall),
            ),
          for (final node in session.nodes) _node(context, node),
        ],
      ),
    );
  }

  Widget _node(BuildContext context, LanNode node) {
    final stats = node.latency;
    final state = node.unavailable
        ? NetState.warn
        : node.misses >= session.threshold
        ? NetState.error
        : node.misses > 0 || node.slow >= 3
        ? NetState.warn
        : NetState.ok;
    final color = netStateColor(context, state);
    final identity = Text(
      '${node.label}  ·  ${node.address}',
      style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
    );
    final values = Wrap(
      spacing: 14,
      runSpacing: 4,
      children: [
        Text(node.status, style: TextStyle(color: color, fontSize: 12.5)),
        Text('最近 ${fmtMs(stats.last)}'),
        Text('平均 ${fmtMs(stats.avg)}'),
        Text(
          '未响应 ${stats.lost}/${stats.sent}（${stats.lossPercent.toStringAsFixed(1)}%）',
        ),
      ],
    );
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 7),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
      ),
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontSize: 12),
        child: LayoutBuilder(
          builder: (_, box) => box.maxWidth < 680
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [identity, const SizedBox(height: 4), values],
                )
              : Row(
                  children: [
                    Expanded(flex: 2, child: identity),
                    const SizedBox(width: 12),
                    Expanded(flex: 3, child: values),
                  ],
                ),
        ),
      ),
    );
  }
}
