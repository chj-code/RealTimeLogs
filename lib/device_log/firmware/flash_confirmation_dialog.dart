import 'package:flutter/material.dart';

class FlashConfirmationDialog extends StatelessWidget {
  const FlashConfirmationDialog({
    super.key,
    required this.port,
    required this.flashBaud,
    required this.deviceChip,
    required this.firmwarePath,
    required this.firmware,
    required this.address,
    required this.eraseOnly,
    required this.eraseFirst,
    required this.skipChipCheck,
    required this.running,
  });

  final String port;
  final int flashBaud;
  final String? deviceChip;
  final String firmwarePath;
  final Map<String, dynamic> firmware;
  final String address;
  final bool eraseOnly;
  final bool eraseFirst;
  final bool skipChipCheck;
  final bool running;

  bool get _merged => firmware['image_type'] == 'merged';
  bool get _eraseAll => eraseOnly || eraseFirst;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dangerous = _eraseAll || skipChipCheck;
    final accent = dangerous ? scheme.error : scheme.primary;
    final title = eraseOnly
        ? '擦除整片 Flash？'
        : eraseFirst
        ? '擦除整片 Flash 并烧录？'
        : '确认烧录固件';
    final action = eraseOnly
        ? '确认整片擦除'
        : eraseFirst
        ? '确认擦除并烧录'
        : '确认烧录';
    final fileName = firmwarePath.split(RegExp(r'[/\\]')).last;
    final appOffset = firmware['app_offset'];
    final warnings = [
      if (_eraseAll)
        '将清除所有分区、固件、配置和校准数据，擦除后不可恢复。'
      else if (_merged)
        '将覆盖引导程序、分区表和写入范围内的数据。请确认产品型号并备份。'
      else
        '将覆盖目标应用分区。请对照设备分区表核对地址。',
      if (skipChipCheck) '已跳过芯片校验，型号不匹配可能导致设备无法启动。',
      if (running) '操作前会停止实时采集。',
    ];

    Widget row(
      String label,
      String value, {
      String? tooltip,
      bool highlight = false,
    }) {
      final text = Text(
        value,
        style: TextStyle(
          fontSize: 13,
          fontWeight: highlight ? FontWeight.w700 : FontWeight.w500,
          color: highlight ? scheme.primary : scheme.onSurface,
        ),
      );
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 82,
              child: Text(
                label,
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
            ),
            Expanded(
              child: tooltip == null
                  ? text
                  : Tooltip(message: tooltip, child: text),
            ),
          ],
        ),
      );
    }

    return Dialog(
      constraints: const BoxConstraints(maxWidth: 460),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  dangerous
                      ? Icons.warning_amber_rounded
                      : Icons.system_update_alt_rounded,
                  color: accent,
                  size: 23,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Column(
                        children: [
                          row('目标串口', port),
                          row('设备芯片', deviceChip ?? '尚未检测'),
                          if (!eraseOnly) ...[
                            const Divider(height: 16),
                            row('固件文件', fileName, tooltip: firmwarePath),
                            row(
                              '固件类型',
                              [
                                _merged ? '固件整包' : '应用 / OTA',
                                if (firmware['chip_name'] != null)
                                  firmware['chip_name'],
                              ].join(' · '),
                            ),
                            row(
                              _merged ? '整包起点' : '写入地址',
                              address,
                              highlight: true,
                            ),
                            if (_merged && appOffset != null)
                              row('包内应用', '$appOffset（已包含在整包内）'),
                            row('烧录波特率', '$flashBaud'),
                            row(
                              '擦除方式',
                              eraseFirst ? '烧录前整片擦除' : '仅擦除写入区域，不整片擦除',
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: .09),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            dangerous
                                ? Icons.warning_amber_rounded
                                : Icons.info_outline_rounded,
                            size: 18,
                            color: accent,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              warnings.join('\n'),
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.5,
                                color: scheme.onSurface,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!eraseOnly && !skipChipCheck) ...[
                      const SizedBox(height: 8),
                      Text(
                        '写入前将核对文件和芯片型号，烧录期间请保持供电。',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 10,
              runSpacing: 6,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(100, 38),
                    backgroundColor: accent,
                    foregroundColor:
                        ThemeData.estimateBrightnessForColor(accent) ==
                            Brightness.dark
                        ? Colors.white
                        : Colors.black,
                  ),
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(action),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
