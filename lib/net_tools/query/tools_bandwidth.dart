import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';

class TransferEstimate {
  TransferEstimate(this.bitsPerSecond, this.bytes, this.efficiency) {
    if (!bitsPerSecond.isFinite ||
        bitsPerSecond <= 0 ||
        !bytes.isFinite ||
        bytes <= 0 ||
        !efficiency.isFinite ||
        efficiency <= 0 ||
        efficiency > 100 ||
        !seconds.isFinite ||
        seconds <= 0 ||
        seconds > 1e15) {
      throw const FormatException('请填写有效的正数，传输效率需大于 0 且不超过 100%');
    }
  }
  final double bitsPerSecond, bytes, efficiency;
  double get effective => bitsPerSecond / 8 * (efficiency / 100);
  double get seconds => bytes / effective;
  String get duration {
    if (seconds < 1) {
      return seconds < 0.001
          ? '不足 1 ms'
          : '${(seconds * 1000).toStringAsFixed(1)} ms';
    }
    final s = seconds.ceil();
    return [
      if (s >= 86400) '${s ~/ 86400} 天',
      if (s >= 3600) '${s ~/ 3600 % 24} 小时',
      if (s >= 60) '${s ~/ 60 % 60} 分',
      '${s % 60} 秒',
    ].join(' ');
  }
}

class BandwidthTool extends StatefulWidget {
  const BandwidthTool({super.key});
  @override
  State<BandwidthTool> createState() => _BandwidthToolState();
}

class _BandwidthToolState extends State<BandwidthTool> {
  static const rates = {
    'Kbps': 1e3,
    'Mbps': 1e6,
    'Gbps': 1e9,
    'KB/s': 8e3,
    'MB/s': 8e6,
    'MiB/s': 8388608.0,
  };
  static const sizes = {
    'KB': 1e3,
    'MB': 1e6,
    'GB': 1e9,
    'TB': 1e12,
    'KiB': 1024.0,
    'MiB': 1048576.0,
    'GiB': 1073741824.0,
  };
  final _rate = TextEditingController(text: '100'),
      _size = TextEditingController(text: '1'),
      _efficiency = TextEditingController(text: '100');
  String _rateUnit = 'Mbps', _sizeUnit = 'GB';
  @override
  void initState() {
    super.initState();
    for (final c in [_rate, _size, _efficiency]) {
      c.addListener(_refresh);
    }
  }

  void _refresh() => setState(() {});
  @override
  void dispose() {
    for (final c in [_rate, _size, _efficiency]) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    double read(TextEditingController field) =>
        double.tryParse(field.text.trim()) ?? double.nan;
    TransferEstimate? value;
    String? error;
    try {
      value = TransferEstimate(
        read(_rate) * rates[_rateUnit]!,
        read(_size) * sizes[_sizeUnit]!,
        read(_efficiency),
      );
    } on FormatException catch (e) {
      error = e.message;
    }
    String number(double x) {
      final s = x.toStringAsPrecision(6);
      return s.contains('e') || !s.contains('.')
          ? s
          : s.replaceFirst(RegExp(r'\.?0+$'), '');
    }

    final rows = value == null
        ? <String, String>{}
        : {
            '预计耗时': value.duration,
            '有效速度': '${number(value.effective / 1e6)} MB/s',
            for (final entry in rates.entries)
              entry.key: number(value.bitsPerSecond / entry.value),
          };
    final snapshot =
        '${_size.text} $_sizeUnit · ${_rate.text} $_rateUnit · 效率 ${_efficiency.text}%\n${rows.entries.map((r) => "${r.key}   ${r.value}").join("\n")}';
    return NetToolFrame(
      title: '带宽换算',
      description:
          '输入后即时换算。1 字节 = 8 比特，1 MB = 100 万字节，1 MiB = 1,048,576 字节。传输效率用于估算协议开销和波动。',
      controls: [
        NetField(controller: _rate, label: '带宽或速度', width: 125),
        NetDropdown<String>(
          label: '速率单位',
          width: 114,
          value: _rateUnit,
          items: {for (final k in rates.keys) k: k},
          onChanged: (v) => setState(() => _rateUnit = v),
        ),
        NetField(controller: _size, label: '文件大小', width: 120),
        NetDropdown<String>(
          label: '大小单位',
          width: 110,
          value: _sizeUnit,
          items: {for (final k in sizes.keys) k: k},
          onChanged: (v) => setState(() => _sizeUnit = v),
        ),
        NetField(controller: _efficiency, label: '传输效率 %', width: 120),
        NetButton(
          label: '复制结果',
          icon: Icons.copy,
          onPressed: value == null ? null : () => copyText(context, snapshot),
        ),
      ],
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (error != null)
            NetBanner(error)
          else
            SelectionArea(
              child: Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final e in rows.entries) NetStat(e.key, e.value),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
