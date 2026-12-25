import 'dart:io';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';
import '../../shared/diagnostics/ui/timeout_defaults.dart';
import '../core/net_system.dart';

class RouteProbeSettings extends StatelessWidget {
  const RouteProbeSettings({
    super.key,
    required this.options,
    this.timeoutKey,
    required this.onChanged,
  });
  final String? timeoutKey;
  static RouteProbeOptions initial(String key) {
    final value = TimeoutDefaults.local.read(key);
    if (value == null ||
        value < 100 ||
        value > 10000 ||
        (!Platform.isWindows && value % 1000 != 0)) {
      return const RouteProbeOptions();
    }
    return RouteProbeOptions(timeoutMs: value);
  }

  final RouteProbeOptions options;
  final ValueChanged<RouteProbeOptions>? onChanged;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: options.label,
    child: NetButton(
      label: '探测设置',
      icon: Icons.tune,
      primary: false,
      onPressed: onChanged == null
          ? null
          : () async {
              final value = await showDialog<RouteProbeOptions>(
                context: context,
                builder: (_) => _SettingsDialog(options, timeoutKey),
              );
              if (context.mounted && value != null) onChanged?.call(value);
            },
    ),
  );
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog(this.options, this.timeoutKey);
  final String? timeoutKey;
  final RouteProbeOptions options;
  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  late final _count = NetNumber(
    '每跳探测次数',
    '${widget.options.count}',
    1,
    5,
    const ['1', '2', '3', '4', '5'],
  );
  late final _timeout = Platform.isWindows
      ? NetNumber.time(
          '单次超时',
          '1',
          timeoutKey: widget.timeoutKey,
          min: 100,
          max: 10000,
        )
      : NetNumber('单次超时（秒）', '1', 1, 10, const [
          '1',
          '2',
          '3',
          '5',
          '10',
        ], timeoutKey: widget.timeoutKey);
  @override
  void initState() {
    super.initState();
    _timeout.text = netSeconds(widget.options.timeoutMs);
  }

  @override
  void dispose() {
    _count.dispose();
    _timeout.dispose();
    super.dispose();
  }

  void _apply() {
    final count = Platform.isWindows ? 3 : _count.read(context);
    if (count == null) return;
    final timeout = _timeout.read(context);
    if (timeout == null) return;
    Navigator.pop(
      context,
      RouteProbeOptions(
        count: count,
        timeoutMs: Platform.isWindows ? timeout : timeout * 1000,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('节点探测设置'),
    content: SizedBox(
      width: 416,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('同一跳的多次探测会合并到一行。星号表示当次未收到回复，后续跳仍可能响应。'),
            const SizedBox(height: 18),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                _count.field(enabled: !Platform.isWindows, width: 168),
                _timeout.field(
                  enabled: true,
                  width: 168,
                  onSubmitted: (_) => _apply(),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              Platform.isWindows
                  ? 'Windows 系统固定每跳探测 3 次，单次超时支持 0.1–10 秒。'
                  : '每跳可探测 1–5 次，系统支持 1–10 秒的整秒超时。',
            ),
            const SizedBox(height: 8),
            Text(
              '每跳超时独立于 HTTP 请求和后续 Ping 采样。可从超时下拉菜单保存默认值。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NetButton(label: '确定', onPressed: _apply),
    ],
  );
}
