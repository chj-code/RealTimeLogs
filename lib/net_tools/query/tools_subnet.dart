import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';

/// 纯本地 IPv4 计算，/31 按点对点链路处理。
class Ipv4Subnet {
  Ipv4Subnet(String ip, this.prefix) : address = _parse(ip) {
    if (prefix < 0 || prefix > 32) {
      throw const FormatException('前缀长度需在 0 到 32 之间');
    }
  }

  final int address;
  final int prefix;
  int get size => 1 << (32 - prefix);
  int get mask => 0x100000000 - size;
  int get network => address & mask;
  int get end => network + size - 1;
  int get first => prefix >= 31 ? network : network + 1;
  int get last => prefix >= 31 ? end : end - 1;
  bool contains(String other) => (_parse(other) & mask) == network;

  static int _parse(String ip) {
    final parts = ip.trim().split('.');
    const error = FormatException('IPv4 地址应由四段 0–255 的数字组成');
    if (parts.length != 4) throw error;
    var value = 0;
    for (final part in parts) {
      if (!RegExp(r'^(0|[1-9]\d{0,2})$').hasMatch(part)) throw error;
      final octet = int.parse(part);
      if (octet > 255) throw error;
      value = value * 256 + octet;
    }
    return value;
  }

  static String format(int value) => [
    for (final shift in [24, 16, 8, 0]) (value >> shift) & 255,
  ].join('.');
}

class SubnetTool extends StatefulWidget {
  const SubnetTool({super.key});
  @override
  State<SubnetTool> createState() => _SubnetToolState();
}

class _SubnetToolState extends State<SubnetTool> {
  final _ip = TextEditingController();
  final _prefix = NetNumber('前缀长度', '24', 0, 32, const [
    '8',
    '16',
    '20',
    '22',
    '23',
    '24',
    '25',
    '26',
    '28',
    '30',
    '31',
    '32',
  ]);
  final _other = TextEditingController();
  String _report = '';
  NetStatus _status = const NetStatus.idle('待计算');

  @override
  void dispose() {
    _ip.dispose();
    _prefix.dispose();
    _other.dispose();
    super.dispose();
  }

  void _calculate() {
    final input = requireInput(context, _ip, 'IPv4 地址');
    if (input == null) return;
    final fields = input.split('/');
    final other = _other.text.trim();
    try {
      if (fields.length > 2) throw const FormatException('请检查 CIDR 格式');
      if (fields.length == 2) {
        _ip.text = fields.first;
        _prefix.text = fields.last;
      }
      final prefix = _prefix.parsed;
      if (prefix == null) throw FormatException(_prefix.instruction);
      final net = Ipv4Subnet(fields.first, prefix);
      final ip = Ipv4Subnet.format;
      final same = other.isEmpty ? null : net.contains(other);
      final result = same == null
          ? '计算完成'
          : same
          ? '同一网段'
          : '不同网段';
      final lines = [
        '本机地址    ${ip(net.address)}/$prefix',
        if (same != null) '对比地址    $other · $result',
        '',
        '网络地址    ${ip(net.network)}/$prefix',
        '子网掩码    ${ip(net.mask)}',
        '广播地址    ${prefix >= 31 ? "无" : ip(net.end)}',
        '可用地址    ${ip(net.first)} – ${ip(net.last)}',
        '地址总数    ${net.size}',
        '可用数量    ${net.last - net.first + 1}',
        if (prefix == 31) '/31 用于点对点链路，两端地址均可用。',
        if (prefix == 32) '/32 只代表一个地址。',
        if (prefix < 31 &&
            (net.address == net.network || net.address == net.end))
          '本机地址为网络地址或广播地址，请核对配置。',
      ];
      setState(() {
        _report = lines.join('\n');
        _status = same == false ? NetStatus.warn(result) : NetStatus.ok(result);
      });
    } on FormatException catch (e) {
      setState(() {
        _report = '';
        _status = NetStatus.error(e.message);
      });
    }
  }

  @override
  Widget build(BuildContext context) => NetToolFrame(
    title: '子网计算器',
    status: _status,
    description:
        '输入 IPv4 地址或粘贴 192.168.1.10/24，按本机前缀判断设备是否同网段。仅在本机计算，实际连通性还取决于路由和网络隔离设置。',
    controls: [
      NetField(
        controller: _ip,
        label: '本机 IPv4 或 CIDR',
        width: 205,
        hint: '192.168.1.10/24',
        onSubmitted: (_) => _calculate(),
      ),
      _prefix.field(enabled: true, onSubmitted: (_) => _calculate()),
      NetField(
        controller: _other,
        label: '设备 IPv4（可选）',
        hint: '192.168.1.20',
        onSubmitted: (_) => _calculate(),
      ),
      NetButton(
        label: '计算',
        icon: Icons.calculate_outlined,
        onPressed: _calculate,
      ),
    ],
    child: NetTextBlock(_report, placeholder: '计算后显示子网掩码、广播地址和可用地址范围'),
  );
}
