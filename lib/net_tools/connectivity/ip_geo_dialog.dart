import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';
import 'ip_geo.dart';

enum IpDbAction { download, remove }

/// 离线 IP 库管理：查看校验结果、编辑下载源、下载或删除。
Future<IpDbAction?> showIpDbDialog(BuildContext context) =>
    showDialog<IpDbAction>(
      context: context,
      builder: (_) => const _IpDbDialog(),
    );

class _IpDbDialog extends StatefulWidget {
  const _IpDbDialog();

  @override
  State<_IpDbDialog> createState() => _IpDbDialogState();
}

class _IpDbDialogState extends State<_IpDbDialog> {
  final _sources = TextEditingController();
  Ip2RegionStatus? _status;
  String? _error;

  @override
  void initState() {
    super.initState();
    Ip2RegionStore.sources().then((list) {
      if (mounted) _sources.text = list.join('\n');
    });
    Ip2RegionStore.verify().then((s) {
      if (mounted) setState(() => _status = s);
    });
  }

  @override
  void dispose() {
    _sources.dispose();
    super.dispose();
  }

  Future<bool> _save() async {
    final (list, error) = parseIp2RegionSources(_sources.text);
    setState(() => _error = error);
    if (error != null) return false;
    await Ip2RegionStore.saveSources(list);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final status = _status;
    final installed =
        status != null && status.health != Ip2RegionHealth.missing;
    final m = status?.manifest;
    final (NetStatus chip, String detail) = switch (status?.health) {
      null => (const NetStatus.running('正在校验完整性…'), ''),
      Ip2RegionHealth.missing => (
        const NetStatus.idle('未安装'),
        '安装包不内置离线库，下载约 11 MB 到本机后查询不联网。',
      ),
      Ip2RegionHealth.verified => (const NetStatus.ok('已安装 · 完整性校验通过'), ''),
      Ip2RegionHealth.corrupted => (
        NetStatus.error('校验失败，已停用'),
        '${status!.problem}\n请重新下载。',
      ),
    };
    return AlertDialog(
      title: const Text('离线 IP 库'),
      content: SizedBox(
        width: 640,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: NetStatusChip(chip),
              ),
              const SizedBox(height: 8),
              SelectableText(
                [
                  if (detail.isNotEmpty) detail,
                  if (m != null) ...[
                    'SHA-256：${m.sha256}',
                    '大小：${(m.size / 1024 / 1024).toStringAsFixed(2)} MB'
                        ' · ${m.segments} 个分段',
                    '来源：${m.url}',
                    '下载时间：${m.downloadedAt.toString().substring(0, 19)}',
                  ],
                  if (installed) '位置：${Ip2RegionStore.file.path}',
                ].join('\n'),
                style: const TextStyle(fontSize: 12, height: 1.6),
              ),
              const SizedBox(height: 16),
              Text(
                '下载源（按顺序尝试，失败自动换下一个）',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '每行一个地址，可在地址后空格附上期望的 SHA-256，下载内容必须与之一致。'
                '不附时只做结构检查。# 开头的行为注释。',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _sources,
                maxLines: 5,
                minLines: 3,
                style: const TextStyle(fontSize: 12, fontFamily: 'Menlo'),
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  errorText: _error,
                  hintText:
                      '示例：https://example.com/ip2region_v4.xdb  <64 位 SHA-256>',
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => setState(() {
            _sources.text = Ip2RegionStore.defaultSources.join('\n');
            _error = null;
          }),
          child: const Text('恢复默认源'),
        ),
        if (installed)
          TextButton(
            onPressed: () => Navigator.pop(context, IpDbAction.remove),
            child: const Text('删除'),
          ),
        TextButton(
          onPressed: () async {
            if (await _save() && context.mounted) Navigator.pop(context);
          },
          child: const Text('保存'),
        ),
        NetButton(
          label: installed ? '保存并重新下载' : '保存并下载',
          icon: Icons.download_outlined,
          onPressed: status == null
              ? null
              : () async {
                  if (await _save() && context.mounted) {
                    Navigator.pop(context, IpDbAction.download);
                  }
                },
        ),
      ],
    );
  }
}
